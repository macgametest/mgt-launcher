import SwiftUI

// MARK: Preparing window

/// A Wine setup a game needs but that doesn't exist yet is made in its own window when the game is started (Play,
/// Test Run, Run an Installer…), never silently inside the start: the window shows the setup's steps, closes by itself
/// and then the game starts. A failure keeps it open (Log, Try Again, Cancel) and the game doesn't start. The game's
/// own first-start steps (GOG script and dependencies, Amazon's install steps) follow in the same window; when the
/// setup already existed, the window opens for them only after 2 seconds, so quick ones never flash it.
@MainActor
final class SetupPreparation: ObservableObject {
    static let shared = SetupPreparation()

    enum Phase: Equatable { case idle, setup, setupFailed(String), firstStart }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var setupTitle = ""
    @Published private(set) var gameName = ""
    @Published private(set) var step = 0
    @Published private(set) var of = 1000
    @Published private(set) var stepText = "Starting"
    @Published private(set) var started = Date()
    @Published private(set) var setupDone = false
    /// The game's shaders are prepared at this start: the profile's first-start text, shown until its window opens.
    @Published private(set) var shaderText = ""
    /// The window is shown (the app opens it through `openWindow`; it closes itself when this turns false).
    @Published var visible = false
    /// Set by the library window: opens the Preparing window.
    var openWindow: (() -> Void)?

    private var pending: ((Bool) -> Void)?
    private var arguments: [String] = []
    private var firstStartTimer: Timer?

    /// Whether the setup at `url` exists (Windows created in it).
    static func exists(_ url: URL) -> Bool {
        let system32 = url.appendingPathComponent("drive_c/windows/system32")
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("system.reg").path)
            && ((try? FileManager.default.contentsOfDirectory(atPath: system32.path))?.isEmpty == false)
    }

    /// The engine arguments that create the setup `game` uses.
    private static func arguments(for game: Game) -> [String] {
        if let setup = game.wineSetup {
            return ["--check", "--prefix", setup.url.path, "--setup-type", setup.type.rawValue,
                    "--windows-version", setup.windowsVersion.rawValue]
        }
        return ["--check"] + (game.prefixKind == .older ? ["--older"] : [])
    }

    /// Before a start: true when the setup is there. Otherwise the window prepares it and `then(true)` follows when
    /// it is ready (`then(false)` if the user cancels); the caller returns and starts again from `then`.
    func ensureSetup(for game: Game, then: @escaping (Bool) -> Void) -> Bool {
        // Xbox games too: Launcher.play has given the game its Xbox setup by now, and it must be there before Xodus asks
        // for the licence and opens the game.
        if Self.exists(game.prefixURL) { return true }
        if phase == .setup { return false }
        setupTitle = game.setupName
        gameName = game.name.isEmpty ? "the game" : game.name
        arguments = Self.arguments(for: game)
        pending = then
        run()
        return false
    }

    /// For Run an Installer… in a setup (Settings or a game): the same, without a game name.
    func ensureSetup(url: URL, title: String, arguments: [String], then: @escaping (Bool) -> Void) -> Bool {
        if Self.exists(url) { return true }
        if phase == .setup { return false }
        setupTitle = title
        gameName = "the installer"
        self.arguments = arguments
        pending = then
        run()
        return false
    }

    func tryAgain() { run() }

    func cancel() {
        let then = pending
        pending = nil
        phase = .idle
        visible = false
        then?(false)
    }

    private func run() {
        let engine = Engine.shared
        phase = .setup
        setupDone = false
        step = 0
        of = 1000
        stepText = "Starting"
        started = Date()
        visible = true
        openWindow?()
        engine.taskTitle = "Preparing Windows for games"
        engine.status = "Preparing “\(setupTitle)”…"
        engine.report("Preparing the Wine setup “\(setupTitle)” for \(gameName)")
        engine.runTask(arguments, onLine: { [weak self] line in
            let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
            if parts.count == 4, parts[0] == "step", let step = Int(parts[1]), let of = Int(parts[2]) {
                self?.step = step
                self?.of = of
                self?.stepText = parts[3]
                engine.status = "Preparing “\(self?.setupTitle ?? "")”: \(parts[3])… \(WindowsSetupActions.percent(parts[1], parts[2]))"
            } else if line.hasPrefix("log ") {
                engine.report(String(line.dropFirst(4)))
            }
        }) { [weak self] code in
            guard let self else { return }
            engine.taskTitle = nil
            if code == 0 && Self.existsAny(self.arguments) {
                engine.status = "“\(self.setupTitle)” is ready."
                self.setupDone = true
                // The window stays while the game starts: its own first-start steps may follow (closed at their end).
                self.phase = .firstStart
                self.stepText = "Starting \(self.gameName)"
                let then = self.pending
                self.pending = nil
                then?(true)
                self.scheduleClose(after: 8)
            } else {
                engine.status = "Preparing “\(self.setupTitle)” did not finish."
                self.phase = .setupFailed("Preparing Windows did not finish (exit \(code)). The log says why. \(self.gameName.prefix(1).uppercased() + self.gameName.dropFirst()) doesn't start on an unfinished setup.")
            }
        }
    }

    private static func existsAny(_ arguments: [String]) -> Bool {
        if let index = arguments.firstIndex(of: "--prefix"), index + 1 < arguments.count {
            return exists(URL(fileURLWithPath: arguments[index + 1]))
        }
        return exists(arguments.contains("--older") ? Paths.olderPrefix : Paths.prefix)
    }

    /// From the engine's launch output: the game's own first-start steps begin or end.
    func firstStart(_ begins: Bool) {
        firstStartTimer?.invalidate()
        if begins {
            if phase == .firstStart || visible {
                phase = .firstStart
                stepText = "Getting \(gameName) ready (first start only)"
                return
            }
            gameName = Engine.shared.runningGameID.flatMap { GameLibrary.shared.game($0)?.name } ?? "the game"
            setupDone = false
            // Shown only when the steps take longer than 2 seconds.
            firstStartTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.phase = .firstStart
                    self.setupTitle = ""
                    self.stepText = "Getting \(self.gameName) ready (first start only)"
                    self.started = Date()
                    self.visible = true
                    self.openWindow?()
                }
            }
        } else if phase == .firstStart || visible {
            scheduleClose(after: 0.6)
        }
    }

    /// From the engine's launch output, after the steps above: the driver has none of the game's shaders yet. Only for a game
    /// whose profile has a first-start text.
    func preparesShaders() {
        let library = GameLibrary.shared
        guard phase == .idle || phase == .firstStart, let game = Engine.shared.runningGameID.flatMap({ library.game($0) }),
              let text = GameInstaller.model(for: library.profile(for: game)?.id ?? game.id)?.plan.guided?.firstStart else { return }
        firstStartTimer?.invalidate()
        gameName = game.name
        let hidden = phase == .firstStart && !visible   // by the user, during the steps before
        if !visible { setupTitle = ""; setupDone = false; started = Date() }
        phase = .firstStart
        shaderText = text
        stepText = "Starting \(gameName)"
        if !visible, !hidden {
            visible = true
            openWindow?()
        }
    }

    /// The game's window is open, or the game ended without one: it covers this window or says the rest itself.
    func gameShows() {
        guard !shaderText.isEmpty else { return }
        shaderText = ""
        if phase == .firstStart { scheduleClose(after: 0.6) }
    }

    private func scheduleClose(after seconds: TimeInterval) {
        firstStartTimer?.invalidate()
        firstStartTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.phase == .firstStart else { return }
                self.phase = .idle
                self.visible = false
            }
        }
    }

    func runInBackground() { visible = false }
}

