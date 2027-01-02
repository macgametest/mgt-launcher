import AppKit
import SwiftUI

// MARK: Welcome

/// The welcome cover over the library, shown once at the first launch; Settings > About shows it again. It offers to
/// prepare the shared setups (64-bit checked, 32-bit not), and prepares the checked ones after Continue.
@MainActor
final class Welcome: ObservableObject {
    static let shared = Welcome()

    enum Setup: CaseIterable, Identifiable {
        case newer, older
        var id: Self { self }
        var title: String { self == .newer ? "Prepare for 64-bit games" : "Prepare for older 32-bit games" }
        /// Measured on fresh setups with the shipped runtimes (2026-11-19): 1.4-1.5 GB and 1.8 GB, about 2.5 minutes each.
        var size: String { self == .newer ? "about 1.5 GB" : "about 1.8 GB" }
        var gigabytes: Double { self == .newer ? 1.5 : 1.8 }
        var engineArguments: [String] { self == .newer ? ["--check"] : ["--check", "--older"] }
    }

    enum Progress: Equatable { case waiting, running(step: Int, of: Int, text: String), done, failed }

    /// Shown over the library window.
    @Published var showing = false
    @Published var checked: [Setup: Bool] = [.newer: true, .older: true]
    /// Set after Continue, for the checked setups that weren't ready.
    @Published private(set) var progress: [Setup: Progress] = [:]
    var preparing: Bool { !progress.isEmpty }
    /// When the current step and each setup's preparation started: the page counts the seconds, so a long step
    /// (a runtime installer) never looks frozen.
    @Published private(set) var stepStarted = Date()
    @Published private(set) var setupStarted: [Setup: Date] = [:]
    /// The 32-bit setup is copied from the 64-bit one this run creates, when that one finished.
    private var cloneOlder = false
    var finished: Bool { preparing && !progress.values.contains { if case .done = $0 { return false }; if case .failed = $0 { return false }; return true } }

    /// MacGameTest's YouTube channel; the link shows only once its address is set here.
    static let youTubeURL = ""

    private static let shownKey = "welcomeShown"
    /// Continue with nothing to prepare while no Windows setup exists: the library then shows a quiet banner instead
    /// of the welcome page at every start.
    private static let declinedKey = "welcomeSetupsDeclined"
    /// Both keys are ordinary settings, so Settings.json in the MGT Launcher folder carries them: a deleted or new
    /// folder starts fresh, a moved folder keeps them.
    func markShown() {
        UserDefaults.standard.set(true, forKey: Self.shownKey)
        DailyChecks.start()
    }
    var wasShown: Bool { UserDefaults.standard.bool(forKey: Self.shownKey) }
    var declined: Bool { UserDefaults.standard.bool(forKey: Self.declinedKey) }

    /// No Windows setup at all: neither shared one is ready and there is no custom one.
    var noSetup: Bool { !isReady(.newer) && !isReady(.older) && WineSetupStore.shared.setups.isEmpty }

    /// The welcome page at start: decided by what exists, not by a remembered flag alone. It shows when it
    /// was never seen, and again while there is no Windows setup at all unless the user chose not to prepare one.
    var showAtStart: Bool {
        Self.freshStart || !wasShown || (noSetup && !declined)
    }
    /// Set at launch when there was no MGT Launcher folder.
    private(set) static var freshStart = false

    /// At launch, before Settings.json is read: no MGT Launcher folder means a fresh start, whatever macOS still
    /// remembers in its settings (a deleted .plist comes back from macOS's settings cache). Settings that
    /// only make sense with the old folder are dropped; the rest (theme, layout, install folders) stays.
    static func freshStartIfNoDataFolder() {
        guard !FileManager.default.fileExists(atPath: Paths.support.path) else { return }
        freshStart = true
        // A debug run on scratch data (MGT_SUPPORT_DIR) never changes the user's real settings: memory only.
        guard (ProcessInfo.processInfo.environment["MGT_SUPPORT_DIR"] ?? "").isEmpty else { return }
        let defaults = UserDefaults.standard
        for key in [shownKey, declinedKey, "libraryList"] { defaults.removeObject(forKey: key) }
    }

    func show() {
        if !preparing { progress = [:] }
        showing = true
    }

