import AppKit
import SwiftUI

/// The one window for a game whose graphics are prepared by a build (`OfflineShaderBuild`): building and what is
/// on disk. It shows the driver the game is set to and follows that setting; each driver's
/// build is managed only in its own view.
@MainActor
final class GraphicsPreparationWindow: NSObject, NSWindowDelegate {
    private static var open: [String: GraphicsPreparationWindow] = [:]
    private let window: NSWindow
    private let gameID: String

    private init(game: Game) {
        gameID = game.id
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Graphics preparation — \(game.name)"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let controller = NSHostingController(rootView: GraphicsPreparationView(gameID: game.id).themed())
        controller.sizingOptions = [.preferredContentSize]
        window.contentViewController = controller
        WindowPlaces.center(window)
    }

    static func show(_ game: Game) {
        let controller = open[game.id] ?? GraphicsPreparationWindow(game: game)
        open[game.id] = controller
        OfflineShaderBuild.shared.refresh(game)
        controller.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        // A running build goes on without the window; a stopped one is shown again as "not finished".
        OfflineShaderBuild.shared.clear(gameID)
        Self.open[gameID] = nil
    }
}

struct GraphicsPreparationView: View {
    let gameID: String
    @ObservedObject private var build = OfflineShaderBuild.shared
    @ObservedObject private var library = GameLibrary.shared
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var shaderCache = ShaderCache.shared
    @State private var buildOpen = true
    @State private var buildOpenFor = ""
    @State private var diskOpen = false
    @State private var metalWorks = true

