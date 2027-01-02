import AppKit
import Foundation
import SwiftUI

/// Debug-only self test: MGT_AUTORUN=<game id> presses Play, waits for the game window, keeps it
/// up for MGT_AUTORUN_SECONDS (default 20), notes its window id for a shell screenshot, stops the game, writes
/// Logs/autorun.txt and quits. MGT_AUTORUN_DRIVER overrides the driver for that run.
/// MGT_AUTORUN_ALERT picks the button for an alert the run raises ("1", "2", "3").
enum AutoRun {
    #if DEBUG
    static let environment = ProcessInfo.processInfo.environment
    static var isActive: Bool {
        !(environment["MGT_AUTORUN"] ?? "").isEmpty || !(environment["MGT_IMPORT_DRIVER"] ?? "").isEmpty
            || !(environment["MGT_COVER_TEST"] ?? "").isEmpty || !(environment["MGT_HEROIC_TEST"] ?? "").isEmpty
            || !(environment["MGT_PLAN_TEST"] ?? "").isEmpty || !(environment["MGT_WINDOWS_TEST"] ?? "").isEmpty || !(environment["MGT_SWAP_TEST"] ?? "").isEmpty
            || !(environment["MGT_SESSIONS_TEST"] ?? "").isEmpty || !(environment["MGT_DRIVE_PATHS_TEST"] ?? "").isEmpty
            || !(environment["MGT_LAUNCHER_TILES_TEST"] ?? "").isEmpty
            || !(environment["MGT_ANALYZE_TEST"] ?? "").isEmpty || environment["MGT_IMPORT_STATE_TEST"] == "1"
            || environment["MGT_CANCEL_TEST"] == "1" || environment["MGT_PROCESS_TEST"] != nil
            || !(environment["MGT_XBOX_TEST"] ?? "").isEmpty || !(environment["MGT_XBOX_INSTALL_TEST"] ?? "").isEmpty
            || !(environment["MGT_GUIDED_TEST"] ?? "").isEmpty
            || !(environment["MGT_PAUSE_TEST"] ?? "").isEmpty || !(environment["MGT_COVER_PICK_TEST"] ?? "").isEmpty
    }
    #else
    static let isActive = false
    #endif

    /// Set by the app: how to find a game and how to press its Play button.
    @MainActor static var play: ((String, DriverChoice?) -> Bool)?
    /// Set by the app: opens a window scene by id ("log", "add", "drivers", "compat").
    @MainActor static var openWindow: ((String) -> Void)?
    /// Set by the app: opens a window scene that takes a value ("winetricks", "<setup>|<title>").
    @MainActor static var openValueWindow: ((String, String) -> Void)?

    @MainActor private static var started = false
    @MainActor private static var snapshotStarted = false
    @MainActor private static var lines: [String] = []

    @MainActor static func note(_ line: String) {
        #if DEBUG
        guard isActive else { return }
        lines.append(line)
        write()
        #endif
    }

    /// In a self test, alerts are answered from MGT_AUTORUN_ALERT instead of waiting for a click.
    @MainActor static func answer(alertTitle: String, message: String, buttons: [String]) -> Int? {
        #if DEBUG
        guard isActive else { return nil }
        let index = max(1, min(buttons.count, Int(environment["MGT_AUTORUN_ALERT"] ?? "") ?? buttons.count)) - 1
        note("alert: \(alertTitle) | \(message) | buttons: \(buttons.joined(separator: ", ")) | chose: \(buttons[index])")
        return index
        #else
        return nil
        #endif
    }

    @MainActor static func engineLog(_ line: String) {
        Engine.shared.report("log \(line)")
    }

