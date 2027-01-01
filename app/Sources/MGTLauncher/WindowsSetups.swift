import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: Wine setup helpers

@MainActor
enum SeparateSetups {
    /// What the game window says about the setup a game uses.
    static func label(for game: Game) -> String {
        if let setup = game.wineSetup {
            return "\(setup.type.title) · \(setup.windowsVersion.title) · \(setup.url.path)"
        }
        switch game.prefixKind {
        case .older: return "Shared by 32-bit games · Windows 7, with the runtimes older games need"
        default: return "Shared by 64-bit games · Windows 10"
        }
    }

    /// True while a game or installer runs in this setup.
    static func inUse(_ prefix: URL) -> Bool {
        let path = prefix.standardizedFileURL.path
        if let running = Engine.shared.runningPrefix, URL(fileURLWithPath: running).standardizedFileURL.path == path { return true }
        return Engine.macVKWineProcesses().contains { URL(fileURLWithPath: $0.prefix).standardizedFileURL.path == path }
    }

    /// Installers run in this setup by Run an Installer.
    static func installers(in prefix: URL) -> [String] {
        guard let data = try? Data(contentsOf: prefix.appendingPathComponent(".mgt-runtimes.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["installers"] as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let name = entry["name"] as? String else { return nil }
            return "\(name) (\(entry["date"] as? String ?? ""))"
        }
    }

    nonisolated static func size(of folder: URL) -> Int64 {
        guard let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey],
                                                         options: [], errorHandler: nil) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in items {
            total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}

// MARK: Run an Installer, Remove

extension Launcher {
    /// Runs an .exe, .msi or .bat in the game's Wine setup. Shared setups ask first.
    func runInstaller(for game: Game) {
        guard !Engine.shared.isBusy else { return }
        if game.wineSetup == nil {
            let bits = game.prefixKind == .older ? "32-bit" : "64-bit"
            let count = GameLibrary.shared.games.filter { $0.wineSetup == nil && $0.prefixKind == game.prefixKind }.count
            let answer = Alerts.show(
                "Install into “\(game.prefixKind.title)”?",
                "This Wine setup is shared by \(bits) games: \(count) \(count == 1 ? "game" : "games") in your library use it. "
                    + "The installer can change how they run, and MGT Launcher can't undo it.\n\n"
                    + "To keep it apart, choose New Wine Setup… in \(game.name)'s Wine setup menu first, then run the installer.",
                buttons: ["Install Anyway", "Cancel"])
            if answer != 0 { return }
        }
        runInstaller(in: game.prefixURL, type: game.wineSetup?.type, label: game.setupName, gameID: game.id)
    }

