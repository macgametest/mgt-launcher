import Foundation

/// Which Wine runs a Wine setup (one-Wine plan: the 64-bit, 32-bit and Xbox Wines are built from scratch by script).
/// - Every setup runs on the one Wine (`standard`), the app's own, in debug and release builds. Xbox games too, through
///   Xodus.
/// - A setup's record may name another Wine (`WineSetup.wine`): a program's own Wine, made from the one Wine
///   (ProgramWine), or in debug builds one put in Application Support for a trial.
/// - Debug builds: a game may name any Wine there is for its own launches (`Game.debugWine`, game window › Wine).
/// Every launch.py call gets the Wine of the setup it works on (Engine.configurePython), so creating a setup, Runtimes,
/// Run an Installer and the game itself never use two different Wines on one setup.
enum WineRuntimes {
    struct Runtime: Identifiable, Hashable {
        let id: String
        let root: URL
        let title: String
    }

    /// The app's own Wine (Resources/wine).
    nonisolated static let appID = "app"

    /// The Wine every setup runs on unless its record names another.
    nonisolated static var standard: URL { Paths.wine }

    nonisolated static func isWine(_ url: URL) -> Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: url.appendingPathComponent("bin/wine").path)
            && fm.isExecutableFile(atPath: url.appendingPathComponent("bin/wineserver").path)
    }

    /// "app", or a folder name in Application Support/MGT Launcher ("Rockstar Wine"): the Wine's folder, nil when
    /// it is not there.
    nonisolated static func root(_ id: String?) -> URL? {
        guard let id, !id.isEmpty else { return nil }
        let url: URL
        switch id {
        case appID: url = Paths.wine
        default:
            guard !id.contains("/") else { return nil }
            url = Paths.support.appendingPathComponent(id, isDirectory: true)
        }
        return isWine(url) ? url : nil
    }

    /// The id `root(_:)` reads back for a Wine's folder.
    nonisolated static func id(of root: URL) -> String {
        let path = root.standardizedFileURL.path
        if path == Paths.wine.standardizedFileURL.path { return appID }
        return root.lastPathComponent
    }

    /// Every Wine there is: the app's and each Wine folder in Application Support/MGT Launcher (a program's own Wine, a
    /// trial Wine). For debug builds' Wine menu and the clean-up's "is this ours".
    nonisolated static func all() -> [Runtime] {
        var roots = [Paths.wine]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Paths.support.path)) ?? []
        for name in names.sorted() where !name.hasPrefix(".") {
            let url = Paths.support.appendingPathComponent(name, isDirectory: true)
            if isWine(url) { roots.append(url) }
        }
        return roots.map { Runtime(id: id(of: $0), root: $0, title: title($0)) }
    }

    /// "Rockstar Wine: MGT Wine (one) 11.22 · Rockstar": the folder and what the Wine says about itself (lib/wine/mgt-engine.json).
    nonisolated static func title(_ root: URL) -> String {
        let folder: String
        switch id(of: root) {
        case appID: folder = "The app's own Wine"
        default: folder = root.lastPathComponent
        }
        let file = root.appendingPathComponent("lib/wine/mgt-engine.json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = json["name"] as? String, !name.isEmpty else { return folder }
        return "\(folder): \(name)"
    }

    /// The Wine of the setup at `prefix`: its record's own Wine when that is there, else the one Wine.
    nonisolated static func root(forPrefix prefix: URL) -> URL {
        let path = prefix.standardizedFileURL.path
        if let setup = WineSetupStore.allSetups().first(where: { $0.url.standardizedFileURL.path == path }),
           let own = root(setup.wine) { return own }
        return standard
    }

    /// The Wine for launch.py called with `arguments`: that of its `--prefix`, else of the shared setup it names.
    nonisolated static func root(forArguments arguments: [String]) -> URL {
        if let index = arguments.firstIndex(of: "--prefix"), index + 1 < arguments.count {
            return root(forPrefix: URL(fileURLWithPath: arguments[index + 1], isDirectory: true))
        }
        return root(forPrefix: arguments.contains("--older") ? Paths.olderPrefix : Paths.prefix)
    }

    /// The variables of the setup launch.py works on with `arguments` (its `--prefix`): WineSetup.variables, for every
    /// Wine that call starts. Empty for a setup without them and for calls on no setup.
    nonisolated static func variables(forArguments arguments: [String]) -> [String: String] {
        guard let index = arguments.firstIndex(of: "--prefix"), index + 1 < arguments.count else { return [:] }
        let path = URL(fileURLWithPath: arguments[index + 1], isDirectory: true).standardizedFileURL.path
        return WineSetupStore.allSetups().first(where: { $0.url.standardizedFileURL.path == path })?.variables ?? [:]
    }

    /// A Wine's own setup: the setup whose record names that Wine (the "Old Wine setup" for the app's own Wine, the
    /// 64-bit Wine before the one Wine). Nil for a Wine without one, or when its folder is not there.
    nonisolated static func ownSetup(_ id: String?) -> WineSetup? {
        guard let id, !id.isEmpty else { return nil }
        return WineSetupStore.allSetups().first { $0.wine == id && $0.exists }
    }

    /// Debug builds: the setup a game runs in when the game window chose a Wine that has its own setup. The game then
    /// runs on that Wine in that setup as it is (the old Wine must run as before, nothing changed):
    /// not in the game's own setup, which another Wine made. Nil otherwise: the game's own setup.
    nonisolated static func debugSetup(for game: Game) -> WineSetup? {
        guard AppUpdate.isDebug, fixedRoot(for: game) == nil, root(game.debugWine) != nil else { return nil }
        return ownSetup(game.debugWine)
    }

    /// A program installed by its own installer into a setup made for it, whose record names a Wine (a profile's
    /// installer `wine`): that Wine, fixed; the game window's Wine (debug) choice does not move it. Nil for every
    /// other game.
    nonisolated static func fixedRoot(for game: Game) -> URL? {
        guard let setup = game.wineSetup, setup.reservedFor != nil, setup.wine != nil else { return nil }
        return root(setup.wine)
    }

    // MARK: A program's own Wine, made from the one Wine (ProgramWine)

    /// The app's pack for the Wine a profile or a setup names, or nil: then this app can't make that Wine.
    nonisolated static func pack(_ id: String?) -> ProgramWine.Pack? {
        ProgramWine.pack(for: id, in: Paths.resources.appendingPathComponent("wine-packs", isDirectory: true))
    }

    @MainActor private static var preparing: Set<String> = []

    /// Makes the Wine `id` from the one Wine when it is missing, and makes it again when the one Wine or the app's
    /// pack has changed (never while a program runs on it). In the background; `completion` gets what is wrong, or nil.
    /// Nothing happens for a Wine without a pack.
    @MainActor static func prepareOwnWine(_ id: String?, completion: @escaping @MainActor (String?) -> Void) {
        guard let id, let pack = pack(id) else { return completion(nil) }
        guard preparing.insert(id).inserted else { return completion("“\(id)” is being made. Try again in a moment.") }
        let base = standard, target = Paths.support.appendingPathComponent(id, isDirectory: true)
        Task.detached(priority: .userInitiated) {
            var lines: [String] = []
            let problem = ProgramWine.make(pack, from: base, at: target, inUse: { inUse(target) }, log: { lines.append($0) })
            let report = lines
            await MainActor.run {
                preparing.remove(id)
                for line in report { Engine.shared.report(line) }
                completion(problem)
            }
        }
    }

    /// True when any process runs from the Wine in `root` (its wineserver too).
    nonisolated private static func inUse(_ root: URL) -> Bool {
        let folder = root.resolvingSymlinksInPath().path + "/"
        return Shell.run("/bin/ps", ["-axo", "pid="]).output.split(whereSeparator: \.isWhitespace)
            .contains { Int32($0).map { Engine.executablePath($0).hasPrefix(folder) } ?? false }
    }

    /// The Wine `game` runs on: in debug builds the one it names (game window › Wine), else its setup's.
    nonisolated static func root(for game: Game) -> URL {
        if let fixed = fixedRoot(for: game) { return fixed }
        if AppUpdate.isDebug, let chosen = root(game.debugWine) { return chosen }
        return root(forPrefix: game.prefixURL)
    }
}