    /// A setup that exists: the 64-bit one by its registry, the 32-bit one also by its Windows 7 record.
    func isReady(_ setup: Setup) -> Bool {
        switch setup {
        case .newer:
            return FileManager.default.fileExists(atPath: Paths.prefix.appendingPathComponent("system.reg").path)
        case .older:
            let record = Paths.olderPrefix.appendingPathComponent(".mgt-runtimes.json")
            guard let data = try? Data(contentsOf: record),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return object["WindowsVersion"] != nil
        }
    }

    /// Continue: nothing to prepare closes the cover; otherwise the checked setups run one after the other, 64-bit first.
    func start() {
        markShown()
        let wanted = Setup.allCases.filter { checked[$0] == true && !isReady($0) }
        // Both wanted: the 32-bit setup is a copy of the 64-bit one made moments before.
        cloneOlder = wanted.contains(.newer) && wanted.contains(.older)
        // Nothing checked while no setup exists: the user said not now; the library's banner offers it again.
        UserDefaults.standard.set(wanted.isEmpty && noSetup, forKey: Self.declinedKey)
        guard !wanted.isEmpty else { showing = false; return }
        progress = Dictionary(uniqueKeysWithValues: wanted.map { ($0, Progress.waiting) })
        run(wanted)
    }

    private func run(_ queue: [Setup]) {
        guard let setup = queue.first else {
            Engine.shared.status = progress.values.contains(.failed) ? "" : "Windows is ready for games."
            return
        }
        let engine = Engine.shared
        guard engine.taskTitle == nil, engine.runningGameID == nil else {
            progress[setup] = .failed
            return run(Array(queue.dropFirst()))
        }
        progress[setup] = .running(step: 0, of: 1, text: "Starting")
        setupStarted[setup] = Date()
        stepStarted = Date()
        engine.taskTitle = "Preparing Windows for games"
        engine.status = "Preparing Windows for games (about 2–3 minutes each, only once)…"
        engine.report("Welcome: preparing the shared setup \(setup == .newer ? "for 64-bit games" : "for 32-bit games")")
        var arguments = setup.engineArguments
        if setup == .older, cloneOlder, progress[.newer] == .done {
            arguments += ["--clone-from", Paths.prefix.path]
        }
        engine.runTask(arguments, onLine: { [weak self] line in
            // The engine's log lines (Wine's last lines when a setup fails) and its "Cannot …" line go to the session
            // log, as in the Windows setups window.
            if line.hasPrefix("log ") { engine.report(String(line.dropFirst("log ".count))); return }
            if line.hasPrefix("Cannot ") { engine.report("Welcome: \(line)"); return }
            // "step <n> <of> <text>"
            let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
            guard parts.count == 4, parts[0] == "step", let step = Int(parts[1]), let of = Int(parts[2]) else { return }
            self?.progress[setup] = .running(step: step, of: of, text: parts[3])
            self?.stepStarted = Date()
            engine.status = "Preparing Windows: \(parts[3])…"
        }) { [weak self] code in
            engine.taskTitle = nil
            self?.progress[setup] = code == 0 ? .done : .failed
            if code != 0 { engine.report("Welcome: preparing did not finish (exit \(code)); the first game does it") }
            self?.run(Array(queue.dropFirst()))
        }
    }
}

/// The welcome page: the whole main window while it shows (no toolbar), the backdrop across the window and the welcome
/// content in a centred column. The glow follows the icon wherever the column puts it.
struct WelcomePage: View {
    var body: some View {
        ScrollView {
            WelcomeCard()
                .padding(.vertical, 30)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 0)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center)
        .backgroundPreferenceValue(WelcomeIconAnchor.self) { anchor in
            GeometryReader { geometry in
                WelcomeBackdrop(glow: anchor != nil, center: anchor.map { geometry[$0] })
            }
            .ignoresSafeArea()
        }
    }
}

/// Where the welcome icon is, for the glow behind it.
struct WelcomeIconAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGPoint>?
    static func reduce(value: inout Anchor<CGPoint>?, nextValue: () -> Anchor<CGPoint>?) { value = value ?? nextValue() }
}

private extension View {
    func welcomeBox() -> some View {
        font(.system(size: 13))
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.stroke))
    }
}

