import AppKit
import Foundation
import UniformTypeIdentifiers

/// Play / Test run and store-aware actions for games.
@MainActor
final class Launcher: ObservableObject {
    static let shared = Launcher()

    /// Set by the library window: opens a game's window (used by "Change Driver…" and Edit Game…).
    var openGameWindow: ((String) -> Void)?
    /// Set by the library window: opens the store's install window.
    var openInstallWindow: ((Store) -> Void)?
    var openSettingsWindow: (() -> Void)?

    /// Games whose cloud saves are syncing now (the status line says so).
    @Published private(set) var syncingSaves: Set<String> = []
    /// From the Play click until Wine starts (cloud saves, launch information): the buttons show "Starting…".
    @Published private(set) var startingGameID: String?
    /// Games waiting for their save backup before Remove uninstalls them: no Play, Install or second
    /// Remove meanwhile.
    @Published var removing: Set<String> = []
    /// True (after saying so) when `id` is being removed.
    func refuseWhileRemoving(_ id: String, name: String) -> Bool {
        guard removing.contains(id) else { return false }
        Alerts.show("\(name) is being removed", "Its saves are being backed up before it is uninstalled. Cancel that in the backup window to keep it.")
        return true
    }
    private var startCancelled = false

    private let engine = Engine.shared
    private let library = GameLibrary.shared

    /// A Test Run with the game's remembered choices. Nothing about it is saved.
    @discardableResult
    func testRun(_ game: Game) -> Bool {
        play(game, saved: false, run: TestRunChoice.load(for: game).options(for: game))
    }

    /// Run with Trace (debug builds): a Test Run with a trace preset; its own folder in Logs/Traces, nothing saved.
    @discardableResult
    func traceRun(_ game: Game, preset: String) -> Bool {
        var options = TestRunChoice.load(for: game).options(for: game)
        options.trace = preset
        return play(game, saved: false, run: options)
    }

    /// Run with Log (debug builds): a Test Run with a log preset; its own folder in Logs/Runs, nothing saved. A store
    /// launcher's game starts inside the open launcher, as a Test Run does (its settings file carries the variables).
    @discardableResult
    func logRun(_ game: Game, preset: String) -> Bool {
        var options = TestRunChoice.load(for: game).options(for: game)
        options.logRun = preset
        return play(game, saved: false, run: options)
    }