    private var game: Game? { library.game(gameID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let game {
                if OfflineShaderBuild.applies(game) {
                    content(game)
                } else {
                    Text("\(game.name) is set to \(DriverStore.shared.title(for: game.resolvedDriver)).")
                        .font(.system(size: 14, weight: .semibold))
                    Text("That graphics choice needs no preparation here. A game with it prepares its graphics itself while it starts.")
                        .foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("This game is no longer in the library.")
            }
        }
        .foregroundStyle(Theme.text)
        .padding(20)
        .frame(width: 640, alignment: .leading)
        .onAppear {
            DispatchQueue.global(qos: .userInitiated).async {
                let works = ShaderCache.metalWorks()
                DispatchQueue.main.async { metalWorks = works }
            }
        }
    }

    // MARK: The whole window

    @ViewBuilder private func content(_ game: Game) -> some View {
        let _ = build.revision
        let driver = game.resolvedDriver
        let name = DriverStore.shared.title(for: driver)
        let info = build.info(game)
        let job = build.jobs[gameID]
        let working = job?.phase == .working
        let ready = info.state == .ready && !working

        HStack(spacing: 8) {
            Circle().fill(ready ? Theme.ready : (working ? Theme.ember : Theme.warning)).frame(width: 9, height: 9)
            Text(statusText(info, job, name)).font(.system(size: 15, weight: .semibold))
        }

        panel {
            CollapsibleSection(isExpanded: $buildOpen) {
                VStack(alignment: .leading, spacing: 10) { buildBody(game, info, job, name) }.padding(.top, 10)
            } label: {
                header("hammer", "Build · \(name)", caption: buildCaption(game, info, job))
            } accessory: {
                EmptyView()
            }
        }

        panel {
            CollapsibleSection(isExpanded: $diskOpen) {
                VStack(alignment: .leading, spacing: 0) { diskBody(game, info, working, name) }.padding(.top, 6)
            } label: {
                header("folder", "On disk · \(name)", caption: diskCaption(info))
            } accessory: {
                EmptyView()
            }
        }

        Color.clear.frame(height: 0)
            .onAppear { openBuildPanel(for: driver, state: info.state, job: job) }
            .onChange(of: driver.rawValue) { _, _ in
                let now = build.info(game)
                buildOpenFor = ""
                openBuildPanel(for: game.resolvedDriver, state: now.state, job: build.jobs[gameID])
                build.measure(game)
            }
            .onChange(of: info.state) { _, state in
                // A build that has just become ready closes its panel; one that is gone opens it.
                buildOpen = state != .ready
            }
    }

    /// The Build panel opens by itself while the driver has no finished build.
    private func openBuildPanel(for driver: DriverChoice, state: OfflineShaderBuild.BuildState, job: OfflineShaderBuild.Job?) {
        guard buildOpenFor != driver.rawValue else { return }
        buildOpenFor = driver.rawValue
        buildOpen = state != .ready || job != nil
    }

    private func statusText(_ info: OfflineShaderBuild.BuildInfo, _ job: OfflineShaderBuild.Job?, _ name: String) -> String {
        if let job {
            switch job.phase {
            case .working:
                let left = timeLeft(job)
                return "Preparing graphics" + (left.isEmpty ? "" : " · \(left)")
            case .failed:
                return "Not ready to play with \(name) · the build stopped"
            }
        }
        switch info.state {
        case .ready: return "Ready to play"
        case .partial: return OfflineShaderBuild.onlyEndMissing(info) ? "Not ready to play with \(name) · about a minute to finish"
                                                                      : "Not ready to play with \(name) · the build is not finished"
        case .none: return "Not ready to play with \(name)"
        }
    }

    // MARK: Build

    private func buildCaption(_ game: Game, _ info: OfflineShaderBuild.BuildInfo, _ job: OfflineShaderBuild.Job?) -> String {
        if let job {
            let percent = "\(Int(job.fraction * 100))%"
            switch job.phase {
            case .working:
                let left = timeLeft(job)
                return "Building · \(percent)" + (left.isEmpty ? "" : " · \(left)")
            case .failed:
                return "Stopped at \(percent) · needs your attention"
            }
        }
        switch info.state {
        case .ready:
            let date = info.date.map { " · " + $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
            return "Ready · \(info.prepared.formatted()) prepared\(date)"
        case .partial:
            return info.total > 0 ? "Not finished · \(Int(info.fraction * 100))% done" : "Not finished"
        case .none:
            let driver = game.resolvedDriver
            return "Not built · about \(OfflineShaderBuild.estimatedMinutes(driver)) min · needs \(OfflineShaderBuild.neededGB) GB"
        }
    }

    @ViewBuilder private func buildBody(_ game: Game, _ info: OfflineShaderBuild.BuildInfo, _ job: OfflineShaderBuild.Job?, _ name: String) -> some View {
        if let job {
            switch job.phase {
            case .working:
                steps(current: job.step, working: true, detail: progressDetail(job))
                ProgressView(value: job.fraction).tint(Theme.ember)
                HStack(spacing: 8) {
                    Text(progressLine(job)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Cancel…") { cancel(game) }.buttonStyle(QuietButtonStyle())
                    Button("Pause") { build.stop(gameID) }.buttonStyle(QuietButtonStyle())
                }
                ForEach(job.notes, id: \.self) { note in Hint(sentence(note)) }
            case .failed(let message):
                note(title: "The build stopped", text: sentence(message), color: Theme.error)
                steps(current: job.step, working: false, detail: job.total > 0 ? "\(job.done.formatted()) of \(job.total.formatted())" : nil)
                HStack(spacing: 8) {
                    Text("What is done is kept.").foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Cancel…") { cancel(game) }.buttonStyle(QuietButtonStyle())
                    Button("Check Again and Continue") { build.start(game) }.buttonStyle(EmberButtonStyle())
                }
            }
        } else {
            switch info.state {
            case .ready:
                Text("\(info.prepared.formatted()) of \(info.total.formatted()) prepared."
                     + (info.leftToGame > 0 ? " \(info.leftToGame.formatted()) are left to the game, which makes them itself while you play." : ""))
                    .fixedSize(horizontal: false, vertical: true)
                Text("New shaders the game meets while you play are added after each session.")
                    .foregroundStyle(Theme.textSecondary)
                HStack(spacing: 8) {
                    Button("Rebuild…") { rebuild(game, name) }.buttonStyle(QuietButtonStyle())
                    Text("Starts over; asks first.").foregroundStyle(Theme.textSecondary)
                }
            case .partial:
                let allDone = info.total > 0 && info.done >= info.total
                steps(current: allDone ? 4 : 3, working: false,
                      detail: allDone ? nil : (info.total > 0 ? "\(info.done.formatted()) of \(info.total.formatted())" : nil))
                ProgressView(value: info.fraction).tint(Theme.warning)
                HStack(spacing: 8) {
                    Text("Nothing is lost; Continue goes on from here.").foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Cancel…") { cancel(game) }.buttonStyle(QuietButtonStyle())
                    Button("Continue") { build.start(game) }.buttonStyle(EmberButtonStyle()).disabled(!canBuild(game))
                }
                prerequisites(game, onlyMissing: true)
            case .none:
                prerequisites(game, onlyMissing: false)
                HStack(spacing: 8) {
                    Button("Build") { build.start(game) }.buttonStyle(EmberButtonStyle()).disabled(!canBuild(game))
                    Text(canBuild(game) ? "About \(OfflineShaderBuild.estimatedMinutes(game.resolvedDriver)) minutes on this Mac. You can pause and continue."
                         : "Build becomes available when everything above is there.")
                        .foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func enoughSpace(_ game: Game) -> Bool {
        OfflineShaderBuild.freeGB(game).map { $0 >= OfflineShaderBuild.neededGB } ?? true
    }

    private func canBuild(_ game: Game) -> Bool {
        metalWorks && OfflineShaderBuild.hasGameShaderFiles(game) && OfflineShaderBuild.customRootProblem(game) == nil
            && (enoughSpace(game) || build.info(game).state == .partial)
    }

    @ViewBuilder private func prerequisites(_ game: Game, onlyMissing: Bool) -> some View {
        let free = OfflineShaderBuild.freeGB(game)
        let needed = OfflineShaderBuild.neededGB
        let xcode = ShaderCache.xcodeInstalled
        if !xcode || !onlyMissing {
            need(xcode, "Xcode", xcode ? "installed" : "free on the Mac App Store, a large download") {
                Button("Open the App Store") { NSWorkspace.shared.open(URL(string: "macappstore://apps.apple.com/app/xcode/id497799835")!) }
                    .buttonStyle(QuietButtonStyle(small: true))
            }
        }
        if !metalWorks || !onlyMissing {
            need(metalWorks, "Metal Toolchain", metalWorks ? "installed" : toolchainText) {
                if shaderCache.downloadingToolchain {
                    Button("Cancel") { shaderCache.cancelToolchainDownload() }.buttonStyle(QuietButtonStyle(small: true))
                } else if xcode {
                    Button("Download") { shaderCache.downloadToolchain { works in metalWorks = works } }
                        .buttonStyle(QuietButtonStyle(small: true))
                }
            }
        }
        if !onlyMissing {
            need(enoughSpace(game), "Free space", (free.map { "\($0) GB free" } ?? "unknown") + ", \(needed) GB needed") { EmptyView() }
        }
        if let problem = OfflineShaderBuild.customRootProblem(game) {
            need(false, "Build folder", problem) { EmptyView() }
        }
        let files = OfflineShaderBuild.hasGameShaderFiles(game)
        if !files || !onlyMissing {
            need(files, "The game's shader files", files ? "found" : "missing: let the store verify the installation") { EmptyView() }
        }
    }

    private var toolchainText: String {
        if shaderCache.downloadingToolchain {
            let percent = shaderCache.toolchainFraction.map { " \(Int($0 * 100))%" } ?? ""
            return "downloading\(percent)…"
        }
        if let problem = shaderCache.toolchainProblem { return problem }
        return ShaderCache.xcodeInstalled ? "about 700 MB, downloaded by Xcode from Apple" : "comes with Xcode"
    }

    private func need<Action: View>(_ ok: Bool, _ title: String, _ detail: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark" : "xmark").foregroundStyle(ok ? Theme.ready : Theme.error).frame(width: 18)
            Text(title)
            Text(detail).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if !ok { action() }
        }
    }

    private func steps(current: Int, working: Bool, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(OfflineShaderBuild.stepTitles.enumerated()), id: \.offset) { index, title in
                let number = index + 1
                HStack(spacing: 8) {
                    Group {
                        if number < current {
                            Image(systemName: "checkmark").foregroundStyle(Theme.ready)
                        } else if number == current && working {
                            ProgressView().controlSize(.small)
                        } else if number == current {
                            Image(systemName: "pause.fill").foregroundStyle(Theme.warning)
                        } else {
                            Image(systemName: "circle").foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .frame(width: 18)
                    Text("\(number). \(title)").fontWeight(number == current ? .semibold : .regular)
                        .foregroundStyle(number > current ? Theme.textSecondary : Theme.text)
                    if number == current, let detail { Text("· \(detail)").foregroundStyle(Theme.textSecondary) }
                }
            }
        }
    }

    private func progressDetail(_ job: OfflineShaderBuild.Job) -> String? {
        job.step == 3 && job.total > 0 ? "\(job.done.formatted()) of \(job.total.formatted())" : nil
    }

    private func progressLine(_ job: OfflineShaderBuild.Job) -> String {
        var parts = ["\(Int(job.fraction * 100))%"]
        let left = timeLeft(job)
        if !left.isEmpty { parts.append(left) }
        if job.skipped > 0 { parts.append("\(job.skipped.formatted()) left to the game") }
        return parts.joined(separator: " · ")
    }

    private func timeLeft(_ job: OfflineShaderBuild.Job) -> String {
        guard job.step == 3, let seconds = job.secondsLeft, seconds > 0 else { return job.step > 3 ? "almost done" : "" }
        return seconds < 90 ? "about a minute left" : "about \(Int((Double(seconds) / 60).rounded())) min left"
    }

    /// The script writes its reasons without a capital and sometimes without a full stop.
    private func sentence(_ text: String) -> String {
        guard let first = text.first else { return text }
        let line = first.uppercased() + text.dropFirst()
        return line.hasSuffix(".") || line.hasSuffix("…") ? line : line + "."
    }

    private func cancel(_ game: Game) {
        let size = build.info(game).folder.flatMap { build.sizes[$0.path] }.map { " (\(Self.bytes($0)))" } ?? ""
        let answer = Alerts.show("Cancel this build?",
                                 "This deletes what has been built so far\(size). A new build starts from the beginning.",
                                 buttons: ["Cancel the Build", "Keep It"])
        if answer == 0 { build.cancel(game) }
    }

    private func rebuild(_ game: Game, _ name: String) {
        let minutes = OfflineShaderBuild.estimatedMinutes(game.resolvedDriver)
        let answer = Alerts.show("Rebuild from scratch?",
                                 "This deletes the finished build and takes about \(minutes) minutes. \(game.name) cannot be played with \(name) until it is done.",
                                 buttons: ["Rebuild", "Cancel"])
        if answer == 0 { build.rebuild(game) }
    }

    // MARK: On disk

    private func diskCaption(_ info: OfflineShaderBuild.BuildInfo) -> String {
        guard info.state != .none, let folder = info.folder else { return "No build yet" }
        let size = build.sizes[folder.path].map { Self.bytes($0) } ?? "…"
        return info.state == .ready ? size : "\(size) · not finished"
    }

    @ViewBuilder private func diskBody(_ game: Game, _ info: OfflineShaderBuild.BuildInfo, _ working: Bool, _ name: String) -> some View {
        if let root = OfflineShaderBuild.storeRoot(game) {
            Text(OfflineShaderBuild.customStoreRoot(game) == nil ? "Location: next to the game, \(root.path)"
                 : "Location: \(root.path) (set in Advanced with MGT_GRAPHICS_DIR)")
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 4)
        }
        if info.state != .none, let folder = info.folder {
            let size = build.sizes[folder.path].map { Self.bytes($0) } ?? "measuring…"
            let date = info.date.map { " · " + $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
            diskRow(name, tag: info.state == .ready ? "full build" : "not finished, \(Int(info.fraction * 100))%",
                    tagColor: info.state == .ready ? Theme.ready : Theme.warning,
                    detail: info.state == .ready ? "\(size)\(date)" : "\(size) · not usable for playing until it is finished",
                    folder: folder) {
                Button("Delete…") { delete(game, name) }.buttonStyle(QuietButtonStyle(small: true)).disabled(working)
            }
        } else {
            Text("No build for \(name) next to the game.").foregroundStyle(Theme.textSecondary).padding(.vertical, 8)
        }
        if let folder = OfflineShaderBuild.gameShaderFolder(game), OfflineShaderBuild.hasGameShaderFiles(game) {
            Divider()
            diskRow("The game's own shader files", tag: "needed", tagColor: Theme.ember,
                    detail: (build.sizes[folder.path].map { Self.bytes($0) } ?? "measuring…") + " · came with the game, used by every build",
                    folder: folder) { EmptyView() }
        }
    }

    private func diskRow<Action: View>(_ title: String, tag: String, tagColor: Color, detail: String, folder: URL,
                                       @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                    Text(tag).font(.system(size: 11)).foregroundStyle(tagColor)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 5).fill(tagColor.opacity(0.14)))
                }
                Text(detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                .buttonStyle(QuietButtonStyle(small: true))
            action()
        }
        .padding(.vertical, 8)
    }

    private func delete(_ game: Game, _ name: String) {
        let answer = Alerts.show("Delete the build for \(name)?",
                                 "The game cannot be played with \(name) until it is built again. The game's own files are not touched.",
                                 buttons: ["Delete", "Cancel"])
        if answer == 0 { build.delete(game) }
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    // MARK: Pieces

    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.text.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.text.opacity(0.08), lineWidth: 0.5))
    }

    /// A panel's title row: the icon and title on the left, its summary right-aligned (part of the title, so it gets
    /// the whole width and is cut at its end only when the window is too narrow).
    private func header(_ symbol: String, _ title: String, caption: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(Theme.textSecondary)
            Text(title).font(.system(size: 13, weight: .semibold)).fixedSize()
            Spacer(minLength: 12)
            Text(caption).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                .lineLimit(1).truncationMode(.tail).layoutPriority(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // First claim on the row's width, before the section's own spacer next to its chevron.
        .layoutPriority(1)
    }

    private func note(title: String, text: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).fontWeight(.semibold)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(color.opacity(0.12)))
    }
}