private struct WelcomeCard: View {
    @ObservedObject private var welcome = Welcome.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AppUpdate.dailyKey) private var dailyUpdates = true
    @ObservedObject private var profiles = ProfileUpdates.shared
    /// Intro steps reached: 1 icon and glow, 2 title and tagline, 3 setups, 4 credits, 5 buttons.
    @State private var shown = 0

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: AppIcon.current)
                .resizable().interpolation(.high).frame(width: 104, height: 104)
                .frame(width: 150, height: 150)
                .scaleEffect(shown >= 1 || reduceMotion ? 1 : 0.92)
                .opacity(shown >= 1 ? 1 : 0)
                .anchorPreference(key: WelcomeIconAnchor.self, value: .center) { shown >= 1 ? $0 : nil }
                .padding(.top, 26)
            VStack(spacing: 2) {
                Text("MGT Launcher").font(.system(size: 26, weight: .bold)).foregroundStyle(Theme.text)
                Text("MacGameTest Launcher").font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                Text(tagline)
                    .font(.system(size: 14)).foregroundStyle(Theme.text).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12).padding(.horizontal, 34)
            }
            .padding(.top, 14)
            .rise(shown >= 2, reduceMotion)
            setupsBox
                .padding(.top, 18).padding(.horizontal, 34)
                .opacity(shown >= 3 ? 1 : 0)
            checksBox
                .padding(.top, 10).padding(.horizontal, 34)
                .opacity(shown >= 3 ? 1 : 0)
            VStack(alignment: .leading, spacing: 8) {
                if !Welcome.youTubeURL.isEmpty, let url = URL(string: Welcome.youTubeURL) {
                    Link("MacGameTest on YouTube", destination: url).font(.system(size: 12))
                }
                Text(WelcomeTime.builtOn + " Full credits in Settings > About.")
                Text("Not affiliated with or endorsed by Apple, Microsoft, GOG, Epic Games, Amazon, Ubisoft, Rockstar Games, Electronic Arts, Blizzard Entertainment or NVIDIA. You need your own copies of the games. Provided as is, without warranty.")
            }
            .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 16).padding(.horizontal, 34)
            .opacity(shown >= 4 ? 1 : 0)
            HStack {
                Spacer()
                buttons
            }
            .padding(20)
            .rise(shown >= 5, reduceMotion)
        }
        .frame(width: 520)
        .contentShape(Rectangle())
        // Tap to skip: straight to the end state.
        .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { shown = 5 } }
        .onAppear { playIntro() }
    }

    /// 0 s icon (spring) and glow, 0.35 s title, 0.55 s setups, 0.70 s credits, 0.80 s buttons. Reduce Motion: plain fades.
    private func playIntro() {
        for (step, delay) in [(1, 0.0), (2, 0.35), (3, 0.55), (4, 0.70), (5, 0.80)] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                let animation: Animation = reduceMotion ? .easeOut(duration: 0.25)
                    : step == 1 ? .spring(response: 0.6, dampingFraction: 0.75) : .easeOut(duration: 0.35)
                withAnimation(animation) { shown = max(shown, step) }
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        if welcome.finished {
            Button("Start Playing") { close() }
                .buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
        } else if welcome.preparing {
            Button("Continue in Background") { close() }
                .buttonStyle(QuietButtonStyle()).keyboardShortcut(.defaultAction)
        } else {
            Button("Continue") { withAnimation(.easeOut(duration: 0.2)) { welcome.start() } }
                .buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
        }
    }

    /// The stores this app offers (Xbox only when it carries the Xbox pack), then the store launchers, which stay experimental.
    private var tagline: LocalizedStringKey {
        switch (Store.amazonEnabled, XboxSupport.available) {
        case (true, true): return "Runs your Windows games from GOG, Epic, Amazon, the Xbox store or a folder on Apple silicon Macs. Ubisoft Connect, Rockstar Games, the EA app and Battle.net work too (experimental)."
        case (true, false): return "Runs your Windows games from GOG, Epic, Amazon or a folder on Apple silicon Macs. Ubisoft Connect, Rockstar Games, the EA app and Battle.net work too (experimental)."
        case (false, true): return "Runs your Windows games from GOG, Epic, the Xbox store or a folder on Apple silicon Macs. Ubisoft Connect, Rockstar Games, the EA app and Battle.net work too (experimental)."
        case (false, false): return "Runs your Windows games from GOG, Epic or a folder on Apple silicon Macs. Ubisoft Connect, Rockstar Games, the EA app and Battle.net work too (experimental)."
        }
    }

    private func close() {
        welcome.markShown()
        withAnimation(.easeOut(duration: 0.25)) { welcome.showing = false }
    }

    private var setupsBox: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Welcome.Setup.allCases) { setup in setupRow(setup) }
            if !welcome.preparing, let total = totalText {
                Text(total).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.text)
            }
            if !welcome.preparing {
                Text("Skipped ones are prepared automatically when you start your first 64-bit or 32-bit game (about 2–3 minutes, only once).")
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .welcomeBox()
    }

    /// What the app looks for by itself (`DailyChecks`); the same two switches are in Settings > About.
    private var checksBox: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Check for updates daily", isOn: $dailyUpdates).toggleStyle(.checkbox)
            Toggle("Check for game profiles daily", isOn: Binding(get: { profiles.daily }, set: { profiles.daily = $0 })).toggleStyle(.checkbox)
            Text("New versions, and new or better settings for your games. You choose what to install. \(DailyChecks.promise) You can change this in Settings > About.")
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Theme.text)
        .welcomeBox()
    }

    /// "About 3.3 GB in total, about 5 minutes, only once." for the checked setups that aren't ready yet.
    private var totalText: String? {
        let wanted = Welcome.Setup.allCases.filter { welcome.checked[$0] == true && !welcome.isReady($0) }
        guard !wanted.isEmpty else { return nil }
        let total = wanted.reduce(0) { $0 + $1.gigabytes }
        let size = total.rounded() == total ? String(format: "%.0f", total) : String(format: "%.1f", total)
        let minutes = wanted.count * 3 - 1
        return String(localized: "About \(size) GB in total, about \(minutes) minutes, only once.")
    }

    static func clock(_ seconds: TimeInterval) -> String { WelcomeTime.clock(seconds) }

    @ViewBuilder private func setupRow(_ setup: Welcome.Setup) -> some View {
        let label = setup == .newer ? "Windows for 64-bit games" : "Windows for older 32-bit games"
        if let progress = welcome.progress[setup] {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(label).foregroundStyle(Theme.text)
                    Spacer()
                    switch progress {
                    case .waiting: Text("Waiting").foregroundStyle(Theme.textSecondary).font(.system(size: 11))
                    case .running(let step, let of, _):
                        Text("\(Int((Double(step) / Double(max(of, 1)) * 100).rounded())) %").monospacedDigit()
                            .foregroundStyle(Theme.textSecondary).font(.system(size: 11))
                    case .done: Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.ready).font(.system(size: 12, weight: .medium))
                    case .failed: Text("Not ready: the log says why").foregroundStyle(Theme.textSecondary).font(.system(size: 11)).lineLimit(1)
                    }
                }
                if case .running(let step, let of, let text) = progress {
                    // The engine reports per mille, weighted by each part's measured time.
                    ProgressView(value: Double(step), total: Double(max(of, 1)))
                        .tint(Theme.ember)
                    // The major step and the time so far, updated every second.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(text + "…").lineLimit(1)
                            Spacer()
                            if let started = welcome.setupStarted[setup] {
                                Text("\(Self.clock(context.date.timeIntervalSince(started))) so far").monospacedDigit()
                            }
                        }
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    }
                } else if case .waiting = progress {
                    ProgressView(value: 0, total: 1).tint(Theme.ember)
                }
            }
            .animation(.easeOut(duration: 0.3), value: progress)
        } else if welcome.isReady(setup) {
            HStack {
                Label(label, systemImage: "checkmark.circle.fill").foregroundStyle(Theme.text)
                Spacer()
                Text("Ready").foregroundStyle(Theme.ready).font(.system(size: 12, weight: .medium))
            }
        } else {
            Toggle(isOn: Binding(get: { welcome.checked[setup] ?? false }, set: { welcome.checked[setup] = $0 })) {
                HStack(spacing: 4) {
                    Text(setup.title).foregroundStyle(Theme.text)
                    Text("(\(setup.size))").foregroundStyle(Theme.textSecondary)
                }
            }
            .toggleStyle(.checkbox)
            .disabled(welcome.preparing)
        }
    }
}