    /// Runs an installer in any Wine setup (Settings > Wine setups, or a game's).
    func runInstaller(in prefix: URL, type: WineSetupType?, label: String, gameID: String = "wine-setup") {
        guard !Engine.shared.isBusy else { return }
        if WineSetupArchiveJobs.shared.isExporting(prefix) {
            Alerts.show("“\(label)” is being exported", "Installers can run in it when the export has finished.")
            return
        }
        // A setup that doesn't exist yet is prepared first, in the Preparing window.
        var create = ["--check", "--prefix", prefix.path] + (type.map { ["--setup-type", $0.rawValue] } ?? [])
        if type == nil { create = ["--check"] + (prefix.standardizedFileURL == Paths.olderPrefix.standardizedFileURL ? ["--older"] : []) }
        if let custom = WineSetupStore.shared.setups.first(where: { $0.url.standardizedFileURL == prefix.standardizedFileURL }) {
            create += ["--windows-version", custom.windowsVersion.rawValue]
        }
        guard SetupPreparation.shared.ensureSetup(url: prefix, title: label, arguments: create, then: { [weak self] ready in
            if ready { self?.runInstaller(in: prefix, type: type, label: label, gameID: gameID) }
        }) else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.prompt = "Run"
        panel.message = "Choose an installer (.exe, .msi or .bat) to run in the Wine setup “\(label)”."
        panel.allowedContentTypes = ["exe", "msi", "bat"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let file = panel.url else { return }
        Engine.shared.report("Run an Installer: \(file.lastPathComponent) in \(label) (\(prefix.path))")
        var arguments = ["--run-installer", file.path, "--prefix", prefix.path]
        if let type { arguments += ["--setup-type", type.rawValue] }
        let request = LaunchRequest(gameID: gameID, title: file.lastPathComponent, arguments: arguments,
                                    driverName: "", customDriver: false, watchDoomCrash: false,
                                    exeName: file.lastPathComponent, prefixPath: prefix.path, isInstaller: true)
        Engine.shared.launch(request) { _ in }
    }


    /// "Remove from Library…": the library entry always goes; uninstalling is opt-in. The game's Wine setup stays
    /// (Settings > Wine setups removes setups).
    func remove(_ id: String) {
        guard let game = GameLibrary.shared.game(id) else { return }
        if refuseWhileRemoving(id, name: game.name) { return }
        if let reason = OfflineShaderBuild.shared.lockReason(game) {
            Alerts.show("\(game.name) cannot be removed now", reason)
            return
        }
        let library = GameLibrary.shared
        let installFolder = Self.uninstallFolder(game)

        let alert = NSAlert.themed()
        alert.alertStyle = .warning
        alert.messageText = "Remove \(game.name)?"
        alert.informativeText = "It leaves your library with its settings here (graphics, arguments, environment, DLL overrides, cover). Saves and save backups stay. Choose below what else goes."
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        func note(_ text: String) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: text)
            label.textColor = .systemRed
            label.font = .systemFont(ofSize: 11)
            label.preferredMaxLayoutWidth = 300
            return label
        }
        let uninstallBox = NSButton(checkboxWithTitle: "Also uninstall the game", target: nil, action: nil)
        let backupBox = NSButton(checkboxWithTitle: "Back up saves first", target: nil, action: nil)
        backupBox.state = .on
        // The backup is only for an uninstall (removing from the library keeps the saves): off until uninstall is on.
        backupBox.isEnabled = false
        let link = CheckboxLink { backupBox.isEnabled = uninstallBox.state == .on }
        uninstallBox.target = link
        uninstallBox.action = #selector(CheckboxLink.changed)
        if let installFolder {
            stack.addArrangedSubview(uninstallBox)
            stack.addArrangedSubview(note(game.source == .epic || game.source == .amazon
                ? "Moves \(installFolder.lastPathComponent) to the Trash and removes it from \(game.source.store?.short ?? "")'s records. Saves some games keep in their own folder go with it; cloud saves stay online."
                : "Moves \(installFolder.lastPathComponent) to the Trash. Saves some games keep in their own folder go with it; cloud saves stay online."))
            stack.addArrangedSubview(backupBox)
        } else if let folder = game.exeURL?.deletingLastPathComponent() {
            let exists = FileManager.default.fileExists(atPath: folder.path)
            let show = NSTextField(wrappingLabelWithString: exists ? "The game's files stay in \(folder.path)."
                                                                    : "The game's folder is not found: \(folder.path). Only its entry in the library goes.")
            show.font = .systemFont(ofSize: 11)
            show.textColor = .secondaryLabelColor
            show.preferredMaxLayoutWidth = 300
            stack.addArrangedSubview(show)
        }
        stack.setFrameSize(stack.fittingSize)
        if !stack.arrangedSubviews.isEmpty { alert.accessoryView = stack }
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let removeButton = alert.addButton(withTitle: "Remove")
        removeButton.keyEquivalent = ""
        removeButton.hasDestructiveAction = true
        // A game added from an .exe: Show Game Folder only when the folder is there (Finder would open another one).
        // Remove must still remove it (it returned after the window before, so Remove did nothing; item 64).
        if installFolder == nil, let folder = game.exeURL?.deletingLastPathComponent(),
           FileManager.default.fileExists(atPath: folder.path) {
            alert.addButton(withTitle: "Show Game Folder")
            let answer = alert.runModal()
            if answer == .alertThirdButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([folder]); return }
            guard answer == .alertSecondButtonReturn else { return }
        } else {
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        withExtendedLifetime(link) {}

        let uninstall = installFolder != nil && uninstallBox.state == .on
        if uninstall, SeparateSetups.inUse(game.prefixURL) || Engine.shared.runningGameID == id {
            Alerts.show("\(game.name) is running", "Quit the game or installer first, then remove it.")
            return
        }
        let finish = {
            // Removed meanwhile some other way: nothing more to do (a late removal must never trash a folder again).
            guard library.game(id) != nil else { return }
            var trashed = false
            if uninstall, let installFolder {
                if game.source == .epic { Stores.shared.epicForget(game) }
                if game.source == .amazon { Stores.shared.amazonForget(game) }
                trashed = self.trash(installFolder, what: "\(game.name)'s files")
            }
            library.removeFromLibrary(id)
            let files = trashed ? ", files moved to the Trash" : uninstall ? "; its files were not moved to the Trash" : ""
            Engine.shared.report("Removed \(game.name) from the library (its definition was deleted\(files))")
        }
        guard uninstall && backupBox.state == .on else { return finish() }

        // Back up first, in its own window; the removal waits for it.
        let folders = Saves.saveFolders(game, profile: library.profile(for: game))
        if folders.isEmpty {
            let answer = Alerts.show("No saves to back up for \(game.name)",
                                     "MGT Launcher knows no save folder of \(game.name) in its Windows setup, so nothing is backed up. Saves some games keep in their own folder go with the game; cloud saves stay online.",
                                     buttons: ["Cancel", "Uninstall Anyway"])
            if answer == 1 { finish() }
            return
        }
        removing.insert(id)
        RemoveBackupWindow.run(game, folders: folders) { [weak self] outcome in
            self?.removing.remove(id)
            switch outcome {
            case .backedUp:
                finish()
            case .cancelled:
                break
            case .failed(let reason):
                Alerts.ask("\(game.name)'s saves were not backed up", "\(reason) Uninstall \(game.name) anyway?",
                           buttons: ["Cancel", "Uninstall Anyway"]) { if $0 == 1 { finish() } }
            }
        }
    }

