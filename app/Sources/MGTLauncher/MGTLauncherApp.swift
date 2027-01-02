import AppKit
import SwiftUI

@main
struct MGTLauncherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // Debug builds with a data folder of their own on another disk (MGTNext): without that disk, say so and quit
        // before anything reads or writes data.
        if let problem = Paths.dataFolderProblem {
            let alert = NSAlert()
            alert.messageText = "The data folder isn't there"
            alert.informativeText = problem
            alert.runModal()
            exit(0)
        }
        // Another MGT Launcher already open (any build): the user confirms a second one before it reads any data.
        OtherInstance.askAtStart()
        // An imported launcher data folder takes the place of the current one before anything reads it.
        LauncherData.swapInIfReady()
        // Layout 2 of the data folder: a folder of layout 1 is moved once; what an older build wrote at the old places goes
        // to Backups; a build older than the folder's newest does not open it.
        DataFolderLayout.prepare()
        #if DEBUG
        DataFolderLayout.runTestIfRequested()
        #endif
        // Settings saved under the old bundle id (com.mgt.MGTLauncher) move to com.mgt.launcher once.
        AppSettings.moveOldSettings()
        // No data folder: a fresh start, even when macOS still remembers the old settings.
        Welcome.freshStartIfNoDataFolder()
        // Settings.json (in the MGT Launcher folder) goes into the settings before any window reads one.
        AppSettings.start()
        // Tooltips after 0.1 s instead of the system's slow default (about 5 s, too slow to be useful). Registration
        // domain only: never saved, and a value set with `defaults write` still wins.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 100])
        // Save panels open with the folder browser; macOS keeps the user's own choice after that.
        UserDefaults.standard.register(defaults: ["NSNavPanelExpandedStateForSaveMode": true])
    }

    private static func gameWindowPlacement(_ context: WindowPlacementContext) -> WindowPlacement {
        let room = context.defaultDisplay.visibleRect.height - 28
        return WindowPlacement(size: CGSize(width: GameWindowGrid.width,
                                            height: max(GameWindowGrid.minHeight, min(GameWindowGrid.height, room))))
    }

    var body: some Scene {
        Window("MGT Launcher", id: "library") {
            LibraryView()
        }
        .defaultSize(width: 1040, height: 760)
        .commands { MGTLauncherCommands() }

        // One window per game. The value is the game id.
        WindowGroup("Game", id: "game", for: String.self) { $value in
            if let value {
                GameWindow(windowValue: value).id(value).background(WindowPlaceTag())
            }
        }
        // A fixed width (GameWindowGrid); the height opens at 720 pt, or what the screen has room for under its title bar.
        .windowResizability(.contentSize)
        .defaultWindowPlacement { _, context in Self.gameWindowPlacement(context) }

        // The same window for a game that is not in the library yet (GameWindows.openAdding).
        WindowGroup("Add a Game", id: GameWindows.addingID, for: String.self) { $value in
            if let value { GameWindow(adding: value).id(value).background(WindowPlaceTag()) }
        }
        .windowResizability(.contentSize)
        .defaultWindowPlacement { _, context in Self.gameWindowPlacement(context) }
        .restorationBehavior(.disabled)

        Window("Log", id: "log") { LogWindow().themed() }
            .defaultSize(width: 900, height: 560)

        Window("Install from GOG", id: "install-gog") { InstallWindow(store: .gog).themed() }
            .defaultSize(width: 760, height: 640)

        Window("Install from Epic", id: "install-epic") { InstallWindow(store: .epic).themed() }
            .defaultSize(width: 760, height: 640)

        Window("Install from Amazon", id: "install-amazon") { InstallWindow(store: .amazon).themed() }
            .defaultSize(width: 760, height: 640)

        Window("Install from Xbox", id: "install-xbox") { InstallWindow(store: .xbox).themed() }
            .defaultSize(width: 760, height: 640)

        Window("About MGT Launcher", id: "about") { AboutWindow().themed() }
            .windowResizability(.contentSize)

        Window("Import from Heroic", id: "heroic") { HeroicWindow().themed() }
            .defaultSize(width: 720, height: 520)

        Settings { SettingsWindow().themed() }

        // Winetricks for one Wine setup; the value is "<setup folder>|<title>".
        WindowGroup("Winetricks", id: "winetricks", for: String.self) { $value in
            if let value { WinetricksWindow(value: value) }
        }
        .defaultSize(width: 860, height: 700)

        // A missing Wine setup is prepared here when a game starts; it closes itself.
        Window("Preparing Windows", id: "preparing") { PreparingWindow() }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)

        // Install or update a game that comes as an installer file (GameInstaller); the value is the profile id.
        WindowGroup("Install Game", id: GameInstaller.windowID, for: String.self) { $value in
            if let value { GameInstallerWindow(profileID: value).id(value).themed() }
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)

        Window("Run a Command", id: RunCommandModel.windowID) { RunCommandWindow().themed() }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)

        Window("Windows PCs", id: WindowsPCChooser.windowID) { WindowsPCsWindow().themed() }
            .defaultSize(width: 760, height: 500)
        Window("Groups", id: GroupsWindow.windowID) { GroupsWindow().themed() }
            .defaultSize(width: 760, height: 620)
        Window("Game Profiles", id: ProfileUpdates.windowID) { ProfileUpdatesWindow().themed() }
            .defaultSize(width: 620, height: 560)
        Window("Shader Cache", id: ShaderCacheWindow.windowID) { ShaderCacheWindow().themed() }
            .defaultSize(width: 720, height: 520)
        Window("Compatibility Notes", id: "compat") { CompatibilityWindow().themed() }
            .defaultSize(width: 640, height: 520)

    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Reopens the library window (set by LibraryView): used when a quit from its close button is cancelled.
    @MainActor static var openLibrary: (() -> Void)?
    private var libraryClosing = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppAppearance.apply(.current)
            LauncherPanels.closeAll()   // the launcher tabs' Settings panels start closed
            AppIcon.start()
            Engine.shared.report("MGT Launcher \(AppUpdate.displayVersion) on \(ProcessInfo.processInfo.operatingSystemVersionString)")
            if let note = OtherInstance.openedBeside { Engine.shared.report(note) }
            for note in DataFolderLayout.notes { Engine.shared.report(note) }
            if !AutoRun.isActive, ProcessInfo.processInfo.environment["MGT_SNAPSHOT"] == nil {
                AppUpdate.shared.checkDailyIfDue()
                ProfileUpdates.shared.lookIfDue()
                // An app that stays open for days looks too.
                Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in MainActor.assumeIsolated { ProfileUpdates.shared.lookIfDue() } }
            }
            // Log size limits, also for logs left from before the limits existed.
            // The Logs folder in use: the chosen one, or the default while its disk is away (said in the app log).
            if let note = LogFolder.resolve() { Engine.shared.report(note) }
            LogFiles.shared.trim(Paths.appLog, limit: LogLimits.appLogBytes)
            Engine.pruneSessions()
            OutsideLogs.moveOnce()   // logs written outside the Logs folder before, moved in once
            WineSetupArchive.removeLeftoverImports()
            // The lists that keep paths are read now: one saved before paths were relative (a copy, an import) is
            // written once in the new form, so the data folder stays movable. Small files, no disk scan.
            _ = GameSizes.shared; _ = StorageUsage.shared; _ = GameNotes.shared; _ = SharedCacheList.shared
            // A disk that is connected: the games last seen missing are checked again (only those, no scan at start).
            MissingGames.watchDisks()
        }
        KeyboardFocus.shared.start()
        // A Wine program that shows its first window gets the front from MGT Launcher.
        MainActor.assumeIsolated { WineActivation.shared.start() }
        DownloadWatch.shared.start()
        // ⌥⌘K stops the running game from anywhere, also from inside a full-screen game.
        MainActor.assumeIsolated { StopGameHotKey.shared.start() }
        #if DEBUG
        StallWatch.start()
        WineSetupArchive.runTestIfRequested()
        LauncherData.runTestIfRequested()
        // MGT_USER_SWITCH_TEST=<setup folder>: switch that (scratch) setup to the fixed Windows user, print, quit.
        if let path = ProcessInfo.processInfo.environment["MGT_USER_SWITCH_TEST"], !path.isEmpty {
            let prefix = URL(fileURLWithPath: path, isDirectory: true)
            do {
                let count = try WindowsUser.switchToFixed(prefix, backup: prefix.deletingLastPathComponent().appendingPathComponent("user-switch-backup"))
                print("user switch: ok, \(count) registry entries changed")
            } catch {
                print("user switch: failed: \(error.localizedDescription)")
            }
            exit(0)
        }
        #endif
        // The library is the app: closing its window quits. Settings, Log and game windows only close.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            guard let window = note.object as? NSWindow, window.identifier?.rawValue.hasPrefix("library") == true else { return }
            self?.libraryClosing = true
            // From the run loop, not a main-queue job: with a game running, quitting waits (terminateLater) for
            // Stop All to report back on the main queue, which a quit started inside a main-queue job blocks
            // forever (the app then never closes).
            RunLoop.main.perform(inModes: [.default]) { NSApp.terminate(nil) }
        }
        #if DEBUG
        // MGT_CLOSE_TEST=1: prints the window identifiers, then closes the library window after 4 s (the app should quit).
        if ProcessInfo.processInfo.environment["MGT_CLOSE_TEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                for window in NSApp.windows { print("window \(window.identifier?.rawValue ?? "-") \(window.title)") }
                NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("library") == true }?.performClose(nil)
            }
        }
        #endif
    }

    /// Right-click on the Dock icon: Stop <game> while one runs, and Stop All, for a full-screen game that hangs.
    /// Neither asks: a question could open behind the game.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        if let name = MainActor.assumeIsolated({ StopGame.runningName }) {
            let stop = NSMenuItem(title: "Stop \(name)", action: #selector(stopGame), keyEquivalent: "")
            stop.target = self
            menu.addItem(stop)
        }
        let item = NSMenuItem(title: "Stop All", action: #selector(stopAllGames), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    @objc private func stopGame() {
        MainActor.assumeIsolated { StopGame.now() }
    }

    @objc private func stopAllGames() {
        MainActor.assumeIsolated { StopGame.all() }
    }

    /// A .mgtwine opened from Finder.
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for url in urls {
                switch url.pathExtension.lowercased() {
                case WineSetupArchive.fileExtension: WineSetupImport.open(url)
                case LauncherData.fileExtension: LauncherData.open(url)
                default: break
                }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let reopen = libraryClosing
            libraryClosing = false
            // Self tests and snapshots quit on their own, never with a question.
            guard !AutoRun.isActive, ProcessInfo.processInfo.environment["MGT_SNAPSHOT"] == nil else { return .terminateNow }
            // An export or import must finish or be cancelled in its window: a killed one leaves half a file.
            if WineSetupArchiveJobs.shared.running > 0 {
                Alerts.show("A Wine setup export or import is running",
                            "Wait until it has finished, or cancel it in its window, then quit.")
                return .terminateCancel
            }
            // A build of a game's graphics is paused, not lost: it goes on from where it stopped.
            if OfflineShaderBuild.shared.anyWorking {
                let answer = Alerts.show("A game's graphics are being prepared",
                                         "Quitting pauses the build. Nothing is lost: Continue goes on from where it stopped.",
                                         buttons: ["Pause and Quit", "Cancel"])
                guard answer == 0 else { return .terminateCancel }
                OfflineShaderBuild.shared.stopAll()
            }
            let engine = Engine.shared
            let stores = Stores.shared
            // A fresh look, not only the count kept every 3 s (a program started since, or one that count missed),
            // and the open store launchers, whose programs are not always seen yet.
            let programs = max(engine.wineProcessCount, Engine.macVKWineProcesses().count)
            let sessions = !LauncherSessions.shared.open.isEmpty
            // Paused downloads stay paused across a restart: only running ones are asked about.
            let downloads = stores.installs.values.filter { !$0.paused }.count
            let games = programs > 0 || engine.runningGameID != nil || sessions
            guard games || downloads > 0 else {
                stores.pauseAllForQuit()   // a frozen update or check is stopped, paused downloads stay recorded
                return finishQuit()
            }
            let now = RunningNow.current
            let title = games
                ? now.title
                : (downloads == 1 ? "A download is still running" : "\(downloads) downloads are still running")
            var message = games ? now.quitMessage : ""
            if downloads > 0 {
                message += (message.isEmpty ? "" : " ") + (downloads == 1
                    ? "The download is paused; Resume continues it where it stopped. Updates stop."
                    : "The downloads are paused; Resume continues them where they stopped. Updates stop.")
            }
            // The button names what quitting stops: games (or only a launcher), downloads, or both.
            let button = games ? (now.onlyLaunchers ? (downloads > 0 ? "Close, Pause Downloads and Quit" : "Close and Quit")
                                                    : (downloads > 0 ? "Stop All, Pause Downloads and Quit" : "Stop All and Quit"))
                               : (downloads == 1 ? "Pause Download and Quit" : "Pause Downloads and Quit")
            let answer = Alerts.show(title, message, buttons: [button, "Cancel"])
            guard answer == 0 else {
                if reopen { Self.openLibrary?() }
                return .terminateCancel
            }
            stores.pauseAllForQuit()
            guard games else { return finishQuit() }
            // The windows go at once; the games are stopped behind them (about 4 s, the last step up to 5 s more).
            for window in NSApp.windows { window.orderOut(nil) }
            engine.status = "Stopping all…"
            engine.stopAllGames { Self.endRestAndQuit() }
            return .terminateLater
        }
    }

    /// Every quit ends here: with nothing of the app's left running it quits at once; otherwise the windows go and
    /// the rest is ended behind them.
    @MainActor private func finishQuit() -> NSApplication.TerminateReply {
        guard !Engine.childProcesses().isEmpty || !Engine.macVKWineProcesses().isEmpty else {
            Engine.shared.report("Quit: nothing left running")
            return .terminateNow
        }
        for window in NSApp.windows { window.orderOut(nil) }
        Self.endRestAndQuit()
        return .terminateLater
    }

    /// The app's own helpers (the engine's runs, store tools) and MGT's Wine processes left are ended off the main
    /// thread (Engine.endEverythingForQuit), one line goes to the log, then the app quits.
    private static func endRestAndQuit() {
        DispatchQueue.global(qos: .userInitiated).async {
            let line = Engine.endEverythingForQuit()
            Task { @MainActor in
                Engine.shared.report(line)
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
    }
}

// MARK: Menu bar

struct MGTLauncherCommands: Commands {
    @ObservedObject private var state = AppState.shared
    @AppStorage("librarySort") private var sort = LibrarySort.recent
    @ObservedObject private var library = GameLibrary.shared
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var stores = Stores.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    private var selected: Game? { state.selectedGame }

    var body: some Commands {
        // MGT Launcher menu
        CommandGroup(replacing: .appInfo) {
            Button("About MGT Launcher") { openWindow(id: "about") }
            Button("Check for Updates…") {
                state.settingsTab = .about
                openSettings()
                AppUpdate.shared.check()
            }
            Button("Check for Profiles…") {
                openWindow(id: ProfileUpdates.windowID)
                ProfileUpdates.shared.look()
            }
        }

        // File menu
        CommandGroup(replacing: .newItem) {
            AddGameMenuItems()
            Divider()
            Button("Run a Command…") { RunCommandModel.shared.open(with: openWindow) }
                .keyboardShortcut("r", modifiers: [.command, .option])
            Divider()
            Button("Import Wine Setup…") { WineSetupImport.choose() }
            Divider()
            Button("Export Launcher Data…") { LauncherData.export() }
            Button("Import Launcher Data…") { LauncherData.chooseImport() }
        }

        // Game menu (acts on the selected tile)
        CommandMenu("Game") {
            Text(selected?.name ?? "No game selected")
            Divider()
            Button(StoreLaunchers.startWord(selected)) { if let selected { Launcher.shared.play(selected, saved: true) } }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(selected?.isInstalled != true || engine.isBusy)
            Button("Test Run") { if let selected { Launcher.shared.testRun(selected) } }
                .keyboardShortcut(.return, modifiers: [.command, .option])
                .disabled(selected?.isInstalled != true || engine.isBusy)
            Button("Edit Game…") { if let selected { GameWindows.open(selected.id, with: openWindow) } }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(selected == nil)
            Button("Windows PCs…") {
                // Only manages the presets; a game's own menu and window choose for it.
                WindowsPCChooser.shared.gameID = nil
                openWindow(id: WindowsPCChooser.windowID)
            }
            Button("Groups…") { openWindow(id: GroupsWindow.windowID) }
            Button("Shader Cache…") { openWindow(id: ShaderCacheWindow.windowID) }
            if sort == .custom {
                Menu("Arrange") {
                    ForEach([(LibraryOrder.Move.beginning, "Move to Beginning", KeyEquivalent.home),
                             (.up, "Move Up", .upArrow), (.down, "Move Down", .downArrow), (.end, "Move to End", .end)], id: \.1) { move, title, key in
                        Button(title) { if let selected { LibraryOrder.shared.move(selected.id, move, visible: state.visibleGames) } }
                            .keyboardShortcut(key, modifiers: [.command, .option])
                            .disabled(selected.map { !LibraryOrder.shared.canMove($0.id, move, visible: state.visibleGames) } ?? true)
                    }
                }
            }
            Button("Remove from Library…") { if let selected { Launcher.shared.remove(selected.id) } }
                .disabled(selected == nil)
            Divider()
            if let selected, let store = Launcher.shared.storeName(for: selected) {
                Button("Check for Update on \(store)…") { Launcher.shared.checkForUpdate(selected) }
                    .disabled(!Launcher.shared.canUpdate(selected))
                if Launcher.shared.offersVerify(selected) {
                    Button("Verify and Repair Files") { Launcher.shared.verify(selected) }
                        .disabled(!Launcher.shared.canUpdate(selected))
                }
            }
            Button("Show in Finder") {
                if let url = selected?.exeURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(selected?.isInstalled != true)
            Divider()
            Button("Back Up Saves Now") { if let selected { Saves.backUp(selected, label: "manual") } }
                .keyboardShortcut("b", modifiers: .command)
                .disabled(!hasPrefix)
            Button("Restore Saves…") { if let selected { GameWindows.open(selected.id, with: openWindow) } }
                .disabled(!hasBackups)
            if let selected, OfflineShaderBuild.applies(selected) {
                Divider()
                Button("Graphics Preparation…") { GraphicsPreparationWindow.show(selected) }
            }
            Divider()
            // No question for either (a question can open behind a full-screen game); ⌥⌘K also works from inside one.
            if let name = StopGame.runningName {
                Button("Stop \(name)") { StopGame.now() }
                    .keyboardShortcut("k", modifiers: [.command, .option])
            }
            Button("Stop All") { StopGame.all() }
                .keyboardShortcut("k", modifiers: [.command, .option, .shift])
        }

        // View menu
        CommandGroup(before: .toolbar) {
            Button("Show Log") { openWindow(id: "log") }
                .keyboardShortcut("l", modifiers: .command)
            Button("Check Games…") { openWindow(id: "library"); state.checkGamesOpen = true }
                .keyboardShortcut("r", modifiers: .command)
            Button("Show Library File in Finder") { LibraryRecord.reveal() }
            Menu("List Columns") { ListColumnChoice.menu }
            Picker("Appearance", selection: $state.appearance) {
                ForEach(AppAppearance.allCases) { Text($0.title).tag($0) }
            }
            Picker("Theme", selection: $state.theme) {
                ForEach(AppTheme.allCases) { Text($0.title).tag($0) }
            }
            Divider()
        }

        // Help menu
        CommandGroup(replacing: .help) {
            Button("MGT Launcher Help") { NSWorkspace.shared.open(Paths.resources.appendingPathComponent("Help.html")) }
            Button("Compatibility Notes") { openWindow(id: "compat") }
            Button("Report a Problem…") { ReportProblem.collect() }
        }
    }

    private var hasPrefix: Bool {
        guard let selected else { return false }
        return FileManager.default.fileExists(atPath: selected.prefixURL.path)
    }

    private var hasBackups: Bool {
        guard let selected else { return false }
        return !Saves.backups(selected).isEmpty
    }
}

/// Collects logs and a short system summary into a zip on the Desktop and shows it in Finder.
/// Nothing is sent anywhere; the user attaches the zip where they report the problem.
enum ReportProblem {
    @MainActor static func collect() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm"
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first ?? Paths.support
        let zip = desktop.appendingPathComponent("MGT Launcher report \(formatter.string(from: Date())).zip")
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("MGT Launcher report", isDirectory: true)
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let summary = """
        MGT Launcher \(AppUpdate.displayVersion)
        macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        Wine: \(Engine.shared.wineVersion)
        Games: \(GameLibrary.shared.games.map { "\($0.name) [\($0.driver.rawValue), \($0.source.rawValue)]" }.joined(separator: "; "))
        """
        try? summary.write(to: staging.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        let sessions = ((try? FileManager.default.contentsOfDirectory(at: Paths.sessions, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(10)
        for file in Array(sessions) + [Paths.appLog] {
            try? FileManager.default.copyItem(at: file, to: staging.appendingPathComponent(file.lastPathComponent))
        }
        Engine.shared.status = "Making the report…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", staging.path, zip.path])
            try? FileManager.default.removeItem(at: staging)
            Task { @MainActor in
                Engine.shared.status = ""
                if result.status == 0 {
                    NSWorkspace.shared.activateFileViewerSelecting([zip])
                    Alerts.show("Report saved", "The zip on your Desktop has MGT Launcher's recent logs and a short summary (no passwords or tokens). Attach it where you report the problem.", style: .informational)
                } else {
                    Alerts.show("The report could not be made", result.output)
                }
            }
        }
    }
}

#if DEBUG
/// Debug builds: logs any moment the main thread doesn't answer for more than 100 ms (a click or a window would wait).
/// A background thread pings the main queue every half second and measures how long the answer takes.
enum StallWatch {
    static func start() {
        let thread = Thread {
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                let sent = Date()
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                if answered.wait(timeout: .now() + 0.1) == .timedOut {
                    answered.wait()
                    let stall = Int(Date().timeIntervalSince(sent) * 1000)
                    DispatchQueue.main.async { Engine.shared.report("Debug: the main thread was busy for \(stall) ms") }
                }
            }
        }
        thread.qualityOfService = .utility
        thread.start()
    }
}
#endif
