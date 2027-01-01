import AppKit
import Carbon
import Combine

// MARK: Stop the running game (2026-11-19)

/// "Stop <game>" (Game menu, Dock menu, ⌥⌘K anywhere while a game runs): stops the running game at once, without a
/// question. A question can open behind a full-screen game where nobody sees it (seen with Space Marine), so none is
/// asked. If the game is still there after 3 seconds, every Wine program is stopped (a force quit).
@MainActor
enum StopGame {
    static let hotKeySetting = "stopGameHotKey"

    /// When the game in the game slot was started (StopGameHotKey keeps it).
    fileprivate(set) static var slotSince: Date?

    private static var slotID: String? { Engine.shared.runningGameID ?? Launcher.shared.startingGameID }

    /// What is stopped: the game started last. A launcher's game counts once one of its programs is seen (the engine's
    /// look every 3 s) while its launcher's session is open.
    static var choice: StopChoice? {
        let library = GameLibrary.shared, sorted = Engine.shared.sortedPrograms, slot = slotID
        let canStop = sorted.games.keys.filter { id in
            library.game(id).flatMap { StoreLaunchers.launcher(of: $0) }.map { LauncherSessions.shared.isOpen($0.id) } ?? false
        }
        let slotOwner = slot.flatMap { library.game($0) }.map { StoreLaunchers.programOwner(of: $0) } ?? slot
        return StopChoice.make(slot: slot == nil ? nil : slotSince ?? Date(), slotID: slotOwner, running: sorted, canStop: Set(canStop))
    }

    /// The name of the game that would be stopped, for the menus; nil when nothing runs.
    static var runningName: String? {
        let id: String?
        switch choice {
        case .slot: id = slotID
        case .launcherGame(let game): id = game
        case nil: return nil
        }
        let name = id.flatMap { GameLibrary.shared.game($0)?.name } ?? ""
        return name.isEmpty ? "the Game" : name
    }

    static func now() {
        let engine = Engine.shared
        guard let choice, let name = runningName else { return }
        // A launcher's game: only its own programs (as Stop on its tile). Its launcher stays open, and what does not
        // end never leads to stopping everything.
        if case .launcherGame(let id) = choice {
            guard let game = GameLibrary.shared.game(id) else { return }
            LauncherSessions.shared.stop(game)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        engine.report("Stop \(name) (no question)")
        Launcher.shared.stop()
        // Back to the launcher, out of the game's full-screen space.
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            // An open store launcher's programs are not this game's: they are left alone (LauncherSessions).
            let apps = LauncherSessions.shared.allPrograms
            if engine.runningGameID != nil || engine.wineProgramNames.contains(where: { !apps.contains($0.lowercased()) }) {
                engine.report("Stop \(name): still running after 3 s, stopping every Wine program")
                engine.stopAllGames()
            }
            engine.status = "Stopped \(name)."
        }
    }

    /// Stop All from the menus: no question either (⌥⇧⌘K).
    static func all() {
        Engine.shared.report("Stop All (no question)")
        Engine.shared.stopAllGames()
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// ⌥⌘K system-wide while a game runs: works when a full-screen game has the keyboard and the menu bar can't be
/// reached. A Carbon hot key needs no macOS permission (no Accessibility, Input Monitoring or Screen Recording). It is
/// registered only while a game runs, so other apps have the combination the rest of the time.
@MainActor
final class StopGameHotKey {
    static let shared = StopGameHotKey()
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var watch: AnyCancellable?
    private var slot: AnyCancellable?

    func start() {
        slot = Engine.shared.$runningGameID.removeDuplicates().sink { id in
            MainActor.assumeIsolated { StopGame.slotSince = id == nil ? nil : Date() }
        }
        // Also for a launcher's game: what runs (every 3 s) and the launchers' open sessions. The values are read when
        // all are set.
        watch = Publishers.Merge3(Engine.shared.$runningGameID.map { _ in () }, Engine.shared.$sortedPrograms.map { _ in () },
                                  LauncherSessions.shared.$open.map { _ in () })
            .receive(on: RunLoop.main).sink { [weak self] in
                MainActor.assumeIsolated { self?.update() }
            }
    }

    func update() {
        let enabled = UserDefaults.standard.object(forKey: StopGame.hotKeySetting) as? Bool ?? true
        let running = Engine.shared.runningGameID != nil || StopGame.choice.map { $0 != .slot } ?? false
        if running && enabled { register() } else { unregister() }
    }

    private func register() {
        guard hotKey == nil else { return }
        if handler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { StopGame.now() } }
                return noErr
            }, 1, &type, nil, &handler)
        }
        let id = EventHotKeyID(signature: OSType(0x4D47_5453), id: 1) // "MGTS"
        RegisterEventHotKey(UInt32(kVK_ANSI_K), UInt32(cmdKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKey)
    }

    private func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
    }
}
