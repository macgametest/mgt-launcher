import Foundation

/// What a look at the running programs needs to know about games and launchers, read on the main thread. The folders
/// are looked up off it, and only while a program runs, so an idle app never touches a game's disk.
struct ProgramRequest: Sendable {
    struct Launcher: Sendable {
        var id: String
        /// Windows folders, the same in every Wine setup (a store's game can bring its own copy of a launcher).
        var ownFolders: [String]
        var gamesFolders: [String]
    }
    struct Owner: Sendable {
        var id: String
        /// Mac folders; the first that is there counts.
        var folders: [String]
        /// Folders directly inside it whose programs are not the game (its installer's).
        var installerFolders: [String] = []
    }
    var launchers: [Launcher] = []
    var games: [Owner] = []

    /// Off the main thread.
    func look() -> SortedPrograms {
        ProgramSorter.shared.look(places: places, roots: Engine.mgtWineRoots(), command: { pid in
            Shell.run("/bin/ps", ["-ww", "-o", "command=", "-p", "\(pid)"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        })
    }

    /// Whose programs these files (Mac paths) are, by the same folders as a look. Off the main thread.
    func owners(of files: Set<String>) -> [String: ProgramPlace] {
        let places = files.isEmpty ? [] : places()
        var owners: [String: ProgramPlace] = [:]
        for file in files { owners[file] = ProgramSorter.place(of: ProgramFolders.shared.real(file), in: places) }
        return owners
    }

    private func places() -> [ProgramPlace] {
        var places: [ProgramPlace] = []
        for prefix in launchers.isEmpty ? [] : Set(Engine.knownPrefixes()) {
            for launcher in launchers {
                for folder in launcher.ownFolders {
                    if let path = Self.macPath(folder, in: prefix) { places.append(ProgramPlace(folder: ProgramFolders.shared.real(path), kind: .launcher, id: launcher.id)) }
                }
                for folder in launcher.gamesFolders {
                    if let path = Self.macPath(folder, in: prefix) { places.append(ProgramPlace(folder: ProgramFolders.shared.real(path), kind: .gamesFolder, id: launcher.id)) }
                }
            }
        }
        for game in games {
            guard let folder = ProgramFolders.shared.first(of: game.folders) else { continue }
            places.append(ProgramPlace(folder: folder, kind: .game, id: game.id))
            for name in game.installerFolders where !name.isEmpty && !name.contains("/") {
                places.append(ProgramPlace(folder: folder + "/" + name.lowercased(), kind: .gamesFolder, id: game.id))
            }
        }
        return places
    }

    /// "C:\Program Files\X" through the setup's drive links; nil for anything that is not such a path.
    static func macPath(_ windows: String, in prefix: String) -> String? {
        let parts = windows.split(separator: "\\")
        guard let drive = parts.first, drive.count == 2, drive.hasSuffix(":"), parts.count > 1 else { return nil }
        return prefix + "/dosdevices/" + drive.lowercased() + "/" + parts.dropFirst().joined(separator: "/")
    }
}

/// Folders' real paths, kept for half a minute: a look every 3 s does not ask a game's disk each time.
private final class ProgramFolders: @unchecked Sendable {
    static let shared = ProgramFolders()
    private let lock = NSLock()
    private var kept: [String: (time: Date, value: String?)] = [:]

    private func value(_ key: String, _ make: () -> String?) -> String? {
        lock.lock()
        if let known = kept[key], Date().timeIntervalSince(known.time) < 30 { lock.unlock(); return known.value }
        lock.unlock()
        let made = make()
        lock.lock()
        kept = kept.filter { Date().timeIntervalSince($0.value.time) < 30 }
        kept[key] = (Date(), made)
        lock.unlock()
        return made
    }

    func real(_ path: String) -> String { value("real " + path) { ProgramSorter.real(path) } ?? path }

    func first(of folders: [String]) -> String? {
        value("first " + folders.joined(separator: "\n")) {
            folders.first { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) }.map(ProgramSorter.real)
        }
    }
}

extension StoreLaunchers {
    /// The games and launchers a look sorts into: every launcher this app knows, the launchers' games in the library,
    /// and the game in the game slot. Other library games count by the game slot, not by their folders.
    static func programRequest() -> ProgramRequest {
        var request = ProgramRequest()
        for profile in GameInstaller.profiles {
            guard let spec = profile.installer?.launcherGames, let own = spec.ownFolders, !own.isEmpty else { continue }
            request.launchers.append(.init(id: profile.id, ownFolders: own, gamesFolders: spec.gamesFolders ?? []))
        }
        var seen: Set<[String]> = []
        for game in GameLibrary.shared.games {
            guard let launcher = launcher(of: game) else { continue }
            let folders = programFolders(of: game)
            if !folders.isEmpty, seen.insert(folders).inserted {
                request.games.append(.init(id: game.id, folders: folders, installerFolders: spec(for: launcher)?.installerFolders ?? []))
            }
        }
        if let game = RunningNow.slotGame, launcher(of: game) == nil {
            let folders = programFolders(of: game)
            if !folders.isEmpty { request.games.append(.init(id: game.id, folders: folders)) }
        }
        return request
    }