/// The game window's one line about the build, under Graphics: its state and a link to the window. Shown only while
/// the Graphics choice is a driver with a build.
struct GraphicsPreparationLine: View {
    let game: Game
    let open: () -> Void
    @ObservedObject private var build = OfflineShaderBuild.shared

    var body: some View {
        let _ = build.revision
        let info = build.info(game)
        let job = build.jobs[game.id]
        let working = job?.phase == .working
        let ready = info.state == .ready && !working
        HStack(spacing: 8) {
            Text("Graphics preparation").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).fixedSize()
            Circle().fill(ready ? Theme.ready : (working ? Theme.ember : Theme.warning)).frame(width: 8, height: 8)
            Text(text(info, job).prefix(1).uppercased() + text(info, job).dropFirst())
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            Spacer(minLength: 8)
            Button(link(info, job), action: open).buttonStyle(.link).font(.system(size: 12))
        }
        .frame(minHeight: 22)
    }

    private func text(_ info: OfflineShaderBuild.BuildInfo, _ job: OfflineShaderBuild.Job?) -> String {
        if let job {
            switch job.phase {
            case .working: return "building · \(Int(job.fraction * 100))%"
            case .failed: return "the build stopped"
            }
        }
        switch info.state {
        case .ready:
            let date = info.date.map { " · built " + $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
            return "ready\(date)"
        case .partial: return info.total > 0 ? "not finished · \(Int(info.fraction * 100))% done" : "not finished"
        case .none: return "not built · about \(OfflineShaderBuild.estimatedMinutes(game.resolvedDriver)) min"
        }
    }

    private func link(_ info: OfflineShaderBuild.BuildInfo, _ job: OfflineShaderBuild.Job?) -> String {
        if job != nil { return "Open…" }
        switch info.state {
        case .ready: return "Open…"
        case .partial: return "Continue…"
        case .none: return "Build…"
        }
    }
}