    /// Debug-only: MGT_SNAPSHOT=<folder> draws every open window into <folder>/<title>.png and quits.
    /// MGT_SNAPSHOT_OPEN=<game id|new:x> opens that game window first. No Screen Recording needed.
    @MainActor static func snapshotIfRequested() {
        #if DEBUG
        guard let folder = environment["MGT_SNAPSHOT"], !folder.isEmpty, !snapshotStarted else { return }
        snapshotStarted = true
        // MGT_SNAPSHOT_OPEN: comma list of game ids, "log", "compat", "welcome", "settings", "settings-graphics", "windows-pcs[:<game id>]",
        // "settings-accounts", "settings-general", "settings-storage", "settings-logs" (Wine and Storage at Logs), "add-game[:<.exe>]",
        // "new-wine-setup", "remove-wine-setup" (with "settings"),
        // or a store ("gog", "epic", "xbox": its install window). MGT_SNAPSHOT_APPEARANCE: light / dark / system.
        // Snapshots change the look for this run only: the user's saved appearance and theme are put back.
        let savedLook = UserDefaults.standard.object(forKey: "appearance")
        let savedTheme = UserDefaults.standard.object(forKey: "theme")
        if let look = environment["MGT_SNAPSHOT_APPEARANCE"], let value = AppAppearance(rawValue: look) {
            AppState.shared.appearance = value
        }
        // MGT_SNAPSHOT_THEME=<theme> switches the theme 2 s after start, as a click in Settings would.
        if let name = environment["MGT_SNAPSHOT_THEME"], let theme = AppTheme(rawValue: name) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                AppState.shared.theme = theme
            }
        }
        // MGT_SNAPSHOT_SELECT=<game id> selects that game first (selected tiles show the settings button).
        if let id = environment["MGT_SNAPSHOT_SELECT"], !id.isEmpty { AppState.shared.selectedGameID = id }
        if let open = environment["MGT_SNAPSHOT_OPEN"], !open.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                for item in open.split(separator: ",").map(String.init) {
                    if item.hasSuffix("wine-setup") {
                        // new-wine-setup / remove-wine-setup: opened by Settings > Wine setups itself.
                    } else if item.hasPrefix("import:") || item.hasPrefix("import-run:") {
                        // import:<file.mgtwine> shows the import window; import-run:<file> also presses Import.
                        let run = item.hasPrefix("import-run:")
                        let path = String(item.drop(while: { $0 != ":" }).dropFirst())
                        WineSetupImport.open(URL(fileURLWithPath: path))
                        if run { WineSetupImport.lastModel?.start() }
                    } else if item.hasPrefix("prepare") || item.hasPrefix("graphics") {
                        // graphics:<game id> shows the Graphics preparation window as the files say; graphics-working /
                        // -failed show it in that state without running a build; graphics-start runs a real one.
                        let id = String(item.drop(while: { $0 != ":" }).dropFirst())
                        if let game = GameLibrary.shared.game(id) {
                            OfflineShaderBuild.shared.showForSnapshot(game, state: String(item.prefix(while: { $0 != ":" })))
                        }
                    } else if item.hasPrefix("guided:") {
                        // guided:<profile id>:<screen>: a screen of the guided install window (GuidedInstall), no work done
                        let parts = item.split(separator: ":").map(String.init)
                        guard parts.count == 3, let model = GuidedInstall.model(for: parts[1]) else { continue }
                        openValueWindow?(GameInstaller.windowID, parts[1])
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { model.showForSnapshot(parts[2]) }
                    } else if item.hasPrefix("game-profiles") {
                        // game-profiles shows the window; game-profiles:look looks first, game-profiles:update also takes what is there,
                        // game-profiles:line looks and shows only the line in the library
                        let updates = ProfileUpdates.shared, what = item.split(separator: ":").dropFirst().first
                        if what != "line", what != "ask" { openWindow?(ProfileUpdates.windowID) }
                        if what != nil, what != "ask" { Task { await updates.look(asked: true); if what == "update" { updates.update() } } }
                    } else if item.hasPrefix("installer-download:") {
                        // installer-download:<profile id>: the install window with "Download from <maker>" pressed
                        let id = String(item.dropFirst("installer-download:".count))
                        guard let model = GameInstaller.model(for: id) else { note("installer-download: no profile \(id)"); continue }
                        openValueWindow?(GameInstaller.windowID, id)
                        model.download()
                        note("installer-download: \(id) started")
                    } else if item.hasPrefix("installer:") || item.hasPrefix("installer-run:") || item.hasPrefix("installer-edits:") {
                        // installer:<profile id>[:<installer file>] shows a game's install window, with the file
                        // chosen; installer-run: also presses Install. MGT_SNAPSHOT_KEEP=1 ticks "keep the current version".
                        let parts = item.split(separator: ":", maxSplits: 2).map(String.init)
                        guard parts.count >= 2, let model = GameInstaller.model(for: parts[1]) else {
                            note("installer: no profile with an installer named \(parts.count >= 2 ? parts[1] : "")")
                            continue
                        }
                        if parts.count == 3 { model.use(URL(fileURLWithPath: parts[2])) }
                        if environment["MGT_SNAPSHOT_KEEP"] == "1" { model.keepPrevious = true }
                        openValueWindow?(GameInstaller.windowID, parts[1])
                        note("installer: \(parts[1]) installed \(model.isInstalled) problem \(model.problem ?? "none")")
                        if parts[0] == "installer-run" { model.start() }
                        // installer-edits:<id>: the edits' button (originals back, or the edits made again)
                        if parts[0] == "installer-edits" { model.toggleEdits() }
                    } else if item.hasPrefix("test-run:") {
                        // test-run:<game id>[:<size>]: Test Run's settings as a window; with a size, on a virtual monitor. Nothing is saved.
                        let parts = item.split(separator: ":").map(String.init)
                        guard let game = GameLibrary.shared.game(parts[1]) else { continue }
                        var choice = TestRunChoice()
                        if parts.count == 3 { choice.virtualMonitor = true; choice.monitorSize = parts[2] }
                        let window = NSWindow(contentViewController: NSHostingController(rootView: TestRunSettingsPanel(game: game, choice: .constant(choice)).themed()))
                        window.title = "Test Run settings \(parts.dropFirst().joined(separator: " "))"
                        window.makeKeyAndOrderFront(nil)
                        note("test run \(item): \(choice.options(for: game)) sizes \(VirtualMonitor.fitting(VirtualMonitor.room(for: game)).map(\.id))")
                    } else if item == "check-games" {
                        AppState.shared.checkGamesOpen = true
                    } else if item == "add-game" || item.hasPrefix("add-game:") {
                        // add-game:<path of an .exe>: with that .exe chosen.
                        openValueWindow?(GameWindows.addingID, GameWindows.addingValue(exe: String(item.dropFirst("add-game:".count))))
                    } else if item == "winetricks" {
                        openValueWindow?("winetricks", "\(Paths.prefix.path)|\(PrefixKind.newer.title)")
                    } else if item == "runtimes" || item == "runtimes32" {
                        AppState.shared.debugRuntimesOpen = true
                    } else if item == "start-check" {
                        // The start decision as a normal launch makes it, noted for the test.
                        let welcome = Welcome.shared
                        note("start-check: fresh \(Welcome.freshStart) noSetup \(welcome.noSetup) declined \(welcome.declined) show \(welcome.showAtStart)")
                        if welcome.showAtStart { welcome.show() }
                    } else if item == "welcome" || item == "welcome-start" {
                        // welcome-start also presses Continue (prepares the checked setups in the data folder).
                        Welcome.shared.show()
                        if item == "welcome-start" { Welcome.shared.start() }
                    } else if item.hasPrefix("windows-pcs") {
                        // windows-pcs:<game id>: the Windows PCs window choosing for that game (saved now).
                        if let id = item.split(separator: ":").dropFirst().first, let game = GameLibrary.shared.game(String(id)) {
                            WindowsPCChooser.shared.gameID = game.id
                        }
                        openWindow?(WindowsPCChooser.windowID)
                    } else if item.hasPrefix("run-command-run:") || item.hasPrefix("run-command-add:") {
                        // run-command-run:<file>: runs it in the shared 64-bit setup, as Run does; run-command-add: Add to Library….
                        let model = RunCommandModel.shared
                        model.entry = RunCommandEntry(command: String(item.dropFirst("run-command-run:".count)), arguments: "\"two words\" x",
                                                      variables: ["MGT_TEST_VALUE": "a=b"], setup: Paths.prefix.path)
                        let done = item.hasPrefix("run-command-run:") ? model.run() : model.addToLibrary(open: { openValueWindow?($0, $1) })
                        note("\(item): \(done)")
                    } else if item == "run-command" || item.hasPrefix("run-command:") {
                        // run-command[:<file>]: the window, with that file, arguments and a variable filled in.
                        let file = String(item.dropFirst("run-command:".count))
                        RunCommandModel.shared.entry = RunCommandEntry(command: file, arguments: file.isEmpty ? "" : "/silent /log",
                                                                       variables: file.isEmpty ? [:] : ["WINEDEBUG": "-all"], setup: Paths.prefix.path)
                        openWindow?(RunCommandModel.windowID)
                    } else if item == GroupsWindow.windowID {
                        openWindow?(GroupsWindow.windowID)
                    } else if ["log", "compat", "about"].contains(item) {
                        openWindow?(item)
                    } else if item == "settings" || item == "settings-bottom" || item == "settings-graphics" || item == "settings-accounts"
                                || item == "settings-storage" || item == "settings-general" || item == "settings-logs" {
                        if item == "settings-graphics" { AppState.shared.settingsTab = .graphics }
                        if item == "settings-accounts" { AppState.shared.settingsTab = .accounts }
                        if item == "settings-general" { AppState.shared.settingsTab = .general }
                        if item == "settings-storage" || item == "settings-bottom" { AppState.shared.settingsTab = .storage }
                        if item == "settings-logs" { AppState.shared.settingsScrollTarget = "logs"; AppState.shared.settingsTab = .storage }
                        Launcher.shared.openSettingsWindow?()
                    } else if let store = Store(rawValue: item) {
                        // MGT_SNAPSHOT_SEARCH=<text>: the install window opens with this in its search field.
                        if let text = environment["MGT_SNAPSHOT_SEARCH"], !text.isEmpty { AppState.shared.installSearch[store] = text }
                        Launcher.shared.openInstallWindow?(store)
                    } else {
                        Launcher.shared.openGameWindow?(item)
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (Double(environment["MGT_SNAPSHOT_DELAY"] ?? "") ?? 5)) {
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            // MGT_SNAPSHOT_SIZE=<width>x<height>: the library window's content size, before drawing. The user's saved
            // window size is put back before quitting (macOS saves the resized frame).
            let savedFrame = UserDefaults.standard.object(forKey: "NSWindow Frame library")
            if let size = environment["MGT_SNAPSHOT_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
                for window in NSApp.windows where window.isVisible && window.title == "MGT Launcher" {
                    window.setContentSize(NSSize(width: size[0], height: size[1]))
                }
                RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            }
            if let height = Double(environment["MGT_SNAPSHOT_HEIGHT"] ?? "") {
                // MGT_SNAPSHOT_WIDTH=<points>: the other windows' width too (the game window's layout at that size).
                let width = Double(environment["MGT_SNAPSHOT_WIDTH"] ?? "")
                for window in NSApp.windows where window.isVisible && window.title != "MGT Launcher" {
                    window.setContentSize(NSSize(width: width ?? window.contentLayoutRect.width, height: height))
                }
                RunLoop.main.run(until: Date().addingTimeInterval(1))
            }
            for (index, window) in NSApp.windows.enumerated() where window.isVisible {
                guard let view = window.contentView?.superview ?? window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                let name = window.title.isEmpty ? "window-\(index)" : window.title.replacingOccurrences(of: "/", with: "-")
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
            }
            // Put the user's saved look back only now: the app re-reads it while starting.
            UserDefaults.standard.set(savedLook, forKey: "appearance")
            UserDefaults.standard.set(savedTheme, forKey: "theme")
            if environment["MGT_SNAPSHOT_SIZE"] != nil {
                for window in NSApp.windows where window.title == "MGT Launcher" { window.setFrameAutosaveName("") }
                UserDefaults.standard.set(savedFrame, forKey: "NSWindow Frame library")
            }
            NSApp.terminate(nil)
        }
        #endif
    }

    @MainActor static func startIfRequested() {
        snapshotIfRequested()
        #if DEBUG
        // MGT_REMOVE_TEST=<game id> (scratch data only): opens that game's Remove window 2 s after start, for a test
        // that answers it by hand or with System Events. Not a self test: alerts wait for a click.
        if let id = environment["MGT_REMOVE_TEST"], !id.isEmpty, environment["MGT_SUPPORT_DIR"] != nil, !started {
            started = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Launcher.shared.remove(id) }
            return
        }
        // MGT_DOWNLOADS_TEST=1 (scratch data only): fake downloads for a look at the downloads panel: two
        // running, one paused, one installed and one failed. No tool runs (pid 0: no Pause button on running rows).
        if environment["MGT_DOWNLOADS_TEST"] == "1", environment["MGT_SUPPORT_DIR"] != nil, !started {
            started = true
            let stores = Stores.shared
            let ids = GameLibrary.shared.games.map(\.id)
            guard ids.count >= 5 else { return note("downloads test: needs 5 games in the scratch library") }
            func fake(_ id: String, _ store: Store, _ action: String, _ percent: Double, _ done: Double, _ total: Double,
                      _ speed: Double, _ eta: String, paused: Bool = false, ago: Double) {
                var p = InstallProgress(store: store, title: GameLibrary.shared.game(id)?.name ?? id, action: action)
                p.percent = percent; p.downloadedMiB = done; p.totalMiB = total; p.speedMiB = speed; p.eta = eta
                p.paused = paused; p.started = Date().addingTimeInterval(-ago)
                stores.installs[id] = p
            }
            fake(ids[0], .xbox, "Installing", 62, 39_300, 63_300, 21, "00:19:02", ago: 300)
            fake(ids[1], .epic, "Updating", 18, 1_050, 5_720, 11.4, "00:07:10", ago: 120)
            fake(ids[2], .gog, "Installing", 40, 30_500, 0, 0, "", paused: true, ago: 600)
            stores.finishInstall(gameID: ids[3], title: GameLibrary.shared.game(ids[3])?.name ?? "", store: .xbox, ok: true, cancelled: false)
            stores.finishInstall(gameID: ids[4], title: GameLibrary.shared.game(ids[4])?.name ?? "", store: .epic, ok: false,
                                 cancelled: false, reason: "No write access to the chosen folder.")
            return
        }
        guard isActive, !started else { return }
        started = true
        // MGT_IMPORT_DRIVER=<dylib>[,<json>] runs the custom-driver import without the file panel.
        if let files = environment["MGT_IMPORT_DRIVER"], !files.isEmpty {
            let urls = files.split(separator: ",").map { URL(fileURLWithPath: String($0)) }
            do {
                let name = try DriverStore.shared.importDriver(from: urls) { existing in
                    let answer = Alerts.show("A driver named “\(existing)” already exists", "Replace it, or keep both?",
                                             buttons: ["Replace", "Keep Both", "Cancel"])
                    return [DriverStore.ExistingChoice.replace, .keepBoth, .cancel][answer]
                }
                note("import: \(name ?? "cancelled")")
            } catch {
                note("import failed: \(error.localizedDescription)")
            }
            note("drivers: " + DriverStore.shared.custom.map { "\($0.name) [\($0.summary)]" }.joined(separator: "; "))
            if (environment["MGT_AUTORUN"] ?? "").isEmpty {
                quit()
                return
            }
        }
        // MGT_SWAP_TEST=<game id>: exercises DriverCaches swap + repair on that game's folder (no game is
        // started). Only for scratch libraries (MGT_SUPPORT_DIR) with a fake game folder.
        if let id = environment["MGT_SWAP_TEST"], !id.isEmpty, environment["MGT_SUPPORT_DIR"] != nil,
           let game = GameLibrary.shared.game(id), let active = DriverCaches.activeURL(game) {
            func layout(_ label: String) {
                let parent = active.deletingLastPathComponent()
                let names = ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []).filter { $0.hasPrefix(active.lastPathComponent) }.sorted()
                let described = names.map { name -> String in
                    let marker = DriverCaches.readMarker(parent.appendingPathComponent(name))
                    return "\(name)[\(marker?.driver ?? "-")/\(marker?.state.rawValue ?? "-")]"
                }
                note("\(label): \(described.joined(separator: " "))")
            }
            func session(_ driver: DriverChoice, addFile: Bool) {
                _ = DriverCaches.prepare(game, driver: driver)
                if addFile { try? Data("x".utf8).write(to: active.appendingPathComponent("new-\(UUID().uuidString)")) }
                DriverCaches.finish(game, driver: driver, outcome: LaunchOutcome(gameID: id, title: game.name, exitCode: 0, sawWindow: true,
                    stoppedByUser: false, customDriver: false, driverName: driver.rawValue, runSeconds: 300, errorCount: 0, problemLines: []))
            }
            layout("start")
            session(.kiln, addFile: false); layout("1 kiln (no growth)")
            session(.kosmicKrisp, addFile: true); layout("2 kosmickrisp (new cache, grew)")
            session(.kiln, addFile: false); layout("3 back to kiln")
            // Interrupted swap: active folder moved away, nothing put back.
            try? FileManager.default.moveItem(at: active, to: DriverCaches.parkedURL(active, driverID: "kiln"))
            layout("4a interrupted (no ShaderCache)")
            session(.kosmicKrisp, addFile: false); layout("4b next start with kosmickrisp")
            // Two folders claim one driver.
            try? FileManager.default.createDirectory(at: DriverCaches.parkedURL(active, driverID: "kosmickrisp"), withIntermediateDirectories: true)
            DriverCaches.writeMarker(DriverCaches.Marker(driver: "kosmickrisp", driverName: "KosmicKrisp", driverVersion: "", date: Date(),
                files: 1, bytes: 1, sessionEnd: .normal, state: .possiblyIncomplete), in: DriverCaches.parkedURL(active, driverID: "kosmickrisp"))
            layout("4c duplicate kosmickrisp claim")
            session(.kosmicKrisp, addFile: false); layout("4d after repair")
            for line in Engine.shared.appLines.suffix(14) { note("log: \(line)") }
            quit()
            return
        }
        // MGT_IMPORT_STATE_TEST=1 (scratch data only): a game added by an import whose .exe was once recorded as missing
        // (unplugged drive, an earlier copy) must count as installed at once, so the store window shows "In library".
        if environment["MGT_IMPORT_STATE_TEST"] == "1", environment["MGT_SUPPORT_DIR"] != nil {
            let folder = Paths.support.appendingPathComponent("import-state-test", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let exe = folder.appendingPathComponent("Game.exe")
            try? Data("MZ".utf8).write(to: exe)
            GameFiles.shared.markMissing(exe.path)
            var game = Game()
            game.name = "Import State Test"
            game.source = .epic
            game.setStoreID(.epic, "importstatetest")
            game.exePath = exe.path
            GameLibrary.shared.addCustom(game)
            let added = GameLibrary.shared.game(game.id)
            note("import-state: added=\(added != nil) checked=\(GameLibrary.shared.isChecked(game.id)) installed=\(added?.isInstalled ?? false)")
            GameLibrary.shared.deleteCustom(game.id)
            try? FileManager.default.removeItem(at: folder)
            quit()
            return
        }
        if let id = environment["MGT_GUIDED_TEST"], !id.isEmpty, environment["MGT_SUPPORT_DIR"] != nil {
            guard let model = GuidedInstall.model(for: id) else {
                note("guided: no guided install for \(id)")
                quit()
                return
            }
            model.test({ note($0) }, window: { openValueWindow?(GameInstaller.windowID, id) }, done: { quit() })
            return
        }
        // MGT_CANCEL_TEST=1 (scratch data): a verify's tool process is tracked, and Cancel ends it with a quiet status.
        if environment["MGT_CANCEL_TEST"] == "1", environment["MGT_SUPPORT_DIR"] != nil {
            let stores = Stores.shared
            let id = "cancel-test"
            stores.installs[id] = InstallProgress(store: .epic, title: "Cancel Test", action: "Verifying")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["60"]
            let started = Date()
            let tracked = Engine.shared.run(process, onLine: { _ in }) { _ in
                stores.installs.removeValue(forKey: id)
                stores.installProcesses.removeValue(forKey: id)
                stores.reportCancelled("Verifying", gameID: id, title: "Cancel Test")
                note(String(format: "cancel-test: ended after %.1f s; status: %@", Date().timeIntervalSince(started), Engine.shared.status))
                quit()
            }
            stores.track(tracked, gameID: id)
            let progress = stores.installs[id]
            note("cancel-test: pid=\(progress?.pid ?? 0) verb=\(progress?.verb ?? "-") asks=\(progress?.changesFiles ?? true) canPause=\(progress?.canPause ?? true)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { stores.requestCancel(id) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { note("cancel-test: still running after 15 s"); quit() }
            return
        }
        // MGT_PROCESS_TEST=<seconds> (scratch data): every 3 s what the bottom bar sees (processes, programs, leftovers),
        // then the app log's clean-up lines.
        if let text = environment["MGT_PROCESS_TEST"], let seconds = Int(text), environment["MGT_SUPPORT_DIR"] != nil {
            let start = Date()
            Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { timer in
                Task { @MainActor in
                    let engine = Engine.shared
                    let elapsed = Int(Date().timeIntervalSince(start))
                    note("t=\(elapsed)s processes=\(engine.wineProcessCount) programs=\(engine.wineProgramNames) leftovers=\(engine.wineLeftovers) | \(StopAllGames.help)")
                    if elapsed >= seconds {
                        timer.invalidate()
                        for line in engine.appLines.suffix(30) where line.contains("left over") || line.contains("Clean up") { note("log: \(line)") }
                        quit()
                    }
                }
            }
            return
        }
        // MGT_PAUSE_TEST=<store>:<store id> (scratch data, signed in to that store): a first install into
        // <support>/PauseTest through Launcher.install, Pause after 25 s (tool stopped, files and record kept), Resume
        // after 5 s, then Cancel after 25 s (MGT_AUTORUN_ALERT=1 picks Cancel Download: the folder goes to the Trash).
        if let spec = environment["MGT_PAUSE_TEST"], !spec.isEmpty, environment["MGT_SUPPORT_DIR"] != nil {
            Task { @MainActor in
                let parts = spec.split(separator: ":").map(String.init)
                let stores = Stores.shared
                // MGT_PAUSE_TEST=check: after a restart, the paused downloads that came back; then each is cancelled.
                if spec == "check" {
                    for (id, progress) in stores.installs {
                        note("pause check: \(progress.title) \(progress.text.replacingOccurrences(of: "\n", with: " / ")) paused=\(progress.paused) record=\(stores.downloads[id] != nil)")
                        stores.requestCancel(id)
                    }
                    try? await Task.sleep(for: .seconds(5))
                    note("pause check after cancel: \(stores.installs.count) entries, \(stores.downloads.count) records")
                    quit(); return
                }
                guard parts.count >= 2, let store = Store(rawValue: parts[0]) else { note("pause test: bad spec \(spec)"); quit(); return }
                let folder = Paths.support.appendingPathComponent("PauseTest", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var game = Game()
                game.name = "Pause Test"
                game.source = store.source
                game.setStoreID(store, parts[1])
                GameLibrary.shared.addCustom(game)
                @MainActor func state(_ label: String) {
                    let progress = stores.installs[game.id]
                    let text = progress?.text.replacingOccurrences(of: "\n", with: " / ") ?? "none"
                    let alive = (progress?.pid ?? 0) > 0 && kill(progress!.pid, 0) == 0
                    let size = XboxSupport.folderSize(folder) / 1_048_576
                    note("pause test \(label): \(text) | paused=\(progress?.paused ?? false) pid=\(progress?.pid ?? 0) alive=\(alive) record=\(stores.downloads[game.id] != nil) folder=\(size) MiB")
                }
                Launcher.shared.install(game, from: store, into: folder, includeDLC: false)
                try? await Task.sleep(for: .seconds(25)); state("running")
                stores.pauseInstall(game.id)
                try? await Task.sleep(for: .seconds(5)); state("paused")
                if parts.count == 3 && parts[2] == "quit" { note("pause test: quitting while paused"); quit(); return }
                let saved = UserDefaults.standard.data(forKey: "downloads").map { String(decoding: $0, as: UTF8.self) } ?? "none"
                note("pause test saved record: \(saved.prefix(300))")
                stores.resumeInstall(game.id)
                try? await Task.sleep(for: .seconds(2)); state("resumed 2 s")
                try? await Task.sleep(for: .seconds(23)); state("resumed 25 s")
                stores.requestCancel(game.id)
                for _ in 0..<25 { try? await Task.sleep(for: .seconds(1)); if Engine.shared.status.contains("cancelled") { break } }
                state("cancelled")
                note("pause test status: \(Engine.shared.status)")
                let left = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                note("pause test left in folder: \(left)")
                quit()
            }
            return
        }
        // MGT_XBOX_INSTALL_TEST=<product id> (scratch data): installs it into <support>/XboxInstallTest for 45 s through the
        // install window's path (Stores.install), notes the progress every 15 s, cancels, and notes what is left.
        if let product = environment["MGT_XBOX_INSTALL_TEST"], !product.isEmpty, environment["MGT_SUPPORT_DIR"] != nil {
            Task { @MainActor in
                let stores = Stores.shared
                let folder = Paths.support.appendingPathComponent("XboxInstallTest", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var game = Game()
                game.name = "Xbox install test"
                game.source = .xbox
                game.xboxID = product
                GameLibrary.shared.addCustom(game)
                var result: URL?? = .none
                stores.install(gameID: game.id, title: "Install Test", store: .xbox, storeID: product, into: folder) { result = .some($0) }
                for step in 1...3 {
                    try? await Task.sleep(for: .seconds(15))
                    let progress = stores.installs[game.id]
                    note("xbox install t=\(step * 15)s: \(progress?.text ?? "no progress") pid=\(progress?.pid ?? 0)")
                }
                stores.cancelInstall(game.id)
                for _ in 0..<20 where result == nil { try? await Task.sleep(for: .seconds(1)) }
                note("xbox install cancelled: finished=\(result != nil) exe=\(String(describing: result ?? nil)) status=\(Engine.shared.status)")
                note("xbox install left: \(XboxSupport.folderSize(folder) / 1_048_576) MiB in \(folder.path)")
                quit()
            }
            return
        }
        // MGT_XBOX_TEST=<game folder>|<game folder> (scratch data, Xbox pack in the app): the Xbox account, the library
        // from Xbox and the store catalog, each folder imported as an Xbox game with its plan.
        if let folders = environment["MGT_XBOX_TEST"], !folders.isEmpty, environment["MGT_SUPPORT_DIR"] != nil {
            Task { @MainActor in
                let xbox = XboxSupport.shared
                note("xbox: available=\(XboxSupport.available) signedIn=\(xbox.signedIn)")
                xbox.refreshAccount()
                try? await Task.sleep(for: .seconds(8))
                note("xbox: gamertag=\(xbox.gamertag ?? "none")")
                let library: [StoreGame]? = await withCheckedContinuation { done in
                    xbox.loadLibrary { result in done.resume(returning: try? result.get()) }
                }
                if let library {
                    let own = library.filter { $0.subscription == nil }
                    note("xbox library: \(own.count) games, installable: \(own.filter(\.windows).map(\.title).joined(separator: ", "))")
                    let included = library.filter { $0.subscription != nil }
                    note("xbox plan games: \(included.count), installable \(included.filter(\.windows).count), plans \(Set(included.compactMap(\.subscription)).sorted()), first: \(included.prefix(5).map(\.title).joined(separator: ", "))")
                } else { note("xbox library: failed") }
                for path in folders.split(separator: "|").map(String.init) {
                    let folder = URL(fileURLWithPath: path)
                    guard let config = XboxSupport.config(folder),
                          let exe = XboxSupport.program(config, names: XboxSupport.programNames(gameID: nil, storeID: config.storeID)) else { note("xbox import \(path): not an Xbox install"); continue }
                    var game = Game()
                    game.name = config.name ?? folder.lastPathComponent
                    game.exePath = exe.path
                    game.source = .xbox
                    game.xboxID = config.storeID
                    game.installFolder = folder.path
                    game.driver = NewGameGraphics.choice
                    // As Import from Folder does: Xbox games get the Xbox games setup, never a shared one.
                    if let setup = XboxSupport.wineSetup(for: game) { game.prefixChoice = .custom; game.wineSetupID = setup.id }
                    var shared = game
                    shared.prefixChoice = .newer
                    shared.wineSetupID = nil
                    let moves = XboxSupport.wineSetup(for: shared) != nil
                    let others = game.wineSetup.map { XboxSupport.setupAllowed($0, xbox: false, except: "-") } ?? true
                    note("xbox setup: \(game.wineSetup?.displayName ?? "none") at \(game.prefixURL.path); from a shared setup it moves: \(moves); other games may use it: \(others)")
                    GameLibrary.shared.addCustom(game)
                    GameLibrary.shared.setChecked(game.id, true)
                    note("xbox import: \(game.name) id=\(game.id) store=\(config.storeID ?? "-") title=\(config.titleID ?? "-") msa=\(config.msaAppID ?? "none") exe=\(exe.lastPathComponent) folder=\(XboxSupport.gameFolder(for: exe)?.path ?? "none")")
                    if case .ready(let request) = LaunchPlanner.plan(game, driverLog: false) {
                        note("  plan: " + request.arguments.joined(separator: " "))
                    }
                }
                quit()
            }
            return
        }
        // MGT_SESSIONS_TEST=<launcher id>: a store launcher's session and one of its games, live, on scratch data with
        // stand-in programs: Start, Play with the launcher open, Stop on the game,
        // Stop on the launcher, Play with the launcher closed. Each step's result goes to Logs/autorun.txt.
        if let id = environment["MGT_SESSIONS_TEST"], !id.isEmpty {
            Task { @MainActor in
                await sessionsTest(launcherID: id)
                quit()
            }
            return
        }
        // MGT_DRIVE_PATHS_TEST=<launcher id> (scratch data, no Wine is started): a store launcher's game saved through its
        // games drive: the saved form, Change… to another folder
        // (MGT_DRIVE_PATHS_B), the drive moved behind the app's back (MGT_DRIVE_PATHS_C, as on another Mac), and another
        // letter. Each step's result goes to Logs/autorun.txt.
        if let id = environment["MGT_DRIVE_PATHS_TEST"], !id.isEmpty, environment["MGT_SUPPORT_DIR"] != nil {
            Task { @MainActor in
                await drivePathsTest(launcherID: id)
                quit()
            }
            return
        }
        // MGT_LAUNCHER_TILES_TEST=<launcher id> (scratch data, no Wine is started): reads the launcher's games, waits until
        // their files were looked at, and writes what each tile starts with to Logs/autorun.txt (one JSON line each).
        if let id = environment["MGT_LAUNCHER_TILES_TEST"], !id.isEmpty, environment["MGT_SUPPORT_DIR"] != nil {
            Task { @MainActor in
                await launcherTilesTest(launcherID: id)
                quit()
            }
            return
        }
        // MGT_WINDOWS_TEST=<game id> (scratch data only): every window with the launcher on each display (WindowPlaces).
        if let id = environment["MGT_WINDOWS_TEST"], !id.isEmpty, environment["MGT_SUPPORT_DIR"] != nil {
            Task { @MainActor in
                await windowsTest(gameID: id)
                quit()
            }
            return
        }
        // MGT_PLAN_TEST=<id,id> writes each game's launch plan (engine arguments) without starting it.
        if let ids = environment["MGT_PLAN_TEST"], !ids.isEmpty {
            for id in ids.split(separator: ",").map(String.init) {
                guard var game = GameLibrary.shared.game(id) else { note("plan \(id): no such game"); continue }
                // MGT_PLAN_EXE=<path>: plan with this exe (a bundled game not set up in scratch data).
                if let exe = environment["MGT_PLAN_EXE"], !exe.isEmpty { game.exePath = exe }
                note("plan \(id): driver=\(game.driver.rawValue)")
                // MGT_PLAN_DRIVERS=<choice,choice>: one Play plan per graphics choice (driverOverride).
                if let list = environment["MGT_PLAN_DRIVERS"], !list.isEmpty {
                    for raw in list.split(separator: ",").map(String.init) {
                        switch LaunchPlanner.plan(game, driverOverride: DriverChoice(rawValue: raw), driverLog: false) {
                        case .ready(let request): note("  \(raw) args: " + request.arguments.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " "))
                        case .problem(let message): note("  \(raw) problem: \(message)")
                        }
                    }
                    continue
                }
                let testOptions = LaunchPlanner.RunOptions(display: .borderless, metalHUD: true, detailedLog: true)
                // As the panel makes it with the virtual monitor on.
                let monitorOptions = TestRunChoice(virtualMonitor: true, monitorSize: "1600x900").options(for: game)
                for (label, driverLog, options) in [("play", false, nil), ("test run", true, testOptions), ("virtual monitor", true, monitorOptions)] {
                    switch LaunchPlanner.plan(game, driverLog: driverLog, run: options) {
                    case .ready(let request): note("  \(label) args: " + request.arguments.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " "))
                    case .problem(let message): note("  problem: \(message)")
                    }
                }
                // A store launcher or one of its games (StoreLaunchers): what Play sends for the session, with the
                // plan file launch.py writes the setup's per-program settings from.
                if StoreLaunchers.inLauncherTab(game),
                   case .ready(var request) = LaunchPlanner.plan(StoreLaunchers.sessionGame(for: game) ?? game, driverLog: false) {
                    StoreLaunchers.adjust(&request, for: game)
                    note("  launcher session (\(request.gameID), \(request.title)) args: "
                         + request.arguments.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " "))
                }
            }
            quit()
            return
        }
        // MGT_ANALYZE_TEST=<exe>|<exe>… runs Analyze on each (reads only) and notes findings and suggestions;
        // MGT_ANALYZE_ONLINE=1 adds the PCGamingWiki lookup. Games in the library are matched by exe path for their ids.
        if let paths = environment["MGT_ANALYZE_TEST"], !paths.isEmpty {
            Task { @MainActor in
                for path in paths.split(separator: "|").map(String.init) {
                    var game = GameLibrary.shared.profiles.first { $0.exePath == path } ?? Game()
                    game.exePath = path
                    let analysis = GameAnalysis()
                    analysis.lookOnline = environment["MGT_ANALYZE_ONLINE"] == "1"
                    analysis.start(game)
                    while analysis.phase == .running { try? await Task.sleep(for: .milliseconds(100)) }
                    note("analyze \(path)")
                    for answer in analysis.answers { note("  \(answer.known ? "=" : "?") \(answer.question): \(answer.text) [\(answer.source)]") }
                    for finding in analysis.findings { note("  \(finding.warning ? "!" : "-") \(finding.text)") }
                    for suggestion in analysis.suggestions { note("  [\(suggestion.checked ? "x" : " ")] \(suggestion.title) (\(suggestion.reason))") }
                    for option in analysis.graphicsOptions {
                        note("  (\(analysis.graphicsChoice == option.choice ? "o" : " ")) graphics \(DriverStore.shared.title(for: option.choice)) (\(option.reason))")
                    }
                    if !analysis.graphicsOptions.isEmpty { note("  (\(analysis.graphicsChoice == nil ? "o" : " ")) keep current graphics") }
                    if !analysis.hasSuggestions { note("  none: \(analysis.exeRead ? "settings fit" : "not enough found") -> Close") }
                    if let source = analysis.source { note("  source: \(source.url.absoluteString)") }
                    // MGT_ANALYZE_PICTURES=<folder>: the window with these results, one picture for each program.
                    if let folder = environment["MGT_ANALYZE_PICTURES"], !folder.isEmpty {
                        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
                        window.isReleasedWhenClosed = false
                        let view = NSHostingView(rootView: AnalyzeSheet(game: .constant(game), analysis: analysis).themed())
                        window.contentView = view
                        window.layoutIfNeeded()
                        try? await Task.sleep(for: .milliseconds(500))
                        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: rep)
                            let parts = URL(fileURLWithPath: path).pathComponents.suffix(2).joined(separator: "-")
                            try? rep.representation(using: .png, properties: [:])?
                                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(parts).png"))
                        }
                        window.close()
                    }
                }
                quit()
            }
            return
        }
        // MGT_HEROIC_TEST=1 lists Heroic's installs and imports them (use with MGT_SUPPORT_DIR).
        if environment["MGT_HEROIC_TEST"] == "1" {
            let candidates = HeroicImport.candidates()
            for candidate in candidates {
                note("heroic: \(candidate.store.rawValue) \(candidate.storeID) \(candidate.title) exe=\(candidate.exe.lastPathComponent) exists=\(FileManager.default.fileExists(atPath: candidate.exe.path))")
            }
            note("imported \(HeroicImport.importGames(candidates))")
            note("second import (should be 0): \(HeroicImport.importGames(candidates))")
            let library = GameLibrary.shared
            for game in library.games {
                note("library: \(game.name) bundled=\(library.isBundled(game.id)) source=\(game.source.rawValue) epic=\(game.epicAppName ?? "-") exe=\(game.exePath.isEmpty ? "-" : (game.exePath as NSString).lastPathComponent)")
            }
            quit()
            return
        }
        // MGT_COVER_PICK_TEST=<title>: the covers the picker would offer for a game of that name (nothing is saved).
        if let title = environment["MGT_COVER_PICK_TEST"], !title.isEmpty {
            Task {
                var game = Game()
                game.name = title
                let found = await Covers.shared.candidates(for: game)
                note("cover picker: \(title) -> \(found.count) found, SteamGridDB key \(SteamGridDB.hasKey ? "yes" : "no")")
                for match in found { note("  \(match.source): \(match.title) \(match.coverURL.host ?? "")") }
                quit()
            }
            return
        }
        // MGT_COVER_TEST=<title>|<image path>: GOG title search for a new game, then a manual image.
        if let spec = environment["MGT_COVER_TEST"], !spec.isEmpty {
            let parts = spec.split(separator: "|").map(String.init)
            Task {
                let library = GameLibrary.shared
                var game = Game()
                game.name = parts[0]
                library.save(game)
                do {
                    let match = try await Covers.shared.fetchAndStore(for: game, library: library)
                    note("cover search: \(parts[0]) -> \(match.title) (\(match.gogID)) file=\(library.game(game.id)?.coverFile ?? "none") gogId=\(library.game(game.id)?.gogID ?? "none")")
                } catch {
                    note("cover search failed: \(error.localizedDescription)")
                }
                if parts.count > 1, let data = try? Data(contentsOf: URL(fileURLWithPath: parts[1])) {
                    let name = "\(game.id).\(URL(fileURLWithPath: parts[1]).pathExtension.lowercased())"
                    try? Covers.shared.store(data, as: name, for: game, library: library)
                    let files = (try? FileManager.default.contentsOfDirectory(atPath: Paths.covers.path)) ?? []
                    note("manual cover: file=\(library.game(game.id)?.coverFile ?? "none") loads=\(Covers.shared.image(for: library.game(game.id)!) != nil) covers=\(files.filter { $0.hasPrefix(game.id) })")
                }
                do {
                    let none = try await Covers.search(title: "zzqx no such game 12345", gogID: nil)
                    note("unknown title: \(none == nil ? "no match (as expected)" : "matched \(none!.title)")")
                } catch { note("unknown title error: \(error.localizedDescription)") }
                quit()
            }
            return
        }
        let id = environment["MGT_AUTORUN"] ?? ""
        let driver = environment["MGT_AUTORUN_DRIVER"].map(DriverChoice.init(rawValue:))
        note("autorun \(id) driver=\(driver?.rawValue ?? "game setting")")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard let play, play(id, driver) else {
                note("result: not started")
                quit()
                return
            }
            watch(since: Date())
        }
        #endif
    }

    #if DEBUG
    @MainActor private static func watch(since start: Date) {
        let seconds = Double(environment["MGT_AUTORUN_SECONDS"] ?? "") ?? 20
        let engine = Engine.shared
        var windowAt: Date?
        var shot = false
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
            Task { @MainActor in
                if engine.runningGameID == nil, engine.taskTitle == nil, Launcher.shared.startingGameID == nil {
                    // Finished (or never got past setup); the outcome note is written by the library.
                    if Date().timeIntervalSince(start) > 3 {
                        timer.invalidate()
                        note("status: \(engine.status)")
                        quit()
                    }
                    return
                }
                if engine.gameWindowShown, windowAt == nil {
                    windowAt = Date()
                    note("window after \(Int(Date().timeIntervalSince(start)))s")
                }
                if let windowAt, !shot, Date().timeIntervalSince(windowAt) > 2 {
                    // No screen capture inside MGT Launcher: publish the window id so a shell can run
                    // `screencapture -l <id>` while the window is up.
                    shot = true
                    if let window = engine.gameWindowID() {
                        note("window-id \(window)")
                    }
                }
                if let windowAt, Date().timeIntervalSince(windowAt) > seconds {
                    note("stopping after \(Int(seconds))s with the window up")
                    engine.stop()
                }
                // Give up after 10 minutes (first run downloads Wine).
                if Date().timeIntervalSince(start) > 600 {
                    note("timeout")
                    engine.stop()
                }
            }
        }
    }

    @MainActor private static func windowsTest(gameID: String) async {
        func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
        func display(_ frame: NSRect) -> String {
            NSScreen.screens.first { $0.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) }?.localizedName ?? "none"
        }
        /// The window that opens: its place at first sight and after a second.
        func opening(_ open: () -> Void) async -> (window: NSWindow, first: NSRect)? {
            let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
            open()
            var found: (NSWindow, NSRect)?
            for _ in 0..<120 {
                await pause(10)
                if found == nil, let new = NSApp.windows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) && !before.contains(ObjectIdentifier($0)) }) { found = (new, new.frame) }
            }
            return found
        }
        await pause(1500)
        guard let library = NSApp.windows.first(where: { $0.title == "MGT Launcher" }) else { return note("FAIL  no main window") }
        note("displays: " + NSScreen.screens.map { "\($0.localizedName) \($0.frame) usable \($0.visibleFrame)" }.joined(separator: "; "))
        note("main window \(library.identifier?.rawValue ?? "-") at start \(library.frame) on \(display(library.frame))")
        let scenes: [(String, () -> Void)] = [
            ("game", { Launcher.shared.openGameWindow?(gameID) }), ("add-game", { openValueWindow?(GameWindows.addingID, GameWindows.addingValue()) }),
            ("settings", { Launcher.shared.openSettingsWindow?() }),
        ] + ["log", "about", "install-gog", "install-xbox", "heroic", WindowsPCChooser.windowID, GroupsWindow.windowID, ShaderCacheWindow.windowID, "compat"].map { id in (id, { openWindow?(id) }) }
        for screen in NSScreen.screens + [NSScreen.screens[0]] {
            let name = screen.localizedName
            library.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX + 60, y: screen.visibleFrame.maxY - library.frame.height - 60))
            await pause(200)
            for (scene, open) in scenes {
                guard let (window, first) = await opening(open) else { note("FAIL  \(name): \(scene) did not open"); continue }
                let whole = screen.visibleFrame.contains(window.frame), jumped = first != window.frame
                note("\(display(window.frame) == name && display(first) == name && whole && !jumped ? "ok  " : "FAIL")  launcher on \(name): \(scene) (\(window.identifier?.rawValue ?? "-")) on \(display(window.frame)) \(window.frame)\(jumped ? " first \(first)" : "")\(whole ? "" : " not whole")")
                window.close()
                await pause(120)
            }
        }
        // A window the user moved opens there again, as long as the launcher is on that display.
        let home = display(library.frame)
        if let (window, _) = await opening({ openWindow?("log") }) {
            let moved = window.frame.offsetBy(dx: 37, dy: 21)
            window.setFrameOrigin(moved.origin); await pause(150); window.close(); await pause(150)
            if let (again, _) = await opening({ openWindow?("log") }) {
                note("\(again.frame.origin == moved.origin ? "ok  " : "FAIL")  moved on \(home) to \(moved.origin), opens at \(again.frame.origin)")
                again.close()
            }
        }
        // A question of its own (NSAlert.runModal), with the launcher on each display.
        for screen in NSScreen.screens {
            library.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX + 60, y: screen.visibleFrame.maxY - library.frame.height - 60))
            await pause(200)
            let alert = NSAlert(); alert.messageText = "Windows test"
            let look = Timer(timeInterval: 0.7, repeats: false) { _ in
                MainActor.assumeIsolated {
                    note("\(display(alert.window.frame) == screen.localizedName ? "ok  " : "FAIL")  launcher on \(screen.localizedName): a question on \(display(alert.window.frame)) \(alert.window.frame)")
                    NSApp.abortModal()
                }
            }
            RunLoop.main.add(look, forMode: .common)
            _ = alert.runModal()
            await pause(200)
        }
        // Open on: what a game gets on each display, on one that is not connected, and without a choice.
        for display in [nil] + GameDisplay.connected.map(Optional.some) + [GameDisplay(id: "gone", name: "Old display")] {
            var game = GameLibrary.shared.game(gameID) ?? Game(id: "none", name: "None")
            game.openOn = display
            let screen = GameDisplay.screen(for: game), arguments: [String]
            if case .ready(let request) = LaunchPlanner.plan(game, driverLog: false) { arguments = request.arguments } else { arguments = ["no plan"] }
            note("open on \(display?.name ?? "main screen"): \(arguments.first { $0.hasPrefix(GameDisplay.variable) || $0 == "no plan" } ?? "nothing sent"), \(screen?.localizedName ?? "-") \(screen?.displayNumber ?? 0), first-start size \(GameSettingsWriter.firstStartSize(mode: .fullscreen, hiRes: false, on: screen)), Hi Res \(GameSettingsWriter.firstStartSize(mode: .fullscreen, hiRes: true, on: screen)), frame limits \(FrameLimit(on: screen).presets), virtual monitor \(VirtualMonitor.fitting(VirtualMonitor.room(for: game)).map(\.id).joined(separator: " "))")
        }
        if let last = environment["MGT_WINDOWS_TEST_END"], let screen = NSScreen.screens.first(where: { $0.localizedName.contains(last) }) {
            library.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX + 90, y: screen.visibleFrame.minY + 90)); await pause(200)
            note("main window left at \(library.frame) on \(display(library.frame))")
        }
    }

    @MainActor private static func write() {
        let url = Paths.logs.appendingPathComponent("autorun.txt")
        LogFolder.make()
        try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    @MainActor private static func launcherTilesTest(launcherID: String) async {
        let library = GameLibrary.shared, launchers = StoreLaunchers.shared
        guard let launcher = library.game(launcherID) else { return note("FAIL  no launcher \(launcherID)") }
        launchers.refresh(launcher, asked: true)
        func tiles() -> [Game] { library.customProfiles.filter { $0.startsThrough == launcherID } }
        // The look at their files comes after the tiles, one game after the other, and can ask PCGamingWiki.
        let end = Date().addingTimeInterval(40)
        var last = "", still = 0
        while Date() < end, still < 8 {
            try? await Task.sleep(for: .milliseconds(500))
            let now = tiles().map { "\($0)" + (GameNotes.shared.summary(for: $0) ?? "") }.joined()
            still = !now.isEmpty && now == last && !launchers.reading.contains(launcherID) && !tiles().contains(where: \.dlssDefaultOpen) ? still + 1 : 0
            last = now
        }
        for game in tiles().sorted(by: { $0.name < $1.name }) {
            let values: [String: Any] = [
                "id": game.launcherGameID ?? "", "name": game.name, "profile": library.profile(for: game)?.id ?? "", "driver": game.resolvedDriver.rawValue,
                "crossArchitecture": Translator.isCrossArchitecture(game), "pc": WindowsPCStore.shared.preset(for: game).id, "dlss": game.nvidiaDLSS,
                "fourGB": game.largeAddressAware, "open": game.dlssDefaultOpen, "found": GameNotes.shared.summary(for: game) ?? ""]
            if let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys, .withoutEscapingSlashes]) { note(String(decoding: data, as: UTF8.self)) }
        }
        note("end")
    }

    @MainActor private static func drivePathsTest(launcherID: String) async {
        let library = GameLibrary.shared, launchers = StoreLaunchers.shared
        func check(_ what: String, _ ok: Bool) { note((ok ? "ok    " : "FAIL  ") + what) }
        func wait(_ what: String, upTo seconds: Double, until done: @MainActor () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if done() { note("ok    \(what)"); return true }
                try? await Task.sleep(for: .milliseconds(300))
            }
            note("FAIL  \(what) (not within \(Int(seconds)) s)")
            return false
        }
        guard let launcher = library.game(launcherID), let setup = launcher.wineSetup,
              let letter = StoreLaunchers.gamesDrive(of: launcher), let first = StoreLaunchers.gamesFolder(of: launcher) else {
            return note("FAIL  no launcher \(launcherID) with a games drive in the scratch data")
        }
        func tile() -> Game? { library.games.first { $0.startsThrough == launcherID } }
        func saved() -> [String: Any] {
            guard let game = tile(), let data = try? Data(contentsOf: Paths.customProfiles.appendingPathComponent("\(game.id).json")),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
            return object
        }
        // A launcher started by a link per game (Ubisoft Connect): the tile's program is the launcher's own, and only
        // its game folder is on the games drive.
        let byLink = StoreLaunchers.spec(for: launcher)?.startArguments != nil
        let driveKeys = byLink ? ["launcherGameFolder"] : ["exePath", "launcherProgram", "launcherInstallFolder"]
        func onDrive(_ game: Game) -> [String] {
            byLink ? [game.launcherGameFolder ?? ""] : [game.exePath, game.launcherProgram ?? "", game.launcherInstallFolder ?? ""]
        }
        /// The tile's file on the games drive: its program, or (by link) its game folder.
        func gameFile(_ game: Game) -> String { byLink ? game.launcherGameFolder ?? "" : game.exePath }
        func savedPaths() -> String {
            let object = saved()
            return driveKeys.map { "\($0)=\(object[$0] as? String ?? "-")" }.joined(separator: " ")
        }
        func inWindowsForm() -> Bool {
            let object = saved()
            return driveKeys.allSatisfy { (object[$0] as? String).map(LauncherDrivePath.isWindowsForm) == true }
        }
        func lives(under folder: String) -> Bool {
            guard let game = tile() else { return false }
            let base = (folder as NSString).resolvingSymlinksInPath.lowercased()
            return onDrive(game).allSatisfy {
                ($0 as NSString).resolvingSymlinksInPath.lowercased().hasPrefix(base + "/")
            }
        }
        note("launcher: \(launcher.name); drive \(letter): is \(first.path)")
        // 1. A tile saved before (full Mac paths) is saved once in the launcher's Windows form; a new read keeps it.
        launchers.refresh(launcher, asked: true)
        _ = await wait("the launcher's game has its tile", upTo: 20) { tile() != nil }
        check("its paths are saved in Windows form: \(savedPaths())", inWindowsForm())
        check("in memory they are Mac paths on the games drive", lives(under: first.path))
        check(byLink ? "its game folder is there" : "its program is there", tile().map { FileManager.default.fileExists(atPath: gameFile($0)) } == true)
        check("Play's folder check finds nothing missing", tile().map { StoreLaunchers.missingFolders(for: $0).isEmpty } == true)
        let programLine = tile().flatMap(GameProgramText.text(for:))
        check("the game window's program line: \(programLine ?? "none")",
              programLine != nil && (byLink || programLine?.hasPrefix("StandInGame.exe") == true))
        let place = tile().flatMap {
            library.driveForm(byLink ? gameFile($0) : URL(fileURLWithPath: $0.exePath).deletingLastPathComponent().path, for: $0)
        }.map { $0.hasSuffix("\\") ? String($0.dropLast()) : $0 }
        check("the game window's place line in the launcher's form: \(place ?? "none")", place == "\(letter):\\Stand-in Game")
        // 2. Change…: the drive gets another folder (a copy on another disk); the tile follows at once.
        if let next = environment["MGT_DRIVE_PATHS_B"], !next.isEmpty {
            launchers.setGamesFolder(URL(fileURLWithPath: next, isDirectory: true), letter: letter, setup: setup, name: launcher.name)
            _ = await wait("Change…: the tile follows the new folder by itself", upTo: 30) { lives(under: next) }
            check("…its program is there", tile().map { FileManager.default.fileExists(atPath: gameFile($0)) } == true)
            check("…Play's folder check finds nothing missing", tile().map { StoreLaunchers.missingFolders(for: $0).isEmpty } == true)
            check("…the saved form is still Windows form: \(savedPaths())", inWindowsForm())
        }
        // 3. The drive points elsewhere without the app (another Mac, a copy of the data): the tile follows when the
        // library is read, before any read of the launcher's records.
        if let other = environment["MGT_DRIVE_PATHS_C"], !other.isEmpty {
            let link = setup.url.appendingPathComponent("dosdevices/\(letter.lowercased()):")
            try? FileManager.default.removeItem(at: link)
            try? FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: other)
            library.reload()
            check("another place behind the app's back: the tile follows when the library is read", lives(under: other))
            check("…Play's folder check finds nothing missing", tile().map { StoreLaunchers.missingFolders(for: $0).isEmpty } == true)
        }
        // 3b. Uninstalled in the launcher (its records gone, profile `removeUninstalled`): the tile leaves the tab with
        // its settings kept; the same game installed again brings it back with them.
        let registry = setup.url.appendingPathComponent("system.reg")
        if let before = try? String(contentsOf: registry, encoding: .utf8), var game = tile() {
            let id = game.id
            game.launchArguments = "-kept"
            library.save(game)
            // The launcher's uninstall: its key for the game and the game's entry in Windows' list go.
            let without = before.components(separatedBy: "\n\n").filter { !$0.contains("Stand-in Game") }.joined(separator: "\n\n")
            try? without.write(to: registry, atomically: true, encoding: .utf8)
            launchers.refresh(launcher, asked: true)
            _ = await wait("uninstalled in the launcher: the tile leaves the tab", upTo: 20) { tile() == nil && !launchers.reading.contains(launcherID) }
            let hidden = library.customProfiles.first { $0.id == id }
            check("…its settings are kept: \(hidden?.launchArguments ?? "none")", hidden?.launcherRemoved != nil && hidden?.launchArguments == "-kept")
            try? before.write(to: registry, atomically: true, encoding: .utf8)
            launchers.refresh(launcher, asked: true)
            _ = await wait("installed again: the tile is back", upTo: 20) { tile()?.id == id }
            check("…with its settings: \(tile()?.launchArguments ?? "none")", tile()?.launchArguments == "-kept" && tile()?.launcherRemoved == nil)
        } else {
            check("the scratch registry and the tile for the removal step", false)
        }
        // 4. Another letter: asked first (the launcher keeps the old letter in its records), then the tile shows what
        // the launcher sees: not found, saved as before.
        let new = GamesDrive.choices(standard: nil, current: letter, in: setup.url).first { $0 != letter } ?? "H"
        launchers.changeGamesDrive(of: launcher, to: new)
        _ = await wait("another letter (\(new):) is in use", upTo: 30) { StoreLaunchers.gamesDrive(of: launcher) == new && !launchers.changingDrive }
        _ = await wait("…the read after it is done", upTo: 30) { !launchers.reading.contains(launcherID) }
        check("…the tile is not found under the old letter", tile().map { !FileManager.default.fileExists(atPath: gameFile($0)) } == true)
        check("…and it stays in the tab (the launcher's records still have it)", tile() != nil)
        check("…its saved form keeps the launcher's letter: \(savedPaths())", (saved()[driveKeys[0]] as? String)?.hasPrefix("\(letter):\\") == true)
    }

    @MainActor private static func sessionsTest(launcherID: String) async {
        let library = GameLibrary.shared, sessions = LauncherSessions.shared, app = Launcher.shared
        func wait(_ what: String, upTo seconds: Double, until done: @MainActor () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if done() { note("ok    \(what)"); return true }
                try? await Task.sleep(for: .milliseconds(500))
            }
            note("FAIL  \(what) (not within \(Int(seconds)) s)")
            return false
        }
        func check(_ what: String, _ ok: Bool) { note((ok ? "ok    " : "FAIL  ") + what) }
        func running() -> String { (sessions.programs[launcherID] ?? []).sorted().joined(separator: ", ") }
        guard let launcher = library.game(launcherID) else { note("FAIL  no launcher \(launcherID) in the library"); return }
        StoreLaunchers.shared.refresh(launcher)
        _ = await wait("the launcher's game got an entry by itself", upTo: 20) { library.games.contains { $0.startsThrough == launcherID } }
        guard let game = library.games.first(where: { $0.startsThrough == launcherID }) else { return }
        note("launcher: \(launcher.name); game: \(game.name)")
        _ = app.play(launcher, saved: true)
        guard await wait("Start: the launcher's session is open and its program runs", upTo: 120, until: {
            sessions.isRunning(launcher) && !(sessions.programs[launcherID] ?? []).isEmpty
        }) else { sessions.stop(launcher); return }
        note("      programs: \(running())")
        if environment["MGT_SESSIONS_TEST_OWN"] == "1" {
            await ownStartTest(launcher, game: game, wait: { await wait($0, upTo: $1, until: $2) }, check: check)
            sessions.stop(launcher)
            _ = await wait("Stop on the launcher: its session has ended", upTo: 40) { !sessions.isOpen(launcherID) }
            return
        }
        check("the game slot is free while the launcher is open", Engine.shared.runningGameID == nil && !Engine.shared.isBusy)
        check("Play on the launcher's game is not blocked", !app.playBlocked(game))
        check("the game is not shown as running before it is started", !sessions.isRunning(game))
        _ = app.play(game, saved: true)
        // The game's starter (Play*.exe) ends before the game's own program shows; the tile must not show Play then.
        var shownAsStopped = 0
        let ownProgram = await wait("Play with the launcher open: the game's own program (not its starter) runs", upTo: 60) {
            if !sessions.isRunning(game) && !sessions.isStarting(game) { shownAsStopped += 1 }
            return sessions.runsBeyondStarter(game)
        }
        check("…and the tile never showed Play while the starter handed over (\(shownAsStopped) looks)", ownProgram && shownAsStopped == 0)
        let ran = await wait("Play with the launcher open: the game's program runs in the open session", upTo: 60) { sessions.isRunning(game) }
        note("      programs: \(running())")
        if ran {
            app.stop(game)
            _ = await wait("Stop on the game: its program is gone", upTo: 30) { !sessions.isRunning(game) }
            check("the launcher is still open after the game was stopped", sessions.isOpen(launcherID) && !(sessions.programs[launcherID] ?? []).isEmpty)
            note("      programs: \(running())")
        }
        app.stop(launcher)
        _ = await wait("Stop on the launcher: its session has ended", upTo: 40) { !sessions.isOpen(launcherID) }
        // The launcher closed: Play on the game starts the launcher by itself first; the game follows when it is up.
        _ = app.play(game, saved: true)
        // The launcher's own Wine is checked first (WineRuntimes.prepareOwnWine), and the tile shows nothing meanwhile.
        let asked = Date()
        _ = await wait("Play with the launcher closed: the game shows as starting while it waits", upTo: 10) { app.isStarting(game) }
        note("      shown as starting \(String(format: "%.1f", Date().timeIntervalSince(asked))) s after Play (looked at every 0.5 s)")
        _ = await wait("…the launcher's session opens with the launcher's own program", upTo: 120) {
            sessions.isOpen(launcherID) && (sessions.programs[launcherID] ?? []).contains { $0.hasSuffix("\\launcher.exe") }
        }
        check("…and the game is not running yet (it waits for the launcher)", !sessions.isRunning(game))
        _ = await wait("…then the game's program runs in that session", upTo: 60) { sessions.isRunning(game) }
        note("      programs: \(running())")
        app.stop(game)
        _ = await wait("Stop on the game: its program is gone", upTo: 30) { !sessions.isRunning(game) }
        try? await Task.sleep(for: .seconds(12))
        check("12 s later the launcher is still open (it was not started for the game)",
              sessions.isOpen(launcherID) && (sessions.programs[launcherID] ?? []).contains { $0.hasSuffix("\\launcher.exe") })
        app.stop(launcher)
        _ = await wait("Stop on the launcher: the session has ended again", upTo: 40) { !sessions.isOpen(launcherID) }
        // Cancel while the game waits for its launcher: the launcher opens all the same, the game is never handed over.
        _ = app.play(game, saved: true)
        _ = await wait("Play once more with the launcher closed: starting", upTo: 10) { app.isStarting(game) }
        app.cancelStart(game)
        check("Cancel: no longer starting, nothing waits, the launcher stays", !app.isStarting(game)
              && (sessions.waiting[launcherID] ?? []).isEmpty && sessions.handed[game.id] == nil && sessions.isOpen(launcherID))
        _ = await wait("…the launcher opens", upTo: 60) { (sessions.programs[launcherID] ?? []).contains { $0.hasSuffix("\\launcher.exe") } }
        try? await Task.sleep(for: .seconds(20))
        check("…and 20 s later the game was not started", !sessions.isRunning(game) && sessions.isOpen(launcherID))
        app.cancelStart(game)
        check("Cancel with nothing starting does nothing", sessions.isOpen(launcherID))
        app.stop(launcher)
        _ = await wait("Stop on the launcher after the Cancel", upTo: 40) { !sessions.isOpen(launcherID) }
        await launcherBarTest(launcher, game: game, wait: { await wait($0, upTo: $1, until: $2) }, check: check)
    }

    /// The launcher starts its game itself, twice: it crashes, then it ends normally.
    @MainActor private static func ownStartTest(_ launcher: Game, game: Game,
                                                wait: (String, Double, @MainActor () -> Bool) async -> Bool,
                                                check: (String, Bool) -> Void) async {
        let sessions = LauncherSessions.shared, engine = Engine.shared
        _ = await wait("the launcher started its game: shown as running", 40) { sessions.isRunning(game) }
        _ = await wait("the game crashed: no longer running", 40) { !sessions.isRunning(game) && engine.failureNote[game.id] != nil }
        check("…and that is said: \(engine.status) / \(engine.failureNote[game.id] ?? "no note")",
              engine.status.contains("0xC0000005") && engine.failureNote[game.id]?.contains("0xC0000005") == true)
        check("…the launcher is still open", sessions.isOpen(launcher.id) && !(sessions.programs[launcher.id] ?? []).isEmpty)
        engine.failureNote.removeValue(forKey: game.id)
        engine.status = ""
        _ = await wait("the launcher started it again: running", 40) { sessions.isRunning(game) }
        _ = await wait("it ended normally: no longer running", 40) { !sessions.isRunning(game) }
        check("…and nothing is said about it: \(engine.failureNote[game.id] ?? "no note")", engine.failureNote[game.id] == nil && !engine.status.contains("error"))
        check("…the launcher is still open", sessions.isOpen(launcher.id) && !(sessions.programs[launcher.id] ?? []).isEmpty)
    }

    /// The second part: Refresh, the counts, a game's helper in another folder, and Stop for the launcher's whole setup
    /// with and without a session. The test script also runs a program on the app's own Wine and one on another
    /// Wine: the first is the one "other program" here, and both must outlive the launcher's Stop.
    @MainActor private static func launcherBarTest(_ launcher: Game, game: Game,
                                                   wait: (String, Double, @MainActor () -> Bool) async -> Bool,
                                                   check: (String, Bool) -> Void) async {
        let library = GameLibrary.shared, sessions = LauncherSessions.shared, app = Launcher.shared, engine = Engine.shared
        guard let setup = launcher.wineSetup?.url else { return check("the launcher has its Wine setup", false) }
        // The launcher's setup shares the one Wine with the other program's: what is left is told by setup.
        let root = WineRuntimes.root(forPrefix: setup).resolvingSymlinksInPath().path
        func nothingLeft() -> Bool { !GuidedInstall.programsRun(in: setup) }
        let shown = library.game(game.id)
        check("the game's install folder was recorded: \(shown?.launcherInstallFolder.map { ($0 as NSString).lastPathComponent } ?? "none")",
              shown?.launcherInstallFolder?.isEmpty == false && shown?.launcherGameFolder == nil)
        engine.status = ""
        StoreLaunchers.shared.refresh(launcher, asked: true)
        _ = await wait("Refresh: \"no new games\" in the status bar", 20) { engine.status.hasSuffix("no new games.") }
        library.deleteCustom(game.id)
        StoreLaunchers.shared.refresh(launcher, asked: true)
        _ = await wait("Refresh: a missing game is added and named in the status bar", 20) {
            engine.status.contains(": added \(game.name)") && library.games.contains { $0.startsThrough == launcher.id }
        }
        guard let game = library.games.first(where: { $0.startsThrough == launcher.id }) else { return }
        _ = await wait("closed: no game, no launcher, the other program", 15) { RunningNow.current.summary == "1 other program" }
        _ = app.play(launcher, saved: true)
        _ = await wait("the launcher open: 1 launcher, no game", 60) {
            RunningNow.current.summary == "1 launcher · 1 other program" && engine.sortedPrograms.launchers[launcher.id] != nil
        }
        note("      \(StopAllGames.help)")
        _ = app.play(game, saved: true)
        _ = await wait("its game running, with a helper in another folder: 1 game, 1 launcher", 90) {
            RunningNow.current.summary == "1 game · 1 launcher" && (engine.sortedPrograms.games[game.id]?.count ?? 0) >= 2
        }
        note("      game: \((engine.sortedPrograms.games[game.id] ?? []).map(\.file).sorted()); launcher: \((engine.sortedPrograms.launchers[launcher.id] ?? []).map(\.file).sorted()); "
             + "others: \(engine.sortedPrograms.others.map(\.file).sorted()); \(RunningNow.current.title)")
        app.stop(game)
        _ = await wait("Stop on the game ends its helper too, and the launcher stays", 30) {
            engine.sortedPrograms.games[game.id] == nil && engine.sortedPrograms.launchers[launcher.id] != nil && sessions.isOpen(launcher.id)
        }
        _ = app.play(game, saved: true)
        _ = await wait("the game runs again", 90) { (engine.sortedPrograms.games[game.id]?.count ?? 0) >= 2 }
        sessions.stopAll(of: launcher)
        _ = await wait("Stop for the launcher: its session has ended and nothing runs in its setup", 40) { !sessions.isOpen(launcher.id) && nothingLeft() }
        _ = await wait("…and the other program still runs", 15) { RunningNow.current.summary == "1 other program" }
        // Without a session: a program left from before the app was started.
        let wine = Process()
        wine.executableURL = URL(fileURLWithPath: root + "/bin/wine")
        wine.arguments = [launcher.exePath]
        var environment = ProcessInfo.processInfo.environment
        environment["WINEPREFIX"] = setup.path
        environment["WINEDEBUG"] = "-all"
        wine.environment = environment
        wine.standardOutput = FileHandle.nullDevice
        wine.standardError = FileHandle.nullDevice
        do { try wine.run() } catch { return check("a program without a session starts", false) }
        _ = await wait("a program left without a session counts as the launcher", 60) {
            engine.sortedPrograms.launchers[launcher.id] != nil && !sessions.isOpen(launcher.id) && RunningNow.current.launchers == [launcher.name]
        }
        sessions.stopAll(of: launcher)
        _ = await wait("Stop for the launcher without a session: nothing runs in its setup", 40) { nothingLeft() }
        _ = await wait("…and the other program still runs", 15) { RunningNow.current.summary == "1 other program" }
        // A copy of the launcher.
        if let copy = library.duplicateAsCustom(launcher.id) {
            let tabs = StoreLaunchers.launchers(in: library.games).map(\.id)
            check("a copy of the launcher is in the library and is no launcher", library.game(copy.id) != nil && StoreLaunchers.isLauncherCopy(copy) && !StoreLaunchers.isLauncher(copy))
            check("…it has no tab, the launcher still has its own", !tabs.contains(copy.id) && tabs.contains(launcher.id))
            check("…it is not counted as installed", !StoreLaunchers.shared.countsAsInstalled(copy))
            check("…its Start is off", app.playBlocked(copy))
            check("…and a start says so and starts nothing", !app.play(copy, saved: true) && nothingLeft())
            check("…a Test Run too", !app.testRun(copy) && engine.runningGameID == nil && app.startingGameID == nil && nothingLeft())
            library.deleteCustom(copy.id)
        }
    }

    @MainActor private static func quit() {
        // A pending snapshot quits the app itself once it has drawn the windows.
        if !(environment["MGT_SNAPSHOT"] ?? "").isEmpty { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.terminate(nil) }
    }
    #endif
}