// MARK: About

/// About MGT Launcher (app menu): the welcome page's look in a small window. Versions come from Info.plist and the
/// engine, so nothing is started to show it.
struct AboutWindow: View {
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var updates = AppUpdate.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = 0
    @State private var showCredits = false

    private var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }
    private var build: String { info["CFBundleVersion"] as? String ?? "?" }
    private var versions: String {
        let wine = engine.wineVersion.isEmpty ? "missing" : engine.wineVersion
        return "Wine \(wine) · Legendary \(info["MGTLegendaryVersion"] as? String ?? "?") · nile \(info["MGTNileVersion"] as? String ?? "?")"
    }

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: AppIcon.current)
                .resizable().interpolation(.high).frame(width: 96, height: 96)
                .frame(width: 130, height: 130)
                .scaleEffect(shown >= 1 || reduceMotion ? 1 : 0.92)
                .opacity(shown >= 1 ? 1 : 0)
                .anchorPreference(key: WelcomeIconAnchor.self, value: .center) { shown >= 1 ? $0 : nil }
                .padding(.top, 22)
            VStack(spacing: 3) {
                Text("MGT Launcher").font(.system(size: 24, weight: .bold)).foregroundStyle(Theme.text)
                Text("MacGameTest Launcher").font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                Text("Version \(AppUpdate.displayVersion)" + (AppUpdate.isPrerelease ? "" : " (build \(build))")).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text)
                    .padding(.top, 8)
                Text(versions).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
            }
            .padding(.top, 10)
            .rise(shown >= 2, reduceMotion)
            VStack(alignment: .leading, spacing: 8) {
                if !Welcome.youTubeURL.isEmpty, let url = URL(string: Welcome.youTubeURL) {
                    Link("MacGameTest on YouTube", destination: url).font(.system(size: 12))
                }
                Text(WelcomeTime.builtOn)
                Text("Not affiliated with or endorsed by Apple, Microsoft, GOG, Epic Games, Amazon, Ubisoft, Rockstar Games, Electronic Arts, Blizzard Entertainment or NVIDIA. You need your own copies of the games. Provided as is, without warranty.")
                if let result = updates.result {
                    Text(result).foregroundStyle(Theme.text)
                }
            }
            .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 18).padding(.horizontal, 30)
            .opacity(shown >= 3 ? 1 : 0)
            Spacer(minLength: 16)
            HStack(spacing: 8) {
                Button("Credits & Licenses") { showCredits = true }.buttonStyle(QuietButtonStyle())
                if let url = updates.releaseURL {
                    Link("Open Release", destination: url).font(.system(size: 12)).foregroundStyle(Theme.ember)
                }
                Button(updates.checking ? "Checking…" : "Check for Updates") { updates.check() }
                    .buttonStyle(QuietButtonStyle()).disabled(updates.checking)
                Spacer()
                Button("Close") { dismiss() }.buttonStyle(EmberButtonStyle(prominent: false)).keyboardShortcut(.defaultAction)
            }
            .padding(18)
            .rise(shown >= 4, reduceMotion)
        }
        .frame(width: 460, height: 560)
        .backgroundPreferenceValue(WelcomeIconAnchor.self) { anchor in
            GeometryReader { geometry in
                WelcomeBackdrop(glow: anchor != nil, center: anchor.map { geometry[$0] })
            }
            .ignoresSafeArea()
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { shown = 4 } }
        .onAppear {
            shown = 0
            for (step, delay) in [(1, 0.0), (2, 0.25), (3, 0.4), (4, 0.5)] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    withAnimation(reduceMotion ? .easeOut(duration: 0.25) : step == 1 ? .spring(response: 0.6, dampingFraction: 0.75) : .easeOut(duration: 0.3)) {
                        shown = max(shown, step)
                    }
                }
            }
        }
        .sheet(isPresented: $showCredits) { CreditsView().quietFocus() }
    }
}