    /// The folder "Also uninstall" moves to the Trash: the recorded install folder when it holds the game's .exe; else,
    /// for a store game, the store's own folder around the .exe (a copy chosen with Browse… had none).
    /// Never a drive, the home folder or a store's install folder (the one holding all its games).
    static func uninstallFolder(_ game: Game) -> URL? {
        guard let exe = game.exeURL?.standardizedFileURL, FileManager.default.fileExists(atPath: exe.path) else { return nil }
        func holdsExe(_ folder: URL) -> Bool { exe.path.hasPrefix(folder.standardizedFileURL.path + "/") }
        func safe(_ folder: URL) -> Bool {
            let path = folder.standardizedFileURL.path
            return folder.standardizedFileURL.pathComponents.count >= 4
                && path != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
                && !Store.allCases.contains { InstallFolders.shared.isDefault(folder, for: $0) }
        }
        if let path = game.installFolder {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if holdsExe(url), FileManager.default.fileExists(atPath: url.path), safe(url) { return url }
        }
        let start = exe.deletingLastPathComponent()
        let root: URL?
        switch game.source {
        case .epic:
            root = Launcher.storeRoot(marker: ".egstore", from: start)
                ?? game.epicAppName.flatMap { Stores.shared.epicRecordRoot($0, exe: exe) }
        case .amazon: root = Launcher.storeRoot(marker: "fuel.json", from: start)
        case .gog: root = game.gogID.flatMap { Launcher.storeRoot(marker: "goggame-\($0).info", from: start) }
        case .xbox: root = Launcher.storeRoot(marker: ".xodus-streaming.msixvc", from: start)
        case .folder: root = nil
        }
        guard let root, holdsExe(root), safe(root) else { return nil }
        return root
    }

    /// The Trash, never a delete, so the user can still put it back.
    @discardableResult
    func trash(_ url: URL, what: String) -> Bool {
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            Engine.shared.report("Moved \(what) to the Trash: \(url.path)")
            return true
        } catch {
            Alerts.show("\(what) could not be moved to the Trash", error.localizedDescription)
            return false
        }
    }
}

// MARK: Settings > General > Wine setups

/// One Wine setup as Settings lists it: a shared one (`kind`) or a custom one (`custom`).
struct WindowsSetupRow: Identifiable {
    var id: String { url.path }
    var url: URL
    var title: String
    var kind: PrefixKind?
    var custom: WineSetup?
}

/// Update and Rebuild in progress, per setup (its path): the step the row shows instead of its games and size, whether
/// it can be stopped, and the result for a few seconds after it ends.
@MainActor
final class SetupJobs: ObservableObject {
    static let shared = SetupJobs()
    struct Job: Equatable { var text: String; var running: Bool; var stoppable: Bool; var failed: Bool = false }
    @Published private(set) var jobs: [String: Job] = [:]
    private var processes: [String: (process: Process, prefix: URL)] = [:]
    private var stopped: Set<String> = []

    func isRunning(_ id: String) -> Bool { jobs[id]?.running == true }

    func begin(_ id: String, _ text: String, stoppable: Bool) {
        stopped.remove(id)
        jobs[id] = Job(text: text, running: true, stoppable: stoppable)
    }

    func step(_ id: String, _ text: String) {
        guard var job = jobs[id], job.running else { return }
        job.text = text
        jobs[id] = job
    }

    func attach(_ id: String, process: Process?, prefix: URL) {
        if let process { processes[id] = (process, prefix) }
    }

    func wasStopped(_ id: String) -> Bool { stopped.contains(id) }

    /// The result stays on the row for 8 s (a failure for 30 s), then the row shows its games and size again.
    func finish(_ id: String, _ text: String, failed: Bool) {
        processes[id] = nil
        let job = Job(text: text, running: false, stoppable: false, failed: failed)
        jobs[id] = job
        DispatchQueue.main.asyncAfter(deadline: .now() + (failed ? 30 : 8)) { [weak self] in
            if self?.jobs[id] == job { self?.jobs[id] = nil }
        }
    }

    /// The row's Stop: ends the engine's task, then the setup's Wine (only that setup's).
    func stop(_ id: String) {
        guard let entry = processes[id], isRunning(id) else { return }
        stopped.insert(id)
        step(id, "Stopping…")
        jobs[id]?.stoppable = false
        Engine.shared.report("Wine setups: Update stopped by the user")
        entry.process.terminate()
        DispatchQueue.global(qos: .userInitiated).async { _ = Engine.stopWine(in: entry.prefix) }
    }
}

/// A setup row's second line: its games and size, or the Update/Rebuild step with a spinner and Stop.
struct SetupRowDetail: View {
    var id: String
    var text: String
    var warning: Bool = false
    @ObservedObject private var jobs = SetupJobs.shared

    var body: some View {
        if let job = jobs.jobs[id] {
            HStack(spacing: 6) {
                if job.running { ProgressView().controlSize(.mini) }
                Text(job.text).font(.system(size: 11))
                    .foregroundStyle(job.failed ? Theme.warning : Theme.textSecondary).lineLimit(1)
                if job.running && job.stoppable {
                    Button("Stop") { jobs.stop(id) }
                        .buttonStyle(.link).font(.system(size: 11)).focusEffectDisabled()
                        .help("Stops the update and this setup's Wine; Update again or the next start finishes it")
                }
            }
        } else {
            Text(text).font(.system(size: 11))
                .foregroundStyle(warning ? Theme.warning : Theme.textSecondary)
                .lineLimit(1).truncationMode(.middle)
        }
    }
}