    /// Starts `game`. `saved` is false for Test run: nothing about the game is written.
    @discardableResult
    func play(_ requested: Game, saved: Bool, driverOverride: DriverChoice? = nil, run: LaunchPlanner.RunOptions? = nil,
              filesChecked: Bool = false) -> Bool {
        if refuseWhileRemoving(requested.id, name: requested.name) { return false }
        // A copy of a store launcher would open the launcher's Wine setup a second time.
        if StoreLaunchers.isLauncherCopy(requested) {
            Alerts.show("\(requested.name) is a copy of a launcher", "Start the launcher from its own tab. A copy would open the same Wine setup a second time.")
            return false
        }
        // Its profile says the game needs a newer MGT Launcher: said, never refused (the number could be wrong).
        if let profile = library.profile(for: requested), let build = profile.missingBuild {
            let answer = Alerts.show("\(requested.name) needs a newer MGT Launcher",
                                     "It needs build \(build) or newer, this is build \(AppUpdate.build). Without it the game may not start.",
                                     buttons: ["Cancel", "Start Anyway"])
            if answer != 1 { return false }
        }
        if !BrokenGames.mayPlay(requested) { return false }
        // A store launcher and its games run as an app's session beside the game slot (LauncherSessions): an open
        // launcher blocks no game. A launcher's game also goes there for a Test Run or other graphics, with those
        // settings for that start only. Run with Trace keeps the full game path below: it must catch the
        // game's output from the start, and that path ends the setup's Wine, the open launcher with it. Run with Trace
        // is a debug tool, so it closes the launcher without asking; another start of the launcher itself asks.
        if StoreLaunchers.inLauncherTab(requested) {
            let tracing = !(run?.trace ?? "").isEmpty
            if saved, run == nil, driverOverride == nil {
                return LauncherSessions.shared.play(requested)
            }
            if !tracing, !StoreLaunchers.isLauncher(requested) {
                var planned = requested
                if let driverOverride { planned.chooseGraphics(driverOverride) }
                return LauncherSessions.shared.play(requested, once: StoreLaunchers.OneStart(game: planned, run: saved ? nil : run))
            }
            if !tracing, let launcher = StoreLaunchers.isLauncher(requested) ? requested : StoreLaunchers.launcher(of: requested),
               LauncherSessions.shared.open[launcher.id] != nil {
                let short = StoreLaunchers.shortName(launcher)
                let answer = Alerts.show("\(short) closes", "This start starts \(requested.name) in a new Wine session, so the open \(short) closes first. Continue?",
                                         buttons: ["Cancel", "Continue"], red: 1)
                if answer == 0 { return false }
            }
        }
        // From here on the game has a concrete backend; caches and warnings are per backend.
        var game = requested
        game.driver = requested.resolvedDriver
        // A Test Run from Add a Game may use a bundled profile that isn't added yet: nothing is written for it.
        if let stored = library.game(game.id), stored.exePath == game.exePath {
            library.lockPrefix(game.id)
            game.prefixLock = library.game(game.id)?.prefixLock
        }
        // While Xbox is experimental, Xbox games never share a Wine setup with other games: one not on a setup of Xbox games only is moved to the Xbox games setup, saved, before planning.
        if game.source == .xbox, XboxSupport.available, let setup = XboxSupport.wineSetup(for: game) {
            game.prefixChoice = .custom
            game.wineSetupID = setup.id
            if var stored = library.game(game.id) {
                stored.prefixChoice = .custom
                stored.wineSetupID = setup.id
                library.save(stored)
            }
            engine.report("Xbox: \(game.name) now uses the Wine setup “\(setup.displayName)”")
        }
        if engine.runningGameID != nil {
            Alerts.show("A game is already running", "Stop \(runningTitle) before starting another game.")
            return false
        }
        if let starting = startingGameID {
            let name = library.game(starting)?.name ?? "A game"
            Alerts.show("\(name) is starting", "Wait until it has started, or stop it first.")
            return false
        }
        if let task = engine.taskTitle {
            Alerts.show("\(task)…", "The game can start when that has finished. The status bar shows the progress.")
            return false
        }
        if WineSetupArchiveJobs.shared.isExporting(game.prefixURL) {
            Alerts.show("“\(game.setupName)” is being exported", "\(game.name) can start when the export has finished.")
            return false
        }
        // A build of the game's graphics is running: nothing about the game changes until it is paused or done.
        if let reason = OfflineShaderBuild.shared.lockReason(game) {
            GraphicsPreparationWindow.show(game)
            engine.status = reason
            return false
        }
        if let install = Stores.shared.installs[game.id] {
            if install.paused && install.isFirstInstall {
                Alerts.show("The download of \(game.name) is paused", "Resume it; the game can be played when it has finished.")
                return false
            }
            Alerts.show("\(game.name) is \(install.action.lowercased())", "It can be played when that has finished.")
            return false
        }
        // The game's files are checked now, off the main thread with a time limit (a sleeping or unplugged drive),
        // while the button shows Starting…; then the start goes on.
        if !filesChecked, !game.exePath.isEmpty {
            startingGameID = game.id
            startCancelled = false
            engine.status = "Checking \(game.name.isEmpty ? "the game" : game.name)'s files…"
            let path = game.exePath
            Task { @MainActor [weak self] in
                let found = await GameFiles.shared.check(path)
                guard let self else { return }
                self.startingGameID = nil
                if self.startCancelled {
                    self.engine.status = "\(game.name.isEmpty ? "The game" : game.name) was not started."
                } else if found {
                    self.play(requested, saved: saved, driverOverride: driverOverride, run: run, filesChecked: true)
                } else {
                    self.engine.status = ""
                    self.notAccessible(requested, saved: saved)
                }
            }
            return true
        }
        // A Wine setup that doesn't exist yet is prepared first, in its own window; the start goes on
        // when it is ready.
        let preparing = game
        if !SetupPreparation.shared.ensureSetup(for: preparing, then: { [weak self] ready in
            guard ready else { return }
            self?.play(requested, saved: saved, driverOverride: driverOverride, run: run, filesChecked: true)
        }) {
            return true
        }
        // Graphics the profile says the game doesn't run with: asked at every start (Profile.graphics).
        if let warning = game.graphicsWarning(driverOverride ?? game.driver) {
            let answer = Alerts.show("This game won't start with these graphics", warning, buttons: ["Use Automatic", "Run Anyway"])
            if answer == 0 {
                var updated = game
                updated.driver = .automatic
                if saved, var stored = library.game(game.id) { stored.driver = .automatic; library.save(stored) }
                return play(updated, saved: saved, driverOverride: nil, run: run, filesChecked: filesChecked)
            }
        }
        // Games whose profile needs a special driver (Detroit): warn once when another one is chosen.
        if let profile = library.profile(for: game), profile.defaultDriver == .kosmicKrispDetroit, GraphicsRuntime.hasKosmicKrispDetroit,
           ![.automatic, .kosmicKrispDetroit].contains(driverOverride ?? game.driver), !game.driverWarningShown {
            let chosen = driverOverride ?? game.driver
            let short = profile.name.components(separatedBy: ":").first ?? "Detroit"
            // KosmicKrisp starts the game but plays badly (tested 2026-10-28); other drivers do not start it.
            let answer = chosen == .kosmicKrisp
                ? Alerts.show("\(short) runs much better with MGT Detroit.",
                              "\(game.name) is set to \(DriverStore.shared.title(for: chosen)). With it the game runs at about half the frame rate and stutters a lot, and a new game freezes about a minute in.",
                              buttons: ["Use MGT Detroit", "Run Anyway"])
                : Alerts.show("\(short) needs MGT Detroit to start.",
                              "\(game.name) is set to \(DriverStore.shared.title(for: chosen)). Without MGT Detroit the game does not start.",
                              buttons: ["Use MGT Detroit", "Run Anyway"])
            var updated = game
            updated.driverWarningShown = true
            if answer == 0 { updated.driver = .automatic }
            if saved, library.game(game.id) != nil {
                var stored = library.game(game.id) ?? updated
                stored.driverWarningShown = true
                if answer == 0 { stored.driver = .automatic }
                library.save(stored)
            }
            return play(updated, saved: saved, driverOverride: answer == 0 ? nil : driverOverride, run: run)
        }
        var effective = game
        if let driverOverride { effective.chooseGraphics(driverOverride) }
        // Never a second cache because a disk is away: the user connects it or chooses the other place.
        if game.isInstalled, let problem = ShaderCaches.problem(for: effective, choice: effective.resolvedDriver) {
            Alerts.show("\(game.name.isEmpty ? "The game" : game.name) was not started",
                        "Its shader cache can't be used. \(problem)\n\nFix this, or choose the other cache location in the game's Advanced section.")
            return false
        }
        // This driver's own copy of the game's shader cache.
        guard DriverCaches.prepare(effective, driver: effective.driver) else { return false }
        // A game whose graphics are prepared by an offline build (Detroit): its build must be ready and its cache file in
        // the game's folder, or the game is not started (the Graphics Preparation window is shown instead). Called from
        // the old shader-cache flow until 70fd3f7, which dropped the call by mistake (2026-11-22: a start without the
        // cache file, so the game made its own long preparation).
        var graphicsGame = saved ? (library.game(game.id) ?? effective) : effective
        graphicsGame.driver = effective.driver
        if OfflineShaderBuild.applies(graphicsGame), !OfflineShaderBuild.shared.beforeLaunch(graphicsGame) { return false }
        let epicLaunch = (game.source == .epic && game.epicAppName != nil)
            || (game.source == .amazon && game.amazonID.map { Stores.amazonInstalled($0) != nil } == true)
        if !game.isInstalled && !epicLaunch {
            if case .problem(let message) = LaunchPlanner.plan(game, driverOverride: driverOverride, driverLog: !saved) {
                Alerts.show("\(game.name.isEmpty ? "The game" : game.name) cannot start", message)
            }
            return false
        }
        // A store launcher's session: its games folder or a game's folder is not there (a disk that is away). The
        // launcher takes such a game out of its own records, so the user decides.
        let away = StoreLaunchers.missingFolders(for: game)
        if !away.isEmpty {
            let answer = Alerts.show(away.count == 1 ? "A games folder is not connected" : "\(away.count) games folders are not connected",
                                     away.joined(separator: "\n") + "\n\nThe launcher may mark the games in it as not installed. Connect the disk first, or start anyway.",
                                     buttons: ["Cancel", "Start Anyway"])
            if answer == 0 { return false }
        }
        engine.status = "Starting \(game.name)…"
        startingGameID = game.id
        startCancelled = false
        LauncherPanels.closeAll()
        prepare(game, saved: saved) { [weak self] epic in
            guard let self else { return }
            defer { self.startingGameID = nil }
            guard !self.startCancelled else {
                self.engine.status = "\(game.name.isEmpty ? "The game" : game.name) was not started."
                return
            }
            self.engine.status = "Starting Windows for \(game.name)…"
            // Play (saved) keeps the driver's log off; Test Run turns it on.
            // A store launcher's game starts the launcher's session (the launcher's settings) with the game's own
            // program, which hands over to the launcher; the game's settings reach it through the setup's per-program
            // settings file, written by launch.py from the plan added below (StoreLaunchers).
            let session = StoreLaunchers.sessionGame(for: game)
            switch LaunchPlanner.plan(session ?? game, driverOverride: session == nil ? driverOverride : nil, epic: epic,
                                      driverLog: !saved, run: run) {
            case .problem(let message):
                Alerts.show("\(game.name.isEmpty ? "The game" : game.name) cannot start", message)
            case .ready(var request):
                StoreLaunchers.adjust(&request, for: game)
                if saved { self.library.markPlayed(game.id) }
                // A game that keeps its window mode in its own settings file gets the chosen mode written there.
                if let file = self.library.profile(for: game)?.settingsFile, let display = run.map({ $0.display }) ?? game.playDisplay {
                    GameSettingsWriter.apply(file, mode: display, game: game)
                }
                // The profile's optional mod: downloaded once when first needed, then the game folder matches the switch.
                let start = { [weak self] in
                    guard let self else { return }
                    if let line = GameMods.sync(game) { self.engine.report("log \(game.name): \(line)") }
                    if game.source == .xbox { return self.startXbox(game, request: request, effective: effective, saved: saved) }
                    var request = request
                    self.chooseWine(game, &request)
                    self.engine.launch(request) { [weak self] outcome in
                        self?.finished(outcome, game: effective, saved: saved)
                    }
                }
                if GameMods.needsDownload(game), let mod = GameMods.mod(for: game) {
                    self.engine.status = "Downloading \(mod.title) for \(game.name)…"
                    let destination = GameMods.downloadFolder(mod)
                    Task { @MainActor in
                        do {
                            try await GameMods.download(mod, into: destination)
                            self.engine.report("log \(game.name): downloaded \(mod.title) (\(mod.url))")
                        } catch {
                            Alerts.show("\(mod.title) was not downloaded", "\(error.localizedDescription)\n\n\(game.name) starts without it.")
                        }
                        start()
                    }
                } else {
                    start()
                }
            }
        }
        return true
    }

    /// The Wine of the game's setup (WineRuntimes), or in debug builds the one chosen in the game window, for launch.py
    /// (MGT_WINE_ROOT). Said in the log when it is not the one Wine.
    private func chooseWine(_ game: Game, _ request: inout LaunchRequest) {
        let root = WineRuntimes.root(for: game)
        request.environment["MGT_WINE_ROOT"] = root.path
        if root.standardizedFileURL.path != WineRuntimes.standard.standardizedFileURL.path {
            let name = game.name.isEmpty ? "The game" : game.name
            engine.report("\(name) runs on \(WineRuntimes.title(root))"
                          + (AppUpdate.isDebug && WineRuntimes.root(game.debugWine) != nil ? " (chosen in the game window, debug)" : " (its Wine setup's Wine)"))
        }
        if let own = WineRuntimes.debugSetup(for: game) {
            engine.report("\(game.name.isEmpty ? "The game" : game.name) runs in that Wine's own setup “\(own.name)”, as it is (debug)")
        }
    }