private extension View {
    /// Fades in, rising 8 pt (no rise with Reduce Motion).
    func rise(_ visible: Bool, _ reduceMotion: Bool) -> some View {
        opacity(visible ? 1 : 0).offset(y: visible || reduceMotion ? 0 : 8)
    }
}

// MARK: Backdrop

/// Behind the welcome card: a gradient of the theme's background, the accent glowing behind the icon (breathing slowly),
/// and slow particles rising. Only Theme colours; light appearance is quieter. Reduce Motion: the static glow only.
/// Particles pause when the app is inactive; the view is gone with the cover, so nothing runs after it closes.
struct WelcomeBackdrop: View {
    var glow: Bool
    /// The glow's centre in the backdrop's own coordinates (the icon's centre); top middle when unknown.
    var center: CGPoint?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var active = NSApp.isActive

    private var dark: Bool { scheme == .dark }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let point = self.center ?? CGPoint(x: size.width / 2, y: 120)
            let center = UnitPoint(x: point.x / max(size.width, 1), y: point.y / max(size.height, 1))
            ZStack {
                LinearGradient(colors: dark ? [Theme.background, Theme.surface] : [Theme.background, Theme.surfaceRaised],
                               startPoint: .top, endPoint: .bottom)
                if reduceMotion {
                    glowLayer(center: center, breath: 0)
                } else {
                    // One 30 fps loop for the glow's breath and the particles, drawn off to the side (drawingGroup) so
                    // the card's text and controls are not redrawn with it. Paused while the app is inactive.
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !active)) { timeline in
                        let time = timeline.date.timeIntervalSinceReferenceDate
                        // 7 s breath: 0 → 1 → 0, eased.
                        let breath = (1 - cos(time * 2 * .pi / 7)) / 2
                        ZStack {
                            glowLayer(center: center, breath: breath)
                            WelcomeParticles(dark: dark, time: time)
                        }
                        .drawingGroup()
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in active = true }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in active = false }
        .allowsHitTesting(false)
    }

    /// The accent behind the icon; `breath` (0…1) swells it about 6 % in scale and dims it about 6 %.
    private func glowLayer(center: UnitPoint, breath: Double) -> some View {
        RadialGradient(colors: [Theme.ember.opacity(dark ? 0.30 : 0.16), Theme.ember.opacity(0)],
                       center: center, startRadius: 0, endRadius: 260)
            .scaleEffect(1 + 0.06 * breath, anchor: center)
            .opacity(glow ? 1 - 0.06 * breath : 0)
            .animation(.spring(response: 0.6, dampingFraction: 0.75), value: glow)
    }
}