@MainActor
enum WindowsSetupActions {
    /// Manage › Export…: shared setups export as "Shared 32-bit games" / "Shared 64-bit games".
    static func export(_ row: WindowsSetupRow, games: [Game]) {
        if let custom = row.custom {
            WineSetupExport.start(folder: custom.url, name: custom.name, type: custom.type,
                                  windowsVersion: custom.windowsVersion, games: games)
            return
        }
        let older = row.kind == .older
        var version: WindowsVersion = older ? .win7 : .win10
        if let data = try? Data(contentsOf: row.url.appendingPathComponent(".mgt-runtimes.json")),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = object["WindowsVersion"] as? String, let found = WindowsVersion(rawValue: raw) { version = found }
        WineSetupExport.start(folder: row.url, name: older ? "Shared 32-bit games" : "Shared 64-bit games",
                              type: older ? .games32 : .games64, windowsVersion: version, games: games)
    }

    static func openCDrive(_ url: URL) {
        let drive = url.appendingPathComponent("drive_c", isDirectory: true)
        if FileManager.default.fileExists(atPath: drive.path) {
            NSWorkspace.shared.open(drive)
        } else {
            Alerts.show("Not created yet", "This Wine setup is created at the first launch that uses it.", style: .informational)
        }
    }

    static func showInFinder(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            Alerts.show("Not created yet", "This Wine setup is created at the first launch that uses it.", style: .informational)
        }
    }

    /// "42 %" from the engine's "step <n> <of>" (per mille).
    static func percent(_ step: String, _ of: String) -> String {
        guard let step = Double(step), let of = Double(of), of > 0 else { return "" }
        return "\(Int((step / of * 100).rounded())) %"
    }

    /// A shared setup that doesn't exist yet: prepared now, as the welcome page does (launch.py --check [--older]).
    static func prepare(_ kind: PrefixKind, then done: @escaping () -> Void) {
        let engine = Engine.shared
        guard !engine.isBusy else {
            Alerts.show("MGT Launcher is busy", "Wait until the current game or task has finished.")
            return
        }
        engine.taskTitle = "Preparing Windows for games"
        engine.status = "Preparing \(kind.title)…"
        engine.report("Wine setups: preparing \(kind.title)")
        engine.runTask(["--check"] + (kind == .older ? ["--older"] : []), onLine: { line in
            let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
            if parts.count == 4, parts[0] == "step" { engine.status = "Preparing \(kind.title): \(parts[3])… \(Self.percent(parts[1], parts[2]))" }
            else if line.hasPrefix("log ") { engine.report(String(line.dropFirst("log ".count))) }
        }) { code in
            engine.taskTitle = nil
            engine.status = code == 0 ? "“\(kind.title)” is ready." : "Preparing “\(kind.title)” did not finish (exit \(code)); the first game finishes it."
            done()
        }
    }

    /// New Wine Setup: listed first, then created now (launch.py --check --prefix), with progress in the status bar.
    static func create(_ setup: WineSetup, then done: @escaping (Bool) -> Void) {
        let engine = Engine.shared
        guard !engine.isBusy else {
            Alerts.show("MGT Launcher is busy", "Wait until the current game or task has finished.")
            return done(false)
        }
        do {
            try FileManager.default.createDirectory(at: setup.url, withIntermediateDirectories: true)
        } catch {
            Alerts.show("The Wine setup could not be created", error.localizedDescription)
            return done(false)
        }
        WineSetupStore.shared.add(setup)
        engine.taskTitle = "Creating a Wine setup"
        engine.status = "Creating “\(setup.displayName)”…"
        engine.report("Wine setups: creating \(setup.displayName) (\(setup.type.title), \(setup.windowsVersion.title)) at \(setup.folder)")
        engine.runTask(["--check", "--prefix", setup.url.path, "--setup-type", setup.type.rawValue,
                        "--windows-version", setup.windowsVersion.rawValue], onLine: { line in
            let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
            if parts.count == 4, parts[0] == "step" { engine.status = "Creating “\(setup.displayName)”: \(parts[3])… \(Self.percent(parts[1], parts[2]))" }
            else if line.hasPrefix("log ") { engine.report(String(line.dropFirst("log ".count))) }
        }) { code in
            engine.taskTitle = nil
            engine.status = code == 0 ? "“\(setup.displayName)” is ready."
                : "Creating “\(setup.displayName)” did not finish (exit \(code)); the first game that uses it finishes it."
            done(code == 0)
        }
    }

    /// Wine's prefix update plus the launcher's steps. Keeps saves and installed programs.
    /// Manage > Use the Standard Windows User…: a setup made before the fixed user switches to "mgt"
    /// (WindowsUser.switchToFixed), its registry backed up first. Only offered while the setup uses another user.
    static func useStandardUser(_ row: WindowsSetupRow) {
        guard let old = WindowsUser.name(in: row.url), old != WindowsUser.fixed else { return }
        guard !SeparateSetups.inUse(row.url), !Engine.shared.isBusy, !WineSetupArchiveJobs.shared.isExporting(row.url) else {
            Alerts.show("This Wine setup is in use", "Quit the game or installer running in it first.")
            return
        }
        let answer = Alerts.show(
            "Use the standard Windows user in “\(row.title)”?",
            "This setup's Windows user is “\(old)”, named after its Mac user. New setups use “\(WindowsUser.fixed)” on every Mac, so they keep working when copied to another Mac or user.\n\n"
                + "C:\\users\\\(old) becomes C:\\users\\\(WindowsUser.fixed): the saves in it (AppData, Saved Games) move with it, and the setup's registry is updated. A copy of the registry is kept in Backups. Saves in your Mac's Documents folder stay where they are.\n\n"
                + "Afterwards, start a game that has saves in this setup to check them.",
            buttons: ["Switch", "Cancel"])
        guard answer == 0 else { return }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-").prefix(19)
        let backup = Paths.backups.appendingPathComponent("Windows user change/\(row.title) \(stamp)", isDirectory: true)
        let prefix = row.url, title = row.title
        Engine.shared.status = "Switching “\(title)” to the standard Windows user…"
        Task.detached(priority: .userInitiated) {
            let result = Result { try WindowsUser.switchToFixed(prefix, backup: backup) }
            await MainActor.run {
                switch result {
                case .success(let count):
                    Engine.shared.report("Wine setups: \(title) now uses the Windows user \(WindowsUser.fixed) (was \(old)); \(count) registry entries changed; registry copy in \(backup.path)")
                    Engine.shared.status = "“\(title)” uses the standard Windows user"
                    Alerts.show("“\(title)” uses the standard Windows user", "\(count) registry entries were changed. The old registry is in \(backup.path). Start a game that has saves in this setup to check them.", style: .informational)
                case .failure(let error):
                    Engine.shared.report("Wine setups: \(title) was not switched to \(WindowsUser.fixed): \(error.localizedDescription)")
                    Engine.shared.status = ""
                    Alerts.show("“\(title)” was not switched", error.localizedDescription)
                }
            }
        }
    }

    /// The programs running in a setup, by name, for the "in use" alert (the game the app runs there when Wine's own
    /// list names nothing).
    private static func runningNames(_ row: WindowsSetupRow) -> String {
        var names = Array(Set(Engine.wineProcesses(in: row.url).compactMap(\.program))).sorted()
        if names.isEmpty, let id = Engine.shared.runningGameID, let game = GameLibrary.shared.game(id) { names = [game.name] }
        return names.isEmpty ? "Windows programs" : names.joined(separator: ", ")
    }

    /// What keeps MGT Launcher busy elsewhere (a game in another setup, a task), or nil.
    private static func busyElsewhere() -> String? {
        let engine = Engine.shared
        if let id = engine.runningGameID { return GameLibrary.shared.game(id)?.name ?? "the running game" }
        if let task = engine.taskTitle { return task }
        return nil
    }

    /// Manage › Update. In use: the programs are named, with Cancel and a red "Stop Wine and Update". Progress, a Stop
    /// button and the result are shown on the setup's row (SetupJobs), and in the status line and log as before.
    static func update(_ row: WindowsSetupRow) {
        guard FileManager.default.fileExists(atPath: row.url.path) else { return showInFinder(row.url) }
        let jobs = SetupJobs.shared
        guard !jobs.isRunning(row.id) else { return }
        if SeparateSetups.inUse(row.url) {
            let answer = Alerts.show("“\(row.title)” is in use",
                                     "Running in it: \(runningNames(row)).\n\nStopping its Wine closes them; unsaved game progress is lost.",
                                     buttons: ["Cancel", "Stop Wine and Update"], red: 1)
            guard answer == 1 else { return }
            Engine.shared.report("Wine setups: stopping the Wine of \(row.title) to update it")
            jobs.begin(row.id, "Stopping its Wine…", stoppable: false)
            let url = row.url
            DispatchQueue.global(qos: .userInitiated).async {
                let stuck = Engine.stopWine(in: url)
                Task { @MainActor in
                    // The app's own game or session ends with its Wine; wait (bounded) until it has.
                    for _ in 0..<40 {
                        if !SeparateSetups.inUse(url) { break }
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                    if !stuck.isEmpty || SeparateSetups.inUse(url) {
                        let names = stuck.map { Engine.processName($0.pid) }.joined(separator: ", ")
                        Engine.shared.report("Wine setups: \(row.title): Wine did not stop\(names.isEmpty ? "" : " (\(names))")")
                        jobs.finish(row.id, "Its Wine did not stop; not updated", failed: true)
                        Alerts.notify("“\(row.title)” was not updated", "Its Wine did not stop\(names.isEmpty ? "" : ": \(names)"). Try Stop All, then Update again.")
                        return
                    }
                    run(row)
                }
            }
            return
        }
        if let what = busyElsewhere() {
            Alerts.show("MGT Launcher is busy", "Wait until \(what) has finished, then update “\(row.title)”.")
            return
        }
        jobs.begin(row.id, "Updating…", stoppable: true)
        run(row)
    }

    private static func run(_ row: WindowsSetupRow) {
        let engine = Engine.shared, jobs = SetupJobs.shared
        jobs.begin(row.id, "Updating…", stoppable: true)
        engine.report("Wine setups: updating \(row.title)")
        var arguments = ["--update-prefix", row.url.path]
        if row.kind == .older { arguments.append("--older") }
        if let custom = row.custom { arguments += ["--setup-type", custom.type.rawValue] }
        let process = engine.runTask(arguments, onLine: { line in
            if line.hasPrefix("status ") {
                let text = String(line.dropFirst("status ".count))
                engine.status = text
                jobs.step(row.id, text)
            } else if line.hasPrefix("log ") { engine.report(String(line.dropFirst("log ".count))) }
        }) { code in
            if jobs.wasStopped(row.id) {
                engine.status = "Updating “\(row.title)” was stopped."
                jobs.finish(row.id, "Stopped; Update or the next start finishes it", failed: true)
            } else if code == 0 {
                engine.status = "“\(row.title)” is up to date."
                jobs.finish(row.id, "Up to date", failed: false)
            } else if code == 5 {
                engine.status = "“\(row.title)” is in use; it was not updated."
                jobs.finish(row.id, "In use; nothing changed", failed: true)
                Alerts.notify("“\(row.title)” was not updated", "Its Wine was still running. Quit what runs in it, then Update again.")
            } else {
                engine.status = "Updating “\(row.title)” did not finish (exit \(code))."
                jobs.finish(row.id, "Did not finish (exit \(code)); see the log", failed: true)
                Alerts.notify("Updating “\(row.title)” did not finish", "The update ended with exit code \(code). The log shows the step it stopped at; Update again, or the next start finishes it.")
            }
        }
        jobs.attach(row.id, process: process, prefix: row.url)
    }

    /// Moves a setup to the Trash after backing up the saves of every game that uses it; the next launch makes a new one.
    /// Progress on the row; a failed backup stops it before the Trash ("Rebuild Anyway" or Cancel).
    static func rebuild(_ row: WindowsSetupRow, games: [Game], then done: @escaping () -> Void) {
        guard FileManager.default.fileExists(atPath: row.url.path) else { return showInFinder(row.url) }
        let jobs = SetupJobs.shared
        guard !jobs.isRunning(row.id) else { return }
        if SeparateSetups.inUse(row.url) {
            Alerts.show("“\(row.title)” is in use", "Running in it: \(runningNames(row)). Quit them first.")
            return
        }
        if let what = busyElsewhere() {
            Alerts.show("MGT Launcher is busy", "Wait until \(what) has finished, then rebuild “\(row.title)”.")
            return
        }
        let installers = SeparateSetups.installers(in: row.url)
        var lost = "Settings stored in it and programs installed in it are lost"
        if !installers.isEmpty { lost += ", including " + installers.joined(separator: ", ") }
        let answer = Alerts.show(
            "Rebuild “\(row.title)”?",
            "The saves of the \(games.count == 1 ? "game" : "\(games.count) games") that use it are backed up first; restore them per game with Saves > Restore. "
                + "\(lost). The setup goes to the Trash and the next launch creates a new one.",
            buttons: ["Rebuild", "Cancel"])
        guard answer == 0 else { return }
        let total = games.count
        var pending = Array(games.reversed())
        var failed: [String] = []
        jobs.begin(row.id, total == 0 ? "Moving to the Trash…" : "Backing up saves (1 of \(total))…", stoppable: false)
        func trash() {
            if Launcher.shared.trash(row.url, what: "The Wine setup “\(row.title)”") {
                jobs.finish(row.id, "Moved to the Trash; the next start makes a new one", failed: false)
                Engine.shared.status = "“\(row.title)” is in the Trash; the next start makes a new one."
            } else {
                jobs.finish(row.id, "Not moved to the Trash", failed: true)
            }
            done()
        }
        func next() {
            guard let game = pending.popLast() else {
                guard !failed.isEmpty else { return trash() }
                let answer = Alerts.show(
                    failed.count == 1 ? "A game's saves were not backed up" : "\(failed.count) games' saves were not backed up",
                    "Not backed up: \(failed.joined(separator: ", ")). Saves kept inside the setup go to the Trash with it.",
                    buttons: ["Cancel", "Rebuild Anyway"], red: 1)
                if answer == 1 { return trash() }
                jobs.finish(row.id, "Not rebuilt: saves not backed up", failed: true)
                return
            }
            jobs.step(row.id, "Backing up saves (\(total - pending.count) of \(total))…")
            Saves.backUp(game, label: "before rebuilding \(row.title)") { ok in
                if !ok { failed.append(game.name) }
                next()
            }
        }
        next()
    }

    static func rename(_ setup: WineSetup) {
        let alert = NSAlert.themed()
        alert.messageText = "Rename “\(setup.displayName)”"
        alert.informativeText = "Only the name changes; the folder stays where it is."
        let field = NSTextField(string: setup.name)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != setup.name else { return }
        if WineSetupStore.allowedName(name) != name {
            Alerts.show("“\(name)” can't be used", "A name can't contain \\ / : * ? \" < > | or start with a dot.", style: .informational)
            return
        }
        if WineSetupStore.shared.nameTaken(name, except: setup.id) {
            Alerts.show("A Wine setup named “\(name)” already exists", "Choose another name.", style: .informational)
            return
        }
        var changed = setup
        changed.name = name
        WineSetupStore.shared.update(changed)
    }

    /// A custom setup's Windows version; written into the setup at its next launch (launch.py --windows-version).
    static func setVersion(_ setup: WineSetup, _ version: WindowsVersion) {
        guard version != setup.windowsVersion else { return }
        if SeparateSetups.inUse(setup.url) {
            Alerts.show("This Wine setup is in use", "Quit the game or installer running in it first.")
            return
        }
        var changed = setup
        changed.windowsVersion = version
        WineSetupStore.shared.update(changed)
        Engine.shared.status = "“\(changed.displayName)” reports \(version.title) from the next launch."
        Engine.shared.report("Wine setups: \(setup.name) set to \(version.title)")
    }

    static func showGames(_ title: String, _ games: [Game]) {
        Alerts.show("Games using “\(title)”",
                    games.isEmpty ? "No game in your library uses it." : games.map(\.name).sorted().joined(separator: "\n"),
                    style: .informational)
    }
}