    /// Xbox (experimental): xodus-service started, then the run goes through `xodus-cli run` (Engine,
    /// LaunchRequest.xboxFolder) on the Wine of the game's setup (MGT_WINE_ROOT).
    private func startXbox(_ game: Game, request: LaunchRequest, effective: Game, saved: Bool) {
        let name = game.name.isEmpty ? "The game" : game.name
        guard XboxSupport.available else {
            Alerts.show("\(name) cannot start", "This build of MGT Launcher has no Xbox support.")
            return
        }
        guard XboxSupport.shared.signedIn else {
            Alerts.show("Sign in to Xbox first", "\(name) starts with your Xbox account's licence. Sign in, then press Play again.",
                        style: .informational)
            Stores.shared.signInRequest = .xbox
            return
        }
        guard let exe = game.exeURL, let folder = XboxSupport.gameFolder(for: exe) else {
            Alerts.show("\(name) cannot start", "This is not an Xbox install: Xodus's package file (.xodus-streaming.msixvc) is not in the game's folder. If the drive is not connected, connect it.")
            return
        }
        // The one Wine, like every other game, unless the game window (debug) chose another.
        engine.status = "Starting \(name) (Xbox licence)…"
        var request = request
        request.xboxFolder = folder.path
        if AppUpdate.isDebug, let other = ProcessInfo.processInfo.environment["MGT_DEBUG_XBOX_WINE"], !other.isEmpty {
            // Debug builds, an agent's comparison run only (scripts/diag/game_trial.sh): another Wine. Never set by the
            // app itself.
            request.environment["MGT_WINE_ROOT"] = other
            engine.report("Debug trial: \(name) runs on the Wine in \(other) (MGT_DEBUG_XBOX_WINE)")
        } else {
            chooseWine(game, &request)
        }
        XboxSupport.shared.startService(for: name)
        engine.launch(request) { [weak self] outcome in
            XboxSupport.shared.stopService()
            self?.finished(outcome, game: effective, saved: saved)
        }
    }

    /// Epic cloud saves, then Epic launch information. Saves are not backed up automatically: that made
    /// Play wait (up to ~30 s for games without known save folders); backups are manual (Back Up Now).
    private func prepare(_ game: Game, saved: Bool, then continuation: @escaping (Stores.EpicLaunch?) -> Void) {
        syncingSaves.insert(game.id)
        if game.source == .epic, Saves.syncEnabled(for: game), Stores.shared.epicSignedIn { engine.status = "Syncing Epic cloud saves for \(game.name)…" }
        Saves.syncEpic(game, beforeLaunch: true) { [weak self] in
            self?.syncingSaves.remove(game.id)
            self?.epicLaunchInfo(game, continuation: continuation)
        }
    }

    private func epicLaunchInfo(_ game: Game, continuation: @escaping (Stores.EpicLaunch?) -> Void) {
        let stores = Stores.shared
        guard !startCancelled else { return continuation(nil) }
        if (game.source == .epic && game.epicAppName != nil) || (game.source == .amazon && game.amazonID != nil) {
            engine.status = "Asking \(game.source.store?.short ?? "the store") for \(game.name)'s launch information…"
        }
        if game.source == .amazon, let id = game.amazonID {
            // Amazon games start from their fuel.json; nile adds the DRM variables. Without nile's record: the exe alone.
            let launch = { [weak self] in
                stores.amazonLaunchParameters(game) { launch in
                    if launch == nil { self?.engine.report("Amazon: no launch settings for \(game.name); starting the exe as it is.") }
                    continuation(launch)
                }
            }
            return checkStoreRecord(game, store: .amazon, id: id, signedIn: stores.amazonSignedIn,
                                    registered: launch, without: { continuation(nil) })
        }
        guard game.source == .epic, let app = game.epicAppName, stores.epicSignedIn else {
            return continuation(nil)
        }
        let offline = !game.epicLaunchWithLogin
        // With the login: Legendary's record must be this copy; a different one is offered to register first.
        guard offline else {
            return checkStoreRecord(game, store: .epic, id: app, signedIn: true,
                                    registered: { [weak self] in self?.epicLaunch(game, app: app, offline: false, continuation: continuation) },
                                    without: { continuation(nil) })
        }
        epicLaunch(game, app: app, offline: offline, continuation: continuation)
    }

    /// Play: the store's record (Legendary's, nile's) against the game's folder, in milliseconds.
    /// Same folder: `registered` runs. Another folder or none: a choice before the game starts, never a change on its
    /// own: Register and Play (the registration window, then `registered`), Play Without (the store's settings or
    /// login are left out), or Cancel.
    private func checkStoreRecord(_ game: Game, store: Store, id: String, signedIn: Bool,
                                  registered: @escaping () -> Void, without: @escaping () -> Void) {
        let stores = Stores.shared
        guard let root = stores.storeRoot(of: game, store: store), !stores.storeRecordMatches(store, id: id, root: root) else {
            return registered()
        }
        let name = game.name.isEmpty ? "The game" : game.name
        let what = store == .epic ? "Epic Login" : "Amazon Settings"
        let text = StoreRegistration.mismatchText(store: store, id: id, title: name, root: root)
        let cancel = { [weak self] in
            guard let self else { return }
            self.startCancelled = true
            without()
        }
        guard signedIn else {
            let answer = Alerts.show("\(name) is not registered with \(store.short) here",
                                     text + "\n\nSign in to \(store.short) to register this copy.",
                                     buttons: ["Play Without \(what)", "Cancel"], style: .informational)
            return answer == 0 ? without() : cancel()
        }
        let answer = Alerts.show("\(name) is registered with \(store.short) somewhere else",
                                 text + "\n\nRegister and Play registers this copy first. " + StoreRegistration.registerNote(store: store, id: id),
                                 buttons: ["Register and Play", "Play Without \(what)", "Cancel"], style: .informational)
        switch answer {
        case 0:
            engine.status = "Registering \(name) with \(store.short)…"
            StoreRegistration.start(store: store, id: id, title: name, folder: root) { [weak self] ok in
                if ok {
                    // Our own record names the same folder too (Uninstall moves that one to the Trash).
                    if let self, var stored = self.library.game(game.id), stored.installFolder != root.path {
                        stored.installFolder = root.path
                        self.library.save(stored)
                    }
                    return registered()
                }
                let again = Alerts.show("Play \(name) without \(store == .epic ? "your Epic login" : "Amazon's settings")?",
                                        "\(store.short) did not register this copy; the registration window says why.",
                                        buttons: ["Play Without \(what)", "Cancel"], style: .informational)
                again == 0 ? without() : cancel()
            }
        case 1: without()
        default: cancel()
        }
    }

    /// Legendary's launch information (with or without the login); a game Legendary does not know yet is registered
    /// at the .exe's top folder once, then asked again.
    private func epicLaunch(_ game: Game, app: String, offline: Bool, continuation: @escaping (Stores.EpicLaunch?) -> Void) {
        let stores = Stores.shared
        stores.epicLaunchParameters(app: app, offline: offline) { [weak self] result in
            switch result {
            case .success(let launch):
                continuation(launch)
            case .failure:
                // Not in Legendary's database yet (e.g. imported from Heroic): register it, then retry once.
                guard let folder = game.exeURL?.deletingLastPathComponent() else { return continuation(nil) }
                self?.engine.report("Epic: registering \(game.name) with Legendary")
                stores.epicImport(app: app, folder: Self.installRoot(of: folder)) { ok in
                    guard ok else {
                        self?.engine.report("Epic: no launch information for \(game.name); starting the exe without Epic login.")
                        return continuation(nil)
                    }
                    stores.epicLaunchParameters(app: app, offline: offline) { second in
                        continuation(try? second.get())
                    }
                }
            }
        }
    }