/// About 40 dots in two depth layers (far: small, slow, dim; near: larger, faster), drifting up 4–10 pt/s with a slight
/// sway and wrapping at the top. Seeded, so they look the same every time. 30 frames a second at most.
private struct WelcomeParticles: View {
    var dark: Bool
    var time: Double

    private struct Dot { var x, y, size, speed, sway, phase, alpha: Double }

    private static let dots: [Dot] = {
        var seed: UInt64 = 0x4D47_5401
        func next() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 11) / Double(1 << 53)
        }
        return (0..<40).map { index in
            let near = index % 3 == 0
            return Dot(x: next(), y: next(), size: near ? 2 + next() : 1 + next() * 0.8,
                       speed: near ? 7 + next() * 3 : 4 + next() * 2.5, sway: 2 + next() * 4,
                       phase: next() * 2 * .pi, alpha: near ? 0.75 : 0.4)
        }
    }()

    var body: some View {
        let colors = AppTheme.current.colors(dark: dark)
        let tint = Color(nsColor: dark ? (colors.accent.blended(withFraction: 0.5, of: .white) ?? colors.accent) : colors.accentDeep)
        let strength = dark ? 1.0 : 0.35
        Canvas { context, size in
            let span = size.height + 10
            for dot in Self.dots {
                let rise = (dot.y * span - time * dot.speed).truncatingRemainder(dividingBy: span)
                let y = rise < 0 ? rise + span : rise
                let x = dot.x * size.width + sin(time * 0.4 + dot.phase) * dot.sway
                let rect = CGRect(x: x - dot.size / 2, y: y - 5 - dot.size / 2, width: dot.size, height: dot.size)
                context.fill(Path(ellipseIn: rect), with: .color(tint.opacity(dot.alpha * strength)))
            }
        }
    }
}