/// Show in Finder and Open C Drive, always visible on a setup's row.
struct WindowsSetupQuickButtons: View {
    var url: URL

    var body: some View {
        HStack(spacing: 6) {
            // Icon and a word: the icons alone were unclear and their tooltip went unseen.
            Button { WindowsSetupActions.showInFinder(url) } label: { Label("Finder", systemImage: "folder") }
                .help("Show this Wine setup's folder in Finder")
                .accessibilityLabel("Show in Finder")
            Button { WindowsSetupActions.openCDrive(url) } label: { Label("C Drive", systemImage: "internaldrive") }
                .help("Open the setup's C drive (Windows' C:) in Finder")
                .accessibilityLabel("Open C Drive")
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(QuietButtonStyle())
        .focusEffectDisabled()
    }
}

/// The "Manage" pull-down each setup row has.
struct WindowsSetupMenu: View {
    var row: WindowsSetupRow
    var games: [Game] = []
    var changed: () -> Void = {}
    var onRemove: (WineSetup) -> Void = { _ in }
    @ObservedObject private var archiveJobs = WineSetupArchiveJobs.shared
    @ObservedObject private var setupJobs = SetupJobs.shared
    @State private var runtimesOpen = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Menu {
            Button("Export…") { WindowsSetupActions.export(row, games: games) }
            Divider()
            Button("Run an Installer…") {
                Launcher.shared.runInstaller(in: row.url, type: row.custom?.type, label: row.title)
            }
            Button("Games Using It…") { WindowsSetupActions.showGames(row.title, games) }
            if row.custom?.type != .plain {
                Button("Windows Runtimes…") { runtimesOpen = true }
            }
            // For testing fixes: Wine's own tools, Winetricks and a backup, on a setup that exists.
            Menu("Advanced") {
                Button("Wine Configuration…") { SetupTools.open("winecfg", title: "Wine Configuration", in: row.url, label: row.title) }
                Button("Registry Editor…") { SetupTools.open("regedit", title: "Registry Editor", in: row.url, label: row.title) }
                Button("Command Prompt…") { SetupTools.open("cmd", title: "Command Prompt", in: row.url, label: row.title) }
                Button("Winetricks…") { openWindow(id: "winetricks", value: "\(row.url.path)|\(row.title)") }
                Divider()
                Button("Back Up This Setup Now") { SetupTools.backUp(row.url, label: row.title) }
            }
            .disabled(!SetupPreparation.exists(row.url))
            Divider()
            Button("Update") { WindowsSetupActions.update(row) }
            if let user = WindowsUser.name(in: row.url), user != WindowsUser.fixed {
                Button("Use the Standard Windows User…") { WindowsSetupActions.useStandardUser(row) }
                    .help("This setup's Windows user is “\(user)”; new setups use “\(WindowsUser.fixed)” on every Mac")
            }
            Button("Rebuild…") { WindowsSetupActions.rebuild(row, games: games, then: changed) }
            if let custom = row.custom {
                Divider()
                Button("Rename…") { WindowsSetupActions.rename(custom) }
                Menu("Windows Version") {
                    ForEach(WindowsVersion.allCases) { version in
                        Button {
                            WindowsSetupActions.setVersion(custom, version)
                        } label: {
                            if version == custom.windowsVersion { Label(version.title, systemImage: "checkmark") } else { Text(version.title) }
                        }
                    }
                }
                Divider()
                Button("Remove Wine Setup…", role: .destructive) { onRemove(custom) }
            }
        } label: {
            Text("Manage")
        }
        .menuStyle(.button)
        .fixedSize()
        .focusEffectDisabled()
        .disabled(archiveJobs.isExporting(row.url) || setupJobs.isRunning(row.id))
        .help(archiveJobs.isExporting(row.url) ? "Being exported"
              : setupJobs.isRunning(row.id) ? "Being updated or rebuilt"
              : "Export, install, update, rebuild, rename or remove this Wine setup")
        .sheet(isPresented: $runtimesOpen) { RuntimesSheet(prefix: row.url, title: row.title).themed().quietFocus() }
    }
}