    /// Where a game's programs are: the folder its launcher recorded, else its program's. A tile that starts the
    /// launcher's own program (launcherGameFolder) has only the recorded folder.
    static func programFolders(of game: Game) -> [String] {
        var folders = recordedFolder(of: game).map { [$0] } ?? []
        if game.launcherGameFolder == nil, let exe = game.exeURL { folders.append(exe.deletingLastPathComponent().path) }
        return folders
    }

    /// The entry a look counts a launcher's game under: a copy of a tile has the same folder as the tile.
    static func programOwner(of game: Game) -> String {
        let folders = programFolders(of: game)
        guard !folders.isEmpty, launcher(of: game) != nil else { return game.id }
        return GameLibrary.shared.games.first { launcher(of: $0) != nil && programFolders(of: $0) == folders }?.id ?? game.id
    }
}

extension RunningNow {
    /// The game in the game slot; nil for a launcher's Test Run and for an installer.
    @MainActor static var slotGame: Game? {
        let engine = Engine.shared
        guard !engine.runsInstaller, let id = engine.runningGameID, let game = GameLibrary.shared.game(id),
              !StoreLaunchers.isLauncher(game) else { return nil }
        return game
    }

    /// From the engine's last look (every 3 s), the open sessions and the game slot: never a look at the processes.
    @MainActor static var current: RunningNow {
        let engine = Engine.shared, library = GameLibrary.shared, sorted = engine.sortedPrograms
        var games = Set(sorted.games.keys.filter { id in library.game(id).map { StoreLaunchers.launcher(of: $0) != nil } ?? false })
        var launchers = Set(sorted.launchers.keys).union(LauncherSessions.shared.open.keys)
        if let game = slotGame {
            // A started game is one until its run ends, also when its first program hands over to another one; not
            // when that has ended and only Wine's own or a launcher's programs are left.
            let owner = StoreLaunchers.programOwner(of: game)
            let left = sorted.games[owner] != nil || !sorted.others.isEmpty || !sorted.unclear.isEmpty
            if !engine.gameProgramEnded || left { games.insert(owner) }
        } else if let id = engine.runningGameID, let game = library.game(id), StoreLaunchers.isLauncher(game) {
            launchers.insert(id)
        } else if !engine.runsInstaller, let id = engine.runningGameID, library.game(id) == nil {
            games.insert(id)   // a Test Run of a game that is not in the library yet (Add a Game)
        }
        func name(_ id: String) -> String {
            if let name = library.game(id)?.name, !name.isEmpty { return name }
            return GameInstaller.profiles.first { $0.id == id }?.name ?? "The game"
        }
        return RunningNow(games: games.map(name).sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                          launchers: launchers.map(name).sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                          others: sorted.others.map(\.file).sorted(), unclear: sorted.unclear.count)
    }
}