/// The Preparing window: the setup's progress, then the game's first-start steps.
struct PreparingWindow: View {
    @ObservedObject private var model = SetupPreparation.shared
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(nsImage: AppIcon.current).resizable().frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.setupTitle.isEmpty ? "Getting \(model.gameName) ready" : "Preparing Windows")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                    Text(model.setupTitle.isEmpty ? "First start only." : "\(model.setupTitle) · needed once, before \(model.gameName) can start")
                        .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !model.shaderText.isEmpty {
                Text(model.shaderText).font(.system(size: 12)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            }
            if model.setupDone {
                Label("\(model.setupTitle) is ready", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(Theme.ready)
            }
            switch model.phase {
            case .setupFailed(let message):
                Text(message).font(.system(size: 12)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Log") { openWindow(id: "log") }.buttonStyle(QuietButtonStyle())
                    Spacer()
                    Button("Cancel") { model.cancel() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
                    Button("Try Again") { model.tryAgain() }.buttonStyle(EmberButtonStyle())
                }
            default:
                if model.phase == .setup {
                    ProgressView(value: Double(model.step), total: Double(max(model.of, 1))).tint(Theme.ember)
                }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(model.stepText + "…").lineLimit(1)
                        Spacer()
                        if model.phase == .setup {
                            Text("\(Int((Double(model.step) / Double(max(model.of, 1)) * 100).rounded())) %").monospacedDigit()
                        }
                        Text("\(WelcomeTime.clock(context.date.timeIntervalSince(model.started))) so far").monospacedDigit()
                    }
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
                HStack {
                    Spacer()
                    Button("Run in Background") { model.runInBackground() }.buttonStyle(QuietButtonStyle())
                        .help("Hide this window; the status bar shows the progress and the game starts when it's ready")
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .themed()
        .onChange(of: model.visible) { _, visible in if !visible { dismissWindow(id: "preparing") } }
        .onAppear { if !model.visible { dismissWindow(id: "preparing") } }
    }
}