struct WindowsSetupsList: View {
    @ObservedObject private var library = GameLibrary.shared
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var store = WineSetupStore.shared
    /// Sizes from the last measurement (Wine and Storage's Refresh), shown at once; never measured again on each open.
    @ObservedObject private var usage = StorageUsage.shared
    private var sizes: [String: Int64] { usage.setups }
    @State private var creating = false
    @State private var removing: WineSetup?

    private static func count(_ n: Int) -> String { n == 0 ? "Not used" : n == 1 ? "1 game" : "\(n) games" }
    private static func size(_ bytes: Int64?) -> String { bytes.map { " · " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "" }

    private func games(_ kind: PrefixKind) -> [Game] { library.games.filter { $0.wineSetup == nil && $0.prefixKind == kind } }
    private func games(_ setup: WineSetup) -> [Game] { library.games.filter { $0.wineSetup?.id == setup.id } }

    var body: some View {
        VStack(spacing: 0) {
            ForEach([PrefixKind.older, .newer], id: \.self) { kind in
                let url = kind == .newer ? Paths.prefix : Paths.olderPrefix
                let row = WindowsSetupRow(url: url, title: kind.title, kind: kind)
                if kind == .newer { Divider() }
                let ready = Welcome.shared.isReady(kind == .newer ? .newer : .older)
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
                        SetupRowDetail(id: row.id, text: ready ? Self.count(games(kind).count) + Self.size(sizes[row.id])
                                       : "Not prepared yet (\(kind == .newer ? "about 1.5 GB" : "about 1.8 GB")); the first game that needs it does it")
                    }
                    .help(kind == .older ? WineSetupType.games32.detail : WineSetupType.games64.detail)
                    Spacer()
                    if ready {
                        WindowsSetupQuickButtons(url: row.url)
                        WindowsSetupMenu(row: row, games: games(kind), changed: refresh)
                    } else {
                        Button("Prepare") { WindowsSetupActions.prepare(kind, then: refresh) }
                            .buttonStyle(QuietButtonStyle())
                            .focusEffectDisabled()
                            .disabled(engine.isBusy)
                            .help("Prepares it now, so the first game starts sooner")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
            ForEach(store.setups) { setup in
                Divider()
                let row = WindowsSetupRow(url: setup.url, title: setup.displayName, custom: setup)
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(setup.displayName).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
                        SetupRowDetail(id: row.id, text: detail(setup), warning: setup.isMissing)
                    }
                    .help(setup.type.detail)
                    Spacer()
                    if !setup.isMissing { WindowsSetupQuickButtons(url: setup.url) }
                    WindowsSetupMenu(row: row, games: games(setup), changed: refresh, onRemove: { removing = $0 })
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
            Divider()
            HStack {
                Text("A Wine setup is a Windows environment games run in. Several games can share one.")
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Import…") { WineSetupImport.choose() }
                    .buttonStyle(QuietButtonStyle())
                    .focusEffectDisabled()
                    .help("Adds a Wine setup from a .mgtwine archive made with Export…")
                Button("New Wine Setup…") { creating = true }
                    .buttonStyle(QuietButtonStyle())
                    .focusEffectDisabled()
                    .disabled(engine.isBusy)
                    .help("Creates a Wine setup with the Windows version and runtimes you choose")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .onAppear {
            refresh()
            #if DEBUG
            // Snapshots: MGT_SNAPSHOT_OPEN=settings,new-wine-setup or settings,remove-wine-setup.
            let open = ProcessInfo.processInfo.environment["MGT_SNAPSHOT_OPEN"] ?? ""
            if open.contains("new-wine-setup") { creating = true }
            if open.contains("remove-wine-setup") { removing = store.setups.first }
            #endif
        }
        .onChange(of: store.setups) { _, _ in refresh() }
        .sheet(isPresented: $creating, onDismiss: refresh) { NewWineSetupSheet(game: nil) { _ in }.quietFocus() }
        .sheet(item: $removing, onDismiss: refresh) { RemoveWineSetupSheet(setup: $0).quietFocus() }
    }

    private func detail(_ setup: WineSetup) -> String {
        if setup.isMissing { return "Not found: \(setup.url.path). Connect its drive." }
        var parts = [Self.count(games(setup).count) + Self.size(sizes[setup.url.path])]
        if setup.type == .plain { parts.append("Plain Wine") }
        if !setup.url.path.hasPrefix(Paths.support.path + "/") { parts.append(setup.url.path) }
        if !setup.exists { parts.append("created at its first launch") }
        return parts.joined(separator: " · ")
    }

    /// Only the setups that have no size yet (new ones) are measured, in the background.
    private func refresh() {
        let urls = [Paths.prefix, Paths.olderPrefix] + store.setups.filter { !$0.isMissing }.map(\.url)
        usage.measureSetups(urls.filter { sizes[$0.path] == nil })
    }
}

/// Runs a closure when a checkbox in an AppKit alert changes (NSButton keeps its target weakly: hold it meanwhile).
final class CheckboxLink: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func changed() { action() }
}