    /// The folder Legendary installed into: the exe's folder may be a sub-folder (Binaries/Win64).
    private static func installRoot(of folder: URL) -> URL {
        var current = folder
        for _ in 0..<4 {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: current.path)) ?? []
            if names.contains(".egstore") { return current }
            current.deleteLastPathComponent()
        }
        return folder
    }

    /// The exe can't be reached at Play: the drive is unplugged or asleep, or the files moved.
    private func notAccessible(_ game: Game, saved: Bool) {
        let name = game.name.isEmpty ? "The game" : game.name
        let folder = game.exeURL?.deletingLastPathComponent().path ?? ""
        let drive = folder.hasPrefix("/Volumes/") ? folder.split(separator: "/").dropFirst().first.map(String.init) : nil
        let hint = drive.map { "Is the drive “\($0)” connected? " } ?? ""
        let answer = Alerts.show("\(name)'s folder is not accessible anymore",
                                 "\(hint)MGT Launcher looked in \(folder).", buttons: ["Locate…", "Cancel"])
        guard answer == 0, saved, var stored = library.game(game.id) else { return }
        let panel = NSOpenPanel()
        panel.message = "Choose \(name)'s .exe."
        panel.directoryURL = game.exeURL?.deletingLastPathComponent()
        if let type = UTType(filenameExtension: "exe") { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        stored.exePath = url.path
        library.save(stored)
    }

    /// Stop: the running game, or a start that hasn't reached Wine yet (it stops after the current step).
    func stop() {
        if engine.runningGameID == nil, startingGameID != nil {
            startCancelled = true
            engine.status = "Stopping the start…"
            return
        }
        engine.stop()
    }

    func isStarting(_ id: String) -> Bool { startingGameID == id }

    /// A game in the game slot, or a store launcher's session or one of its games (LauncherSessions).
    func isRunning(_ game: Game) -> Bool { engine.runningGameID == game.id || LauncherSessions.shared.isRunning(game) }
    func isStarting(_ game: Game) -> Bool { startingGameID == game.id || LauncherSessions.shared.isStarting(game) }

    /// Stop for one tile: a launcher's session, one of its games' own programs, or the game in the game slot.
    func stop(_ game: Game) {
        let sessions = LauncherSessions.shared
        if engine.runningGameID != game.id, startingGameID != game.id, sessions.isRunning(game) || sessions.isStarting(game) {
            sessions.stop(game)
        } else {
            stop()
        }
    }

    /// Cancel beside "Starting…": ends this game's start only. A start that has just ended or become another game's
    /// is left alone (stop() would end whatever runs in the game slot).
    func cancelStart(_ game: Game) {
        if startingGameID == game.id {
            stop()
        } else if LauncherSessions.shared.isStarting(game) {
            LauncherSessions.shared.stop(game)
        }
    }

    /// Play is off while something else holds the game slot; a store launcher and its games do not use that slot.
    func playBlocked(_ game: Game) -> Bool {
        if StoreLaunchers.isLauncherCopy(game) { return true }
        return StoreLaunchers.inLauncherTab(game) ? engine.taskTitle != nil : engine.isBusy
    }

    private var runningTitle: String {
        guard let id = engine.runningGameID else { return "the running game" }
        return library.game(id)?.name ?? "the running game"
    }

    private func finished(_ outcome: LaunchOutcome, game: Game, saved: Bool) {
        AutoRun.note("outcome: \(outcome.title) driver=\(outcome.driverName) exit=\(outcome.exitCode) window=\(outcome.sawWindow) stoppedByUser=\(outcome.stoppedByUser) seconds=\(Int(outcome.runSeconds)) errors=\(outcome.errorCount) failed=\(outcome.failed)")
        DriverCaches.finish(game, driver: game.driver, outcome: outcome)
        // What the game met in play that its offline build did not have is taken in by a short run of the build.
        if saved, outcome.sawWindow, let current = library.game(game.id), OfflineShaderBuild.applies(current) {
            OfflineShaderBuild.shared.afterSession(current)
        }
        if saved {
            syncingSaves.insert(game.id)
            Saves.syncEpic(game, beforeLaunch: false) { [weak self] in self?.syncingSaves.remove(game.id) }
        }
        guard !outcome.stoppedByUser, !outcome.sawWindow else { return }
        var unique: [String] = []
        for line in outcome.problemLines where !unique.contains(line) { unique.append(line) }
        let lines = unique.suffix(8)
        if outcome.customDriver {
            // Custom drivers have unknown requirements: say why it failed instead of failing silently.
            let reason = lines.isEmpty
                ? "The game ended (exit \(outcome.exitCode)) before it opened a window, and the Vulkan loader printed nothing. Show Log has the full log."
                : lines.joined(separator: "\n")
            Alerts.notify("The custom driver “\(outcome.driverName)” did not load", reason)
        } else if outcome.exitCode != 0 {
            let reason = lines.isEmpty ? "The game ended (exit \(outcome.exitCode)) before it opened a window. Show Log has the details." : lines.joined(separator: "\n")
            Alerts.notify("\(outcome.title) did not start", reason + "\n\nTry other graphics.")
        }
    }

    // MARK: Store-aware actions

    enum StoreAction: Equatable {
        case install(Store)          // owned in a signed-in store
        case signIn(Store)           // sold in a store the user is not signed in to
        case getFree(Store)          // free game (Detroit demo)
        case locate                  // otherwise
    }

    /// What to offer for a game that is not on disk.
    func storeAction(for game: Game) -> StoreAction {
        let stores = Stores.shared
        let refs = allStoreRefs(for: game)
        for ref in refs where stores.isSignedIn(ref.store) && stores.owns(ref.store, ref.id) {
            return .install(ref.store)
        }
        if let free = refs.first(where: { $0.free == true }) {
            return stores.isSignedIn(free.store) ? .getFree(free.store) : .signIn(free.store)
        }
        if let ref = refs.first(where: { !stores.isSignedIn($0.store) }) {
            return .signIn(ref.store)
        }
        if let ref = refs.first, stores.isSignedIn(ref.store), stores.library(ref.store).isEmpty {
            // Signed in but the library is not loaded yet: offering install is the useful default.
            return .install(ref.store)
        }
        return .locate
    }

    /// The profile's store links plus the game's own (a profile matched by title or program name may carry no store id;
    /// the store it was installed from is then recorded on the game). The profile's link wins for the same store.
    func allStoreRefs(for game: Game) -> [StoreRef] {
        let profile = library.profile(for: game)?.stores ?? []
        return profile + storeRefs(for: game).filter { own in !profile.contains { $0.store == own.store } }
    }

    func storeRefs(for game: Game) -> [StoreRef] {
        var refs: [StoreRef] = []
        if let id = game.gogID { refs.append(StoreRef(store: .gog, id: id)) }
        if let app = game.epicAppName { refs.append(StoreRef(store: .epic, id: app)) }
        if let id = game.amazonID, Store.amazonEnabled { refs.append(StoreRef(store: .amazon, id: id)) }
        if let id = game.xboxID, XboxSupport.available { refs.append(StoreRef(store: .xbox, id: id)) }
        return refs
    }

    func title(for action: StoreAction) -> String {
        switch action {
        case .install(let store): return "Install from \(store.short)…"
        case .signIn(let store): return "Sign in to \(store.short)…"
        case .getFree(let store): return "Get & Install from \(store.short)…"
        case .locate: return "Import from Folder…"
        }
    }

    /// "Sold on GOG/Epic" for the profile, or nil.
    func soldOn(_ game: Game) -> String? {
        let refs = allStoreRefs(for: game)
        guard !refs.isEmpty else { return nil }
        return "Sold on " + refs.map(\.store.short).joined(separator: " and ")
    }

    func perform(_ action: StoreAction, for game: Game) {
        switch action {
        case .install(let store):
            install(game, from: store)
        case .signIn(let store):
            Stores.shared.signInRequest = store
        case .getFree(let store):
            // Legendary cannot claim free games: the user adds it to their account on the store page.
            if let ref = (library.profile(for: game)?.stores ?? []).first(where: { $0.store == store }) {
                let answer = Alerts.show("Add \(game.name) to your Epic account first",
                                         "It is free. MGT Launcher opens its Epic store page; click Get there, then come back and choose Install from Epic… (MGT Launcher reloads your library).",
                                         buttons: ["Open Store Page", "Install Now", "Cancel"], style: .informational)
                if answer == 0 {
                    Stores.shared.openStorePage(ref)
                } else if answer == 1 {
                    install(game, from: store)
                }
            }
        case .locate:
            importFromFolder(game)
        }
    }

    /// Stores a game is sold on (the Install menu lists these, then Import from Folder…).
    func installStores(for game: Game) -> [StoreRef] {
        allStoreRefs(for: game)
    }

    /// The store install the user chose and that waits for sign-in.
    private var pendingInstall: (gameID: String, store: Store)?

    /// "Install from GOG/Epic": signs in first only when needed, then installs.
    func installFrom(_ store: Store, game: Game) {
        let stores = Stores.shared
        guard let ref = installStores(for: game).first(where: { $0.store == store }) else { return }
        guard stores.isSignedIn(store) else {
            pendingInstall = (game.id, store)
            stores.signInRequest = store
            return
        }
        // Library loaded and the game is not in it: free games are claimed on the store page, others bought there.
        if !stores.library(store).isEmpty && !stores.owns(store, ref.id) {
            if ref.free == true { return perform(.getFree(store), for: game) }
            let answer = Alerts.show("\(game.name) is not in your \(store.title) library",
                                     "Buy or add it on the store page, then choose Install from \(store.short) again.",
                                     buttons: ["Open Store Page", "Cancel"], style: .informational)
            if answer == 0 { stores.openStorePage(ref) }
            return
        }
        install(game, from: store)
    }

    /// After a successful sign-in from the sign-in sheet: continues the install that asked for it.
    func signedIn(_ store: Store) {
        guard let pending = pendingInstall, pending.store == store else { return }
        pendingInstall = nil
        guard let game = library.game(pending.gameID), !game.isInstalled else { return }
        installFrom(store, game: game)
    }

    /// The sign-in sheet was closed without signing in.
    func signInCancelled(_ store: Store) {
        if pendingInstall?.store == store { pendingInstall = nil }
    }

    /// Opens the install window of the store this game is sold on, or the folder picker.
    func showInstall(_ game: Game) {
        guard let store = installStores(for: game).first?.store else { return importFromFolder(game) }
        AppState.shared.installSearch[store] = game.name
        openInstallWindow?(store)
    }

    func canUpdate(_ game: Game) -> Bool {
        let stores = Stores.shared
        guard game.isInstalled, stores.installs[game.id] == nil, OfflineShaderBuild.shared.lockReason(game) == nil else { return false }
        switch game.source {
        case .gog: return stores.gogSignedIn && game.gogID != nil
        case .epic: return stores.epicSignedIn && game.epicAppName != nil
        case .amazon: return Store.amazonEnabled && stores.amazonSignedIn && game.amazonID != nil
        case .xbox: return XboxSupport.available && XboxSupport.shared.signedIn && game.xboxID != nil
        case .folder: return false
        }
    }

    /// Check for Update on GOG/Epic: asks the store first; only a found update is offered, and it runs after the
    /// saves are backed up. A failed check offers the old behaviour (update anyway).
    func checkForUpdate(_ game: Game) {
        guard engine.runningGameID != game.id else {
            Alerts.show("\(game.name) is running", "Quit the game before updating it.")
            return
        }
        engine.status = "Checking \(game.name) for updates…"
        Stores.shared.checkUpdate(game) { [weak self] result in
            guard let self else { return }
            self.engine.status = ""
            Stores.shared.recordUpdateCheck(game.id, result)
            switch result {
            // The answer arrives in a main-queue job (the store tool's exit): asked from the run loop, so the alert
            // does not hold the app's other main-queue work while it is open (Epic's "up to
            // date" alert could not be closed).
            case .upToDate(let version):
                Alerts.ask("\(game.name) is up to date", version.isEmpty ? "" : "Version \(version).", style: .informational)
            case .available(let installed, let latest):
                var versions = ""
                if !installed.isEmpty || !latest.isEmpty {
                    versions = "Installed: \(installed.isEmpty ? "unknown" : installed)\nNew: \(latest.isEmpty ? "unknown" : latest)\n\n"
                }
                Alerts.ask("Update \(game.name)?",
                           versions + "Only the changed files are downloaded, in the background. Your saves are backed up first.",
                           buttons: ["Update", "Later"]) { answer in
                    if answer == 0 { self.backUpThenUpdate(game) }
                }
            case .failed(let message):
                Alerts.ask("Couldn't check \(game.name) for updates", message + "\n\nYou can update anyway; if there is nothing new, little is downloaded.",
                           buttons: ["Update Anyway", "Cancel"]) { answer in
                    if answer == 0 { self.backUpThenUpdate(game) }
                }
            }
        }
    }

    /// Update from the install window's row, which already shows both versions: no second question.
    func updateNow(_ game: Game) {
        guard engine.runningGameID != game.id else {
            Alerts.show("\(game.name) is running", "Quit the game before updating it.")
            return
        }
        guard canUpdate(game) else { return }
        backUpThenUpdate(game)
    }

    /// Verify and Repair Files: not for Xbox games (Xodus checks only that each file is there at its full length).
    func offersVerify(_ game: Game) -> Bool { game.source != .xbox }

    private func backUpThenUpdate(_ game: Game) {
        engine.status = "Backing up \(game.name)'s saves before the update…"
        Saves.backUp(game, label: "before update") { [weak self] _ in self?.update(game) }
    }

    func update(_ game: Game) {
        // A half-finished update leaves a note on the tile until the next run or a good update.
        let finished: (Bool) -> Void = { [weak self] ok in
            // The last check's answer is out of date now; a window that checks updates asks again.
            Stores.shared.recordUpdateCheck(game.id, nil)
            if ok {
                self?.engine.failureNote.removeValue(forKey: game.id)
                if let store = game.source.store { Stores.shared.checkInstalledForUpdates(store) }
            } else if Stores.shared.installs[game.id] == nil {
                self?.engine.failureNote[game.id] = game.source == .xbox
                    ? "Update didn't finish, and the game won't start until it does. Check for Update again to resume it."
                    : "Update didn't finish. Check for Update again, or Verify and Repair Files."
            }
        }
        if game.source == .epic, let app = game.epicAppName {
            Stores.shared.install(gameID: game.id, title: game.name, store: .epic, storeID: app,
                                  into: game.exeURL?.deletingLastPathComponent() ?? Paths.support, update: true) { finished($0 != nil) }
        } else if game.source == .amazon, let id = game.amazonID {
            Stores.shared.install(gameID: game.id, title: game.name, store: .amazon, storeID: id,
                                  into: game.exeURL?.deletingLastPathComponent() ?? Paths.support, update: true) { finished($0 != nil) }
        } else if game.source == .xbox, let id = game.xboxID {
            // In place, in the folder with Xodus's install record (also a game imported from a folder: import needs it).
            guard let root = XboxSupport.installRoot(exe: game.exeURL, installFolder: game.installFolder) else {
                Alerts.show("\(game.name) can't be updated", "Xodus's install record was not found in its folder. If the game is on an external drive, connect it and try again.")
                return
            }
            Stores.shared.install(gameID: game.id, title: game.name, store: .xbox, storeID: id, into: root, update: true) { [weak self] exe in
                // A new version may name another program; keep the game pointing at the one its config names now.
                if let exe, var saved = self?.library.game(game.id), saved.exePath != exe.path,
                   FileManager.default.fileExists(atPath: exe.path) {
                    saved.exePath = exe.path
                    self?.library.save(saved)
                }
                finished(exe != nil)
            }
        } else {
            Stores.shared.gogUpdate(game) { finished($0) }
        }
    }

    /// "GOG" or "Epic" for a game installed from that store, nil otherwise: store menu items show only for these.
    func storeName(for game: Game) -> String? {
        guard game.isInstalled else { return nil }
        switch game.source {
        case .gog: return game.gogID == nil ? nil : "GOG"
        case .epic: return game.epicAppName == nil ? nil : "Epic"
        case .amazon: return game.amazonID == nil || !Store.amazonEnabled ? nil : "Amazon"
        case .xbox: return game.xboxID == nil || !XboxSupport.available ? nil : "Xbox"
        case .folder: return nil
        }
    }

    func verify(_ game: Game) {
        switch game.source {
        case .epic: Stores.shared.epicVerify(game) { _ in }
        case .amazon: Stores.shared.amazonVerify(game) { _ in }
        case .xbox: return
        default: Stores.shared.gogVerify(game) { _ in }
        }
    }

    /// Installs from a store into a folder the user chooses (default: next to other games).
    func install(_ game: Game, from store: Store) {
        if refuseWhileRemoving(game.id, name: game.name) { return }
        guard let ref = allStoreRefs(for: game).first(where: { $0.store == store }) else { return }
        guard BrokenGames.mayInstall(game.name, library.profile(for: game)?.broken(for: store)) else { return }
        // The size is asked for while the user picks a folder (GOG's tool takes about 9 seconds).
        let wait = SizeWait()
        Stores.shared.installSize(store: store, id: ref.id) { size in
            wait.size = size
            wait.answered = true
            let then = wait.then
            wait.then = nil
            then?(size)
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Install Here"
        panel.message = "Choose a folder for \(game.name). MGT Launcher puts the game in a sub-folder."
        panel.directoryURL = defaultInstallFolder(for: store)
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let go: (Int64?) -> Void = { [weak self] size in
            guard let self, self.confirmSpace(for: game, store: store, size: size, folder: folder) else { return }
            self.install(game, from: store, into: folder, includeDLC: false)
        }
        if wait.answered { return go(wait.size) }
        // Not answered yet: up to 15 seconds more, then the question comes without the size.
        let status = "Checking the size of \(game.name)…"
        Engine.shared.status = status
        wait.then = { size in
            if Engine.shared.status == status { Engine.shared.status = "" }
            go(size)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(15))
            guard let then = wait.then else { return }
            wait.then = nil
            then(nil)
        }
    }

    /// The answer of a size lookup that may come after the folder was chosen.
    private final class SizeWait {
        var size: Int64?
        var answered = false
        var then: ((Int64?) -> Void)?
    }

    /// Starts the download. The install windows have already shown the size and free space.
    func install(_ game: Game, from store: Store, into folder: URL, includeDLC: Bool) {
        guard let ref = allStoreRefs(for: game).first(where: { $0.store == store }) else { return }
        UserDefaults.standard.set(folder.path, forKey: "lastInstallFolder")
        let id = game.id
        let exeNames = library.profile(for: game)?.exeNames ?? []
        Stores.shared.install(gameID: id, title: game.name, store: store, storeID: ref.id, into: folder, includeDLC: includeDLC) { [weak self] result in
            guard let self, let result else { return }
            var exe: URL? = result.pathExtension.lowercased() == "exe" ? result : nil
            if exe == nil { exe = exeNames.lazy.compactMap { Self.find($0, under: folder) }.first }
            if exe == nil, store == .gog { exe = Self.gogGameExe(id: ref.id, under: folder) }
            if exe == nil {
                let panel = NSOpenPanel()
                panel.directoryURL = folder
                panel.message = "The download finished. Choose the game's .exe."
                if let type = UTType(filenameExtension: "exe") { panel.allowedContentTypes = [type] }
                if panel.runModal() == .OK { exe = panel.url }
            }
            guard let exe, var saved = self.library.game(id) else { return }
            saved.exePath = exe.path
            // The game's own folder inside the chosen one: what uninstalling may move to the Trash, never the chosen folder.
            let inside = exe.standardizedFileURL.path.dropFirst(folder.standardizedFileURL.path.count).split(separator: "/").first
            if let inside, exe.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/") {
                saved.installFolder = folder.appendingPathComponent(String(inside)).path
            }
            saved.source = store.source
            saved.setStoreID(store, ref.id)
            // Xbox games get the Xbox games setup at once, as Import from Folder does (not first at Play).
            if store == .xbox, let setup = XboxSupport.wineSetup(for: saved) {
                saved.prefixChoice = .custom
                saved.wineSetupID = setup.id
            }
            self.library.save(saved)
        }
    }

    /// Shows the size the store reported (`size`, on disk) and the free space on the chosen drive.
    /// Returns false when the user cancels.
    private func confirmSpace(for game: Game, store: Store, size: Int64?, folder: URL) -> Bool {
        let available = DiskSpace.free(at: folder) ?? 0
        // Downloads already running or paused on this drive still need their rest.
        let pending = available > 0 ? Stores.shared.pendingBytes(onVolumeOf: folder) : 0
        let free = available > 0 ? max(1, available - pending) : 0
        let format = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        let sizeLine = size.map { "Size on disk: about \(format($0))." } ?? "\(store.title) did not report the size."
        let freeLine = free <= 0 ? ""
            : pending > 0 ? "Free space on this drive: \(format(free)) (\(format(available)) less \(format(pending)) for downloads already running)."
            : "Free space on this drive: \(format(free))."
        if let size, free > 0, size > free {
            Alerts.show("Not enough space for \(game.name)", "\(sizeLine) \(freeLine) Choose a folder on a drive with more space.")
            return false
        }
        // The store's folder (InstallFolders): offered while none is set or another one was chosen.
        let remember = InstallFolders.shared.isDefault(folder, for: store) ? nil
            : InstallFolders.shared.folder(for: store) == nil ? "Install, Always Install \(store.short) Games Here"
            : "Install, Make This the \(store.short) Folder"
        let buttons = ["Install"] + (remember.map { [$0] } ?? []) + ["Cancel"]
        let answer = Alerts.show("Install \(game.name)?", "Into \(folder.path).\n\n\(sizeLine) \(freeLine)",
                                 buttons: buttons, style: .informational)
        if remember != nil, answer == 1 { InstallFolders.shared.set(folder, for: store) }
        return answer < buttons.count - 1
    }

    /// The store's own install folder when one is set (InstallFolders), else the general default below.
    func defaultInstallFolder(for store: Store) -> URL? {
        InstallFolders.shared.folder(for: store) ?? defaultInstallFolder()
    }

    func defaultInstallFolder() -> URL? {
        if let last = UserDefaults.standard.string(forKey: "lastInstallFolder") { return URL(fileURLWithPath: last) }
        // Same drive as the other games: the parent of an existing game's install folder.
        if let exe = library.profiles.compactMap(\.exeURL).first {
            return exe.deletingLastPathComponent().deletingLastPathComponent()
        }
        return nil
    }

    /// "Import from Folder…": a copy already on disk becomes a store install, as if downloaded (like
    /// Heroic). GOG (DRM-free): GOG's goggame-<id>.info in the copy makes it a GOG game; setRegistry, GOG's
    /// dependencies and the update check then work from the folder at launch. Epic: Legendary registers the copy
    /// with the user's account (`legendary import`), so launches log in and updates, saves and uninstall work.
    /// Amazon: nile checks the files and registers the copy (`nile import`), so fuel.json and the DRM variables apply.
    /// `store`: the install window it was chosen in (that store's files are required). Without one (the Install
    /// menu), the copy's files decide, else it is a plain folder game. `isNew`: `game` is not in the library yet; it
    /// is added only when the import succeeds, then `added` runs.
    func importFromFolder(_ game: Game, store: Store? = nil, isNew: Bool = false, added: ((Game) -> Void)? = nil) {
        let names = library.profile(for: game)?.exeNames ?? []
        let refs = installStores(for: game)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.prompt = "Import"
        panel.message = "Choose the folder of \(game.name)'s \(store.map { $0.short + " " } ?? "")install" +
            (names.isEmpty ? " or its .exe." : " (MGT Launcher looks for \(names.joined(separator: " or "))).")
        panel.directoryURL = defaultInstallFolder()
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        let start = picked.hasDirectoryPath ? picked : picked.deletingLastPathComponent()

        // Xbox (experimental): a folder Xodus installed (its package file and the game's MicrosoftGame.config, which
        // names the program and the store id). Nothing to register: the licence is fetched at every launch.
        if store == .xbox || (store == nil && XboxSupport.available),
           let root = Self.storeRoot(marker: ".xodus-streaming.msixvc", from: start),
           let config = XboxSupport.config(root),
           let exe = XboxSupport.program(config, names: names.isEmpty ? XboxSupport.programNames(gameID: nil, storeID: config.storeID) : names) {
            guard var saved = isNew ? game : library.game(game.id) else { return }
            saved.exePath = exe.path
            saved.source = .xbox
            if let id = config.storeID { saved.xboxID = id }
            saved.installFolder = root.path
            // A copy the store lists under another title: its profile by the store id, else by its program and title or
            // folder, so its settings are there at once and not only after the next start's linking.
            var isNew = isNew
            if isNew, let profile = config.storeID.flatMap({ library.bundledProfile(store: .xbox, id: $0) }) ?? library.match(saved).sureID.flatMap(library.bundledProfile(id:)),
               var shipped = library.game(profile.id), shipped.exePath.isEmpty, library.isUsed(shipped) {
                // (A game that was in the library before: its settings are used again. Any other is linked when it is added.)
                (shipped.exePath, shipped.source) = (saved.exePath, saved.source)
                (shipped.xboxID, shipped.installFolder) = (saved.xboxID, saved.installFolder)
                saved = shipped
                isNew = false
            }
            if let setup = XboxSupport.wineSetup(for: saved) { saved.prefixChoice = .custom; saved.wineSetupID = setup.id }
            if isNew { library.addCustom(saved) } else { library.save(saved) }
            library.setChecked(saved.id, true)
            engine.report("Xbox: \(saved.name) imported from \(root.path)")
            added?(saved)
            return
        }

        // Which store's files the copy has, and the game's top folder (where they are).
        var copy: (store: Store, id: String, root: URL)?
        if store == nil || store == .gog, let id = refs.first(where: { $0.store == .gog })?.id,
           let root = Self.storeRoot(marker: "goggame-\(id).info", from: start) {
            copy = (.gog, id, root)
        } else if store == .epic, let app = refs.first(where: { $0.store == .epic })?.id {
            // Chosen in Epic's install window: the folder the user picked is the game's folder. Legendary's import
            // decides whether it is a copy of the game (it reads Epic's file list itself); the launcher does not
            // second-guess it with marker files (our own installs have no .egstore).
            copy = (.epic, app, start)
        } else if store == nil, let app = refs.first(where: { $0.store == .epic })?.id,
                  let root = Self.storeRoot(marker: ".egstore", from: start) {
            copy = (.epic, app, root)
        } else if store == nil || store == .amazon, Store.amazonEnabled, let id = refs.first(where: { $0.store == .amazon })?.id,
                  let root = Self.storeRoot(marker: "fuel.json", from: start) {
            copy = (.amazon, id, root)
        }
        if let store, copy == nil {
            let looked: String
            switch store {
            case .gog: looked = "MGT Launcher looked for GOG's file goggame-\(refs.first { $0.store == .gog }?.id ?? "<id>").info in \(start.path) (three folders up and down). GOG's installer, GOG Galaxy and Heroic leave it in the game's folder."
            case .epic: looked = "MGT Launcher looked for Epic's .egstore folder in \(start.path) (three folders up and down). The Epic Games Launcher, Heroic and Legendary leave it in the game's folder."
            case .amazon: looked = "MGT Launcher looked for Amazon's fuel.json in \(start.path) (three folders up and down). The Amazon Games app, Heroic and nile leave it in the game's folder."
            case .xbox: looked = "MGT Launcher looked for Xodus's package file (.xodus-streaming.msixvc) and MicrosoftGame.config in \(start.path) (three folders up and down). Only games installed by MGT Launcher or Xodus can be imported."
            }
            Alerts.show("This is not a \(store.short) install of \(game.name)",
                        looked + "\n\nTo use this copy anyway, add its .exe with Add a Game.")
            return
        }

        var exe: URL? = picked.hasDirectoryPath ? nil : picked
        let searchRoot = copy?.root ?? picked
        // Epic: Legendary names the .exe from Epic's file list once the copy is registered (below).
        if exe == nil, copy?.store != .epic { exe = names.lazy.compactMap { Self.find($0, under: searchRoot) }.first }
        if exe == nil, let copy, copy.store == .gog { exe = Self.gogGameExe(id: copy.id, under: copy.root) }
        if exe == nil, let copy, copy.store == .amazon { exe = Stores.amazonFuel(copy.root)?.exe }
        // Epic: Legendary names the .exe from Epic's manifest once the copy is registered (as Heroic does),
        // so nobody is asked for it. Elsewhere the user chooses it when no name is known.
        if exe == nil, copy?.store != .epic {
            exe = Self.askForExe(names: names, in: searchRoot)
            if exe == nil { return }
        } else if !picked.hasDirectoryPath, !names.isEmpty,
                  !names.contains(where: { $0.caseInsensitiveCompare(picked.lastPathComponent) == .orderedSame }) {
            let answer = Alerts.show("This is not \(names.joined(separator: " or "))",
                                     "\(game.name)'s profile expects \(names.joined(separator: " or ")). Use \(picked.lastPathComponent) anyway?",
                                     buttons: ["Use Anyway", "Cancel"])
            guard answer == 0 else { return }
        }
        guard var saved = isNew ? game : library.game(game.id) else { return }

        let finish: (GameSource, URL?, URL) -> Void = { [weak self] source, root, exe in
            guard let self else { return }
            saved.exePath = exe.path
            saved.source = source
            if let root { saved.installFolder = root.path }
            if isNew { self.library.addCustom(saved) } else { self.library.save(saved) }
            self.library.setChecked(saved.id, true)
            added?(saved)
        }
        guard let copy else { return exe.map { finish(.folder, nil, $0) } ?? () }
        // GOG is DRM-free: nothing to register (Heroic's gogdl import only reads goggame-<id>.info, which the
        // update check reads itself). setRegistry and GOG's dependencies run at the first launch.
        if copy.store == .gog { return exe.map { finish(.gog, copy.root, $0) } ?? () }

        // Epic and Amazon: the store tool must know the copy, as after its own download (Heroic's import).
        let signedIn = copy.store == .epic ? Stores.shared.epicSignedIn : Stores.shared.amazonSignedIn
        guard signedIn else {
            Alerts.show("Sign in to \(copy.store.short) first", "\(game.name) is imported through your \(copy.store.short) account, so it starts with your login and gets updates. Sign in, then choose Import from Folder… again.",
                        style: .informational)
            Stores.shared.signInRequest = copy.store
            return
        }
        engine.status = copy.store == .epic ? "Registering \(game.name) with Epic…"
            : "Checking \(game.name)'s files with Amazon (this can take a few minutes)…"
        // Shown on the game's row in the install window, so the click visibly starts something.
        let rowKey = "\(copy.store.rawValue):\(copy.id)"
        Stores.shared.imports[rowKey] = copy.store == .epic ? "Registering with Epic…" : "Checking files with Amazon…"
        let done: (Bool) -> Void = { [weak self] ok in
            Stores.shared.imports.removeValue(forKey: rowKey)
            guard let self else { return }
            self.engine.status = ""
            // Refused or no answer: the registration window already says why (StoreRegistration).
            guard ok else { return }
            self.engine.report("\(copy.store.short): \(game.name) imported from \(copy.root.path)")
            if let exe { return finish(copy.store.source, copy.root, exe) }
            Stores.shared.epicInstalledExe(copy.id) { found in
                if let found, FileManager.default.fileExists(atPath: found.path) {
                    return finish(copy.store.source, copy.root, found)
                }
                // Epic registered the copy but names no .exe that exists: the user picks it (from the run loop,
                // as this runs in Legendary's completion).
                RunLoop.main.perform(inModes: [.default]) {
                    if let chosen = Self.askForExe(names: names, in: copy.root) { finish(copy.store.source, copy.root, chosen) }
                }
            }
        }
        // The folder chosen here wins: the store's tool keeps one folder per game (Legendary refuses a second: "Game is
        // already installed!"), so its earlier record, wherever it points, is removed first (game files untouched);
        // then the tool registers this folder, step by step, with a time limit, in its own window.
        guard !StoreRegistration.isRunning(copy.store, copy.id) else {
            engine.status = ""; Stores.shared.imports.removeValue(forKey: rowKey); return
        }
        StoreRegistration.start(store: copy.store, id: copy.id, title: game.name, folder: copy.root, completion: done)
    }

    /// Asks for the game's .exe when its name is not known or not found. Nil when cancelled.
    static func askForExe(names: [String], in folder: URL) -> URL? {
        let answer = Alerts.show(names.isEmpty ? "Choose the game's .exe" : "\(names.joined(separator: " or ")) was not found",
                                 "MGT Launcher looked in \(folder.path) and three folders down. Choose the .exe yourself?",
                                 buttons: ["Choose .exe…", "Cancel"])
        guard answer == 0 else { return nil }
        let panel = NSOpenPanel()
        panel.directoryURL = folder
        if let type = UTType(filenameExtension: "exe") { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// The file or folder a store leaves in this game's top folder; nil for a game from no store.
    static func storeMarker(of game: Game) -> String? {
        switch game.source {
        case .gog: return (game.gogID ?? GameLibrary.shared.profile(for: game)?.stores.first { $0.store == .gog }?.id).map { "goggame-\($0).info" }
        case .epic: return ".egstore"
        case .amazon: return "fuel.json"
        case .xbox: return ".xodus-streaming.msixvc"
        case .folder: return nil
        }
    }

    /// The folder holding a store's marker file or folder: the chosen folder, up to three folders above it (an .exe
    /// or Binaries/Win64 was chosen) or three below (a library folder was chosen).
    static func storeRoot(marker: String, from start: URL) -> URL? {
        var folder = start
        for _ in 0...3 {
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(marker).path) { return folder }
            folder.deleteLastPathComponent()
        }
        return find(marker, under: start)?.deletingLastPathComponent()
    }

    /// The game's .exe from GOG's own record of the install (goggame-<id>.info): the task marked as the
    /// game, the primary one among those if several; otherwise the primary task, which can be a launcher.
    nonisolated static func gogGameExe(id: String, under folder: URL) -> URL? {
        struct Info: Decodable {
            struct Task: Decodable { var isPrimary: Bool?; var type: String?; var category: String?; var path: String? }
            var playTasks: [Task]?
        }
        guard let file = find("goggame-\(id).info", under: folder),
              let info = try? JSONDecoder().decode(Info.self, from: Data(contentsOf: file)) else { return nil }
        let tasks = (info.playTasks ?? []).filter { $0.type == "FileTask" && $0.path?.lowercased().hasSuffix(".exe") == true }
        let games = tasks.filter { $0.category == "game" }
        let chosen = games.first { $0.isPrimary == true } ?? games.first ?? tasks.first { $0.isPrimary == true }
        guard let path = chosen?.path?.replacingOccurrences(of: "\\", with: "/") else { return nil }
        let exe = file.deletingLastPathComponent().appendingPathComponent(path)
        return FileManager.default.fileExists(atPath: exe.path) ? exe : nil
    }

    /// Looks for an executable up to three folders deep.
    nonisolated static func find(_ name: String, under folder: URL) -> URL? {
        var queue: [(URL, Int)] = [(folder, 0)]
        while !queue.isEmpty {
            let (current, depth) = queue.removeFirst()
            let candidate = current.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            guard depth < 3 else { continue }
            let children = (try? FileManager.default.contentsOfDirectory(
                at: current, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
            for child in children where child.hasDirectoryPath { queue.append((child, depth + 1)) }
        }
        return nil
    }

    // MARK: Adding games

    /// Adds the game the Add a Game window shows, with every setting chosen there. `draftID`: the id the window started
    /// with; another id is a game taken off the library before, whose settings the window filled in.
    @discardableResult
    func add(_ draft: Game, draftID: String, dlssChosen: Bool) -> String {
        var game = draft
        game.name = game.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if game.name.isEmpty, let exe = game.exeURL { game.name = Self.suggestedName(for: exe) }
        if game.id == draftID {
            library.addCustom(game, dlssChosen: dlssChosen)
            if let saved = library.game(game.id) { Covers.shared.fetchIfMissing(saved, library: library) }
        } else {
            if let cover = game.coverFile, (cover as NSString).deletingPathExtension == draftID {
                game.coverFile = Covers.shared.move(cover, to: game.id) ?? library.game(game.id)?.coverFile
            }
            library.save(game)
            library.setChecked(game.id, true)
        }
        return game.id
    }

    /// Adds an .exe without the window (AutoRun): offers a matching bundled profile, otherwise creates a custom profile.
    /// Returns the id of the game to open.
    @discardableResult
    func addExecutable(_ exe: URL, match: ProfileMatcher.Answer) -> String? {
        if let existing = library.game(forExe: exe.path) {
            library.setChecked(existing.id, true)
            return existing.id
        }
        var declined = false
        if let profile = match.anyID.flatMap(library.bundledProfile(id:)) {
            let answer = Alerts.show(match.sureID != nil ? "This looks like \(profile.name)" : "This may be \(profile.name)",
                                     "Use its game profile? It has the recommended driver and settings.",
                                     buttons: ["Use Profile", "Create Custom Profile", "Cancel"], style: .informational)
            if answer == 0 {
                var game = Game()
                game.exePath = exe.path
                game.name = profile.name
                game.gogID = Self.gogInfo(near: exe)?.id
                game.source = Self.source(of: exe, profile: profile)
                library.link(profile.id, to: &game)
                library.addCustom(game)
                return game.id
            }
            if answer == 2 { return nil }
            declined = true
        }
        var game = Game()
        game.exePath = exe.path
        // "Create Custom Profile" over a matching profile: the user's choice; the start-up linking leaves it alone.
        if declined { game.notLinked = true }
        game.name = Self.suggestedName(for: exe)
        game.gogID = Self.gogInfo(near: exe)?.id
        game.driver = NewGameGraphics.choice
        game.source = .folder
        library.addCustom(game)
        return game.id
    }

    /// Where a profile's game added by its .exe comes from: GOG when its folder has GOG's record and GOG sells it.
    static func source(of exe: URL, profile: BundledProfile) -> GameSource {
        GameLibrary.isGOGFolder(exe.deletingLastPathComponent()) && profile.store(.gog) != nil ? .gog : .folder
    }

    /// GOG's record next to an install (goggame-<id>.info in the exe's folder or up to three above it): the game's
    /// id and name. The base game's file wins over DLC files (gameId == rootGameId).
    nonisolated static func gogInfo(near exe: URL) -> (id: String, name: String)? {
        var folder = exe.deletingLastPathComponent()
        for _ in 0...3 {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasPrefix("goggame-") && $0.hasSuffix(".info") }.sorted()
            var found: [(id: String, name: String, base: Bool)] = []
            for file in names {
                guard let data = try? Data(contentsOf: folder.appendingPathComponent(file)),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = object["gameId"] as? String, let name = object["name"] as? String else { continue }
                found.append((id, cleanTitle(name), (object["rootGameId"] as? String).map { $0 == id } ?? true))
            }
            if let pick = found.first(where: \.base) ?? found.first { return (pick.id, pick.name) }
            let parent = folder.deletingLastPathComponent()
            if parent.path == folder.path { break }
            folder = parent
        }
        return nil
    }

    /// Store titles without trademark signs: "Middle-earth™: Shadow of War™" → "Middle-earth: Shadow of War".
    nonisolated static func cleanTitle(_ title: String) -> String {
        title.replacingOccurrences(of: "™", with: "").replacingOccurrences(of: "®", with: "").replacingOccurrences(of: "©", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    /// File names as words: "MirrorsEdge" → "Mirrors Edge", "hollow_knight" → "hollow knight".
    static func spacedName(_ name: String) -> String {
        var result = ""
        var previous: Character?
        for character in name.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ") {
            if let previous, character.isUppercase, previous.isLowercase || previous.isNumber { result.append(" ") }
            result.append(character)
            previous = character
        }
        return result.split(separator: " ").joined(separator: " ")
    }

    /// "…/Hollow Knight/hollow_knight.exe" → "Hollow Knight"; a GOG install's own name when its record is there.
    static func suggestedName(for exe: URL) -> String {
        if let info = gogInfo(near: exe) { return info.name }
        let folder = exe.deletingLastPathComponent().lastPathComponent
        let generic = ["bin", "binaries", "win64", "x64", "x86", "win32", "game", "shipping", "system32"]
        if !folder.isEmpty, folder != "/", !generic.contains(folder.lowercased()) {
            return folder.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        }
        return spacedName(exe.deletingPathExtension().lastPathComponent)
    }

    /// Checking a profile shows its tile ("Not installed" until installed or imported). Nothing else starts.
    func check(_ id: String) {
        library.setChecked(id, true)
    }

}

/// The launcher tabs' Settings panels (their open state is kept as "launcherSettingsOpen"; LauncherTabs). The state
/// lasts one run of the app: every start shows them closed.
enum LauncherPanels {
    /// A game or a store launcher is being started, or the app starts: every open panel closes.
    static func closeAll() { UserDefaults.standard.set("", forKey: "launcherSettingsOpen") }
}

/// The questions before a game that no longer works (BrokenMark) is installed or started. Never refused.
@MainActor
enum BrokenGames {
    /// Games the user always plays anyway: id → the mark's day, so a new mark asks again.
    private static let key = "brokenGamesPlayedAnyway"

    static func mayInstall(_ name: String, _ mark: BrokenMark?) -> Bool {
        guard let mark else { return true }
        return Alerts.show("\(name) is marked as broken", mark.line + "\n\nYou can install it, but it probably won't work.",
                           buttons: ["Cancel", "Install Anyway"]) == 1
    }

    static func mayPlay(_ game: Game) -> Bool {
        guard let mark = GameLibrary.shared.brokenMark(game) else { return true }
        var known = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        if known[game.id] == mark.since { return true }
        let answer = Alerts.show("\(game.name) is marked as broken", mark.line,
                                 buttons: ["Cancel", "Play Anyway", "Always Play This Game"])
        if answer == 2 {
            known[game.id] = mark.since
            UserDefaults.standard.set(known, forKey: key)
        }
        return answer == 1 || answer == 2
    }
}
