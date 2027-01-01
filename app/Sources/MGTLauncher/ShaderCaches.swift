import AppKit
import Foundation

/// Where a game keeps its shader caches: the game window's choice, else the profile's, else Shared.
enum CacheLocation: String, CaseIterable, Identifiable {
    case shared, gameFolder

    var id: String { rawValue }
    var title: String { self == .shared ? "MGT Cache" : "Game Folder" }
}

/// The shader caches of MGT DXMT, MTLd3D, Mullion, DXVK and DXMT, and Metal's cache of the plain Vulkan drivers. Every other
/// graphics choice keeps its caches as it always did, and shows nothing here.
///
///   <shared folder>/<driver>/<exe>/                    the shared cache folder (changed in the Shader Cache window)
///   <the .exe's folder>/MGT-ShaderCache.noindex/<driver>/   next to the game (Mullion adds <exe>/ there too)
///
/// The launcher only names the folder; launch.py makes it and turns it into the driver's variables (cache_variables).
/// Nothing is moved, and nothing is deleted except in the Shader Cache window.
@MainActor
enum ShaderCaches {
    nonisolated static let rootName = "MGT Cache.noindex"
    nonisolated static let gameFolderName = "MGT-ShaderCache.noindex"
    /// In the shared folder: says that it is MGT Launcher's. Without it nothing in the folder is used or deleted.
    nonisolated static let markerName = ".mgt-cache-root"
    /// In each cache folder: the games that used it and when (launch.py writes it).
    nonisolated static let infoName = "mgt-cache-info.json"
    /// UserDefaults: the shared folder the user chose; not set is the default.
    static let rootKey = "shaderCacheFolder"

    // MARK: The shared folder

    static var defaultRoot: URL { Paths.support.appendingPathComponent(rootName, isDirectory: true) }

    static var root: URL {
        #if DEBUG
        // A run on scratch data never uses the user's own folder.
        if ProcessInfo.processInfo.environment["MGT_SUPPORT_DIR"]?.isEmpty == false { return defaultRoot }
        #endif
        guard let saved = UserDefaults.standard.string(forKey: rootKey), !saved.isEmpty else { return defaultRoot }
        return URL(fileURLWithPath: DataFolderPath.resolved(saved), isDirectory: true)
    }

    static var usesDefaultRoot: Bool { root.path == defaultRoot.path }

    /// Makes the default folder when it isn't there. A folder the user chose is never made again: its disk may be away.
    private static func rootProblem() -> String? {
        let folder = root
        if usesDefaultRoot, let problem = makeRoot(folder) { return problem }
        guard isRoot(folder) else { return "The MGT Cache folder isn't there. Is its disk connected?\n\(folder.path)" }
        return FileManager.default.isWritableFile(atPath: folder.path) ? nil : "The MGT Cache folder can't be written to.\n\(folder.path)"
    }

    /// A new folder, or one that already is a cache folder; never one with other things in it. The message says why not.
    private static func makeRoot(_ folder: URL) -> String? {
        if isRoot(folder) { return nil }
        let fm = FileManager.default
        if let names = try? fm.contentsOfDirectory(atPath: folder.path), names.contains(where: { $0 != ".DS_Store" }) {
            return "There is already a folder of this name with other things in it:\n\(folder.path)"
        }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("MGT Launcher's shared shader cache\n".utf8).write(to: folder.appendingPathComponent(markerName))
        } catch {
            return "The folder can't be made: \(error.localizedDescription)"
        }
        // Not in Time Machine's backups: it is made again when it is gone.
        var excluded = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)
        return nil
    }

    nonisolated static func isRoot(_ folder: URL) -> Bool {
        kind(folder.path) == S_IFDIR && kind(folder.appendingPathComponent(markerName).path) == S_IFREG
    }

    /// The type of a file itself, never of what a link leads to; 0 when it isn't there.
    nonisolated static func kind(_ path: String) -> mode_t {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : 0
    }

    /// Uses `MGT Cache.noindex` in `parent` from now on (nil: the default folder). Nothing is moved. Returns what is wrong.
    static func changeRoot(to parent: URL?) -> String? {
        guard let parent else {
            if let problem = makeRoot(defaultRoot) { return problem }
            UserDefaults.standard.removeObject(forKey: rootKey)
            Engine.shared.report("Shader cache: shared folder \(defaultRoot.path) (default)")
            return nil
        }
        // The folder itself when it is a cache folder already.
        let chosen = parent.resolvingSymlinksInPath()
        let folder = isRoot(chosen) ? chosen : chosen.appendingPathComponent(rootName, isDirectory: true)
        if let problem = unsuitable(folder.deletingLastPathComponent()) { return problem }
        if let problem = makeRoot(folder) { return problem }
        // Inside the data folder: the default, which is no setting (the data folder is movable).
        if folder.standardizedFileURL.path == defaultRoot.standardizedFileURL.path { UserDefaults.standard.removeObject(forKey: rootKey) }
        else { UserDefaults.standard.set(DataFolderPath.stored(folder.path) as String, forKey: rootKey) }
        Engine.shared.report("Shader cache: shared folder \(folder.path)")
        return nil
    }

    private static func unsuitable(_ parent: URL) -> String? {
        var info = statfs()
        guard statfs(parent.path, &info) == 0 else { return "The folder isn't there." }
        let type = withUnsafePointer(to: &info.f_fstypename) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
        }
        guard type == "apfs", info.f_flags & UInt32(MNT_LOCAL) != 0 else {
            return "Choose a folder on a disk of this Mac that uses APFS. Network disks and other formats can damage shader caches."
        }
        guard info.f_flags & UInt32(MNT_RDONLY) == 0, FileManager.default.isWritableFile(atPath: parent.path) else {
            return "This folder can't be written to."
        }
        let path = parent.standardizedFileURL.path + "/"
        if path.contains("/Library/Mobile Documents/") || path.contains("/Library/CloudStorage/")
            || (try? parent.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true {
            return "Choose a folder that isn't kept in the cloud."
        }
        if path.contains(".app/") { return "Choose a folder outside apps." }
        let games = GameLibrary.shared.games
        let setups = games.map { $0.prefixURL.standardizedFileURL.path }
        let folders = games.compactMap { $0.exeURL?.deletingLastPathComponent().standardizedFileURL.path }
            + games.compactMap { StoreLaunchers.recordedFolder(of: $0) }
        if (setups + folders).contains(where: { $0.count > 1 && path.hasPrefix($0 + "/") }) {
            return "Choose a folder outside your games and Wine setups: uninstalling one would delete the caches."
        }
        return nil
    }

    // MARK: A game's cache

    /// MGT DXMT's caches keep the name of the trial that had them first, so nothing is converted again; its build has the
    /// same id (CACHE_ID, drivers/mgt-dxmt/build.sh), and so has every other build of it in the Drivers folder.
    nonisolated static let mgtDXMTName = "custom-Alloy-DXMT.2026-12-22"

    /// A driver's folder name, and whether only Metal's cache goes there (always shared, without a choice).
    static func driverFolder(_ choice: DriverChoice) -> (name: String, metalOnly: Bool)? {
        switch choice {
        case .mullion, .dxvkKosmicKrisp, .dxvkMoltenVK, .dxmt: return (choice.rawValue, false)
        case .mgtDXMT: return (mgtDXMTName, false)
        case .mtld3d: return (choice.rawValue, false)   // its one file, mtld3d_shaders.bin
        case .kosmicKrisp: return (choice.rawValue, true)
        // MGT Kiln: Metal's cache and its converted shaders (launch.py: IDM_SHADER_CACHE), in the shared folder by default
        // MGT Orbit, its build for Kitten Space Agency, has another converter and a folder of its own.
        case .kiln, .mgtOrbit: return (choice.rawValue, false)
        case .custom(let name):
            // A trial driver (debug builds): on Mullion it shares Mullion's caches, as before.
            let driver = DriverStore.shared.customDriver(named: name)
            switch driver?.graphics {
            case "mullion": return (DriverChoice.mullion.rawValue, false)
            // Another DXMT never shares the app's: both name their tables by the same converter version (32), whatever
            // each of them changed in the converter.
            // Builds of one driver share theirs by the id they carry (driver.json: cacheID).
            case "dxvk", "dxmt", "mtld3d": return ("custom-" + (driver?.cacheName ?? safeName(name, or: "driver")), false)
            // Another build of MGT Kiln goes on with the app's caches: its converter has an id of its own in every file's
            // name, so a build never reads what another converter made.
            case nil where driver?.cacheID == DriverChoice.kiln.rawValue: return (DriverChoice.kiln.rawValue, false)
            default: return nil
            }
        default: return nil
        }
    }

    struct Place {
        var location: CacheLocation
        /// Must be there already: the shared folder, or the folder of the game's .exe.
        var base: URL
        /// What launch.py gets: the driver's folder; for Mullion the one it makes mullion/<exe> in.
        var folder: URL
        /// The folder that holds this game's cache, to show and measure.
        var cache: URL
        var metalOnly: Bool
        /// The name of the game's .exe, when it is known and is the folder's name too (Mullion's Metal cache).
        var program: String?
    }

    /// Where this game's cache goes with these graphics, or nil when MGT Launcher doesn't choose its place: another
    /// driver, or a game with a system of its own. Variables never change it: the cache folder variables are the
    /// launcher's own (launch.py leaves out any others).
    /// `exe`: the program the start really uses (a renderer can name another one).
    static func place(for game: Game, choice: DriverChoice, exe: URL? = nil, at wanted: CacheLocation? = nil) -> Place? {
        guard let driver = driverFolder(choice), !hasOwnSystem(game) else { return nil }
        return candidate(for: game, choice: choice, driver: driver, exe: exe, at: wanted, checkOpenGL: true)
    }

    private static func candidate(for game: Game, choice: DriverChoice, driver: (name: String, metalOnly: Bool), exe: URL?,
                                  at wanted: CacheLocation?, checkOpenGL: Bool) -> Place? {
        let program = program(of: game, choice: choice, exe: exe)
        let name = safeName(program?.lastPathComponent ?? game.name, or: game.id)
        let isMullion = driver.name == DriverChoice.mullion.rawValue
        let location = driver.metalOnly ? .shared : wanted ?? location(of: game)
        var place: Place
        if location == .gameFolder, let base = program?.deletingLastPathComponent() {
            let top = base.appendingPathComponent(gameFolderName, isDirectory: true)
            let own = top.appendingPathComponent(driver.name, isDirectory: true)
            place = Place(location: .gameFolder, base: base, folder: isMullion ? top : own,
                          cache: isMullion ? own.appendingPathComponent(name, isDirectory: true) : own, metalOnly: false)
        } else {
            let own = root.appendingPathComponent(driver.name, isDirectory: true).appendingPathComponent(name, isDirectory: true)
            place = Place(location: .shared, base: root, folder: isMullion ? root : own, cache: own, metalOnly: driver.metalOnly)
        }
        if program?.lastPathComponent == name { place.program = name }
        // OpenGL is drawn by WineMetalGL, whose caches stay as they are. A cache with a database shows that the game
        // really uses the chosen driver, whatever its .exe says.
        if checkOpenGL, [.mgtDXMT, .mullion, .dxmt].contains(choice), usesOnlyOpenGL(game, program: program),
           !CacheLocation.allCases.contains(where: { other in
               candidate(for: game, choice: choice, driver: driver, exe: exe, at: other, checkOpenGL: false)
                   .map { hasDatabase($0.cache) } ?? false
           }) {
            return nil
        }
        return place
    }

    /// Games whose profile brings drivers of its own keep their caches by that (Detroit: Become Human),
    /// unless the driver's folder is known here (MGT Orbit).
    private static func hasOwnSystem(_ game: Game) -> Bool {
        guard let profile = GameLibrary.shared.profile(for: game) else { return false }
        return profile.gameShaderCache != nil || profile.offlineShaderBuild != nil
            || (profile.extraDrivers ?? []).contains { driverFolder(DriverChoice(rawValue: $0)) == nil }
    }

    /// The program whose name the cache gets; nil when it isn't known (a tile that starts its launcher by a link).
    private static func program(of game: Game, choice: DriverChoice, exe: URL?) -> URL? {
        if game.startsByLauncherLink {
            return GameNotes.shared.note(for: game)?.facts.programs.first.map { URL(fileURLWithPath: $0.path) }
        }
        // A launcher's game whose tile starts the game's small starter: its main program.
        if let main = game.launcherProgram, !main.isEmpty { return URL(fileURLWithPath: main) }
        if let exe { return exe }
        guard let own = game.exeURL else { return nil }
        guard let other = game.renderer(for: choice)?.exe else { return own }
        return own.deletingLastPathComponent().appendingPathComponent(other)
    }

    private static func usesOnlyOpenGL(_ game: Game, program: URL?) -> Bool {
        if game.startsByLauncherLink { return GameNotes.shared.note(for: game)?.apis == [.openGL] }
        return program.flatMap { ExeInspector.inspect($0) }?.graphicsAPI == .openGL
    }

    nonisolated static func hasDatabase(_ folder: URL) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).contains { $0.hasPrefix("shaders_") }
    }

    nonisolated static func safeName(_ text: String, or fallback: String) -> String {
        var name = text.map { "/:\\".contains($0) || $0.isNewline ? "-" : String($0) }.joined()
            .trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        name = String(name.prefix(80))
        return name.isEmpty ? (fallback.isEmpty || fallback == text ? "game" : safeName(fallback, or: "")) : name
    }

    // MARK: The choice

    static func defaultLocation(of game: Game) -> CacheLocation {
        GameLibrary.shared.profile(for: game)?.cacheLocation.flatMap(CacheLocation.init(rawValue:)) ?? .shared
    }

    static func location(of game: Game) -> CacheLocation {
        game.cacheLocation.flatMap(CacheLocation.init(rawValue:)) ?? defaultLocation(of: game)
    }

    // MARK: Before a start

    /// The arguments for launch.py; none when the place isn't MGT Launcher's to choose.
    static func arguments(for game: Game, choice: DriverChoice, exe: URL) -> [String] {
        guard let place = place(for: game, choice: choice, exe: exe) else { return [] }
        if place.location == .shared { _ = rootProblem() }
        return ["--cache-base", place.base.path, "--cache-folder", place.folder.path]
            + (place.program.map { ["--cache-program=\($0)"] } ?? [])
    }

    /// Why the cache's place can't be used, or nil. Metal's small cache alone never stops a start (launch.py then uses
    /// its usual folder).
    static func problem(for game: Game, choice: DriverChoice) -> String? {
        guard let place = place(for: game, choice: choice), !place.metalOnly else { return nil }
        return problem(with: place)
    }

    static func problem(with place: Place) -> String? {
        if place.location == .shared { return rootProblem() }
        guard FileManager.default.fileExists(atPath: place.base.path) else { return "The game's folder isn't there. Is its disk connected?" }
        let made = place.base.appendingPathComponent(gameFolderName).path
        let target = FileManager.default.fileExists(atPath: made) ? made : place.base.path
        return FileManager.default.isWritableFile(atPath: target) ? nil : "The game's folder can't be written to."
    }

    /// Whether any game, store launcher or installer may be using a cache. Slow (a look at the running programs).
    nonisolated static func wineIsRunning() -> Bool {
        // The Wines in the app and in its data folder both have the name in their path.
        Shell.run("/usr/bin/pgrep", ["-f", "MGT Launcher.*wineserver"]).status != 1
    }
}

// MARK: - What is in the shared folder

/// One .exe's cache of one driver in the shared folder.
struct SharedCache: Identifiable, Codable, Equatable, Sendable {
    var driver: String
    var name: String
    var path: String
    var bytes: Int64
    var lastUsed: Date?
    /// The games that used it, as launch.py noted them.
    var games: [String]

    var id: String { path }
}

enum SharedCacheFolder {
    private struct Info: Codable { var games: [String]?; var lastUsed: Double? }

    static let drivers: Set<String> = ["mullion", "dxvk-kosmickrisp", "dxvk-moltenvk", "dxmt",
                                       "kosmickrisp", "kosmickrisp-latest", "kiln", "mtld3d",
                                       // gone (MoltenVK (id Tech), MGT-Proton): their folders are left over, shown until deleted
                                       "moltenvk", "mgt-proton"]

    static func isDriver(_ name: String) -> Bool {
        drivers.contains(name) || (name.hasPrefix("custom-") && name.count > "custom-".count)
    }

    /// Whether a driver's cache folder can have something of this name in it.
    static func isExpected(_ item: String, driver: String) -> Bool {
        if item == ShaderCaches.infoName || item == ".DS_Store" { return true }
        if item.hasPrefix(ShaderCaches.infoName + "."), item.hasSuffix(".new") { return true }
        switch driver {
        case "mullion":
            return item == "com.apple.metal" || item.hasPrefix("shaders_") || item.hasPrefix("pipelines_") || item.hasSuffix(".metallib")
        case "dxmt": return item == "metal" || item.hasPrefix("shaders_")
        case "kosmickrisp", "kosmickrisp-latest", "moltenvk": return item == "metal"
        case "kiln": return ["metal", "convert"].contains(item)
        case "mtld3d": return item.hasPrefix("mtld3d_shaders")
        case "dxvk-kosmickrisp", "dxvk-moltenvk": return ["dxvk", "metal"].contains(item)
        // A driver from the Drivers folder; "shaders_" and "d3d12_shaders_" are a DXMT's databases.
        default:
            return ["mesa", "dxvk", "metal"].contains(item)
                || ["vkd3d-proton", "shaders_", "d3d12_shaders_", "mtld3d_shaders"].contains { item.hasPrefix($0) }
        }
    }

    /// Every cache in the folder; empty ones are left out, and so is a Mullion or DXMT folder without a database (only
    /// WineMetalGL drew that game). Slow with many files; links are never followed.
    static func read(_ root: URL) -> [SharedCache] {
        guard ShaderCaches.isRoot(root) else { return [] }
        let fm = FileManager.default
        func folders(_ parent: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(atPath: parent.path)) ?? [])
                .map { parent.appendingPathComponent($0, isDirectory: true) }
                .filter { ShaderCaches.kind($0.path) == S_IFDIR }
        }
        var found: [SharedCache] = []
        for driver in folders(root) where isDriver(driver.lastPathComponent) {
            for cache in folders(driver) {
                let driverName = driver.lastPathComponent
                if ["mullion", "dxmt", ShaderCaches.mgtDXMTName].contains(driverName), !ShaderCaches.hasDatabase(cache) { continue }
                let (bytes, newest) = measure(cache)
                guard bytes > 0 else { continue }
                let info = (try? Data(contentsOf: cache.appendingPathComponent(ShaderCaches.infoName)))
                    .flatMap { try? JSONDecoder().decode(Info.self, from: $0) }
                let noted = info?.lastUsed.map { Date(timeIntervalSince1970: $0) }
                found.append(SharedCache(driver: driverName, name: cache.lastPathComponent, path: cache.path, bytes: bytes,
                                         lastUsed: [noted, newest].compactMap { $0 }.max(), games: info?.games ?? []))
            }
        }
        return found
    }

    /// The space the cache takes on disk (without launch.py's note), and its newest change.
    static func measure(_ folder: URL) -> (bytes: Int64, newest: Date?) {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .contentModificationDateKey]
        guard ShaderCaches.kind(folder.path) == S_IFDIR,
              let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return (0, nil) }
        var bytes: Int64 = 0
        var newest: Date?
        for case let file as URL in items {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            let name = file.lastPathComponent
            if name == ShaderCaches.infoName || name == ".DS_Store" { continue }
            bytes += Int64(values.totalFileAllocatedSize ?? 0)
            if let date = values.contentModificationDate, date > newest ?? .distantPast { newest = date }
        }
        return (bytes, newest)
    }

    /// Whether the files take more than `limit` bytes on disk. Stops counting there, so a large cache is told quickly;
    /// also when the task is cancelled.
    static func isLarger(_ folder: URL, than limit: Int64) -> Bool {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        guard ShaderCaches.kind(folder.path) == S_IFDIR,
              let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return false }
        var bytes: Int64 = 0
        for case let file as URL in items {
            if Task.isCancelled { return false }
            let name = file.lastPathComponent
            guard name != ShaderCaches.infoName, name != ".DS_Store",
                  let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            bytes += Int64(values.totalFileAllocatedSize ?? 0)
            if bytes > limit { return true }
        }
        return false
    }

    /// Why a cache must not be deleted; nil when it may be. It has to be exactly <root>/<driver>/<name>: real folders,
    /// no links, a known driver, and nothing in it that isn't the driver's.
    static func reasonToKeep(_ cache: SharedCache, root: URL) -> String? {
        guard ShaderCaches.isRoot(root) else { return "the MGT Cache folder isn't MGT Launcher's any more" }
        guard isDriver(cache.driver), !cache.name.isEmpty, cache.name != ".", cache.name != "..", !cache.name.contains("/") else {
            return "its name isn't a cache's"
        }
        let driver = root.appendingPathComponent(cache.driver, isDirectory: true)
        let folder = driver.appendingPathComponent(cache.name, isDirectory: true)
        guard folder.path == cache.path else { return "it isn't in the MGT Cache folder" }
        guard ShaderCaches.kind(driver.path) == S_IFDIR, ShaderCaches.kind(folder.path) == S_IFDIR else {
            return "it isn't there any more, or it is a link"
        }
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return "it can't be read" }
        for item in items.sorted() {
            if !isExpected(item, driver: cache.driver) { return "“\(item)” in it isn't a part of the cache" }
            if ShaderCaches.kind(folder.appendingPathComponent(item).path) == S_IFLNK { return "“\(item)” in it is a link" }
        }
        if cache.driver == "mullion", isLocked(folder.appendingPathComponent("com.apple.metal/mullion.lock")) {
            return "a running program is using it"
        }
        return nil
    }

    /// Mullion holds this lock for as long as a program runs on the cache.
    private static func isLocked(_ file: URL) -> Bool {
        let descriptor = open(file.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return errno != ENOENT }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return true }
        flock(descriptor, LOCK_UN)
        return false
    }

    /// Moves the caches to the Trash, each one checked again right before. Returns what stayed, and why.
    static func trash(_ caches: [SharedCache], root: URL, move: (URL) throws -> Void) -> [String] {
        var kept: [String] = []
        for cache in caches {
            if let reason = reasonToKeep(cache, root: root) {
                kept.append("\(cache.name): \(reason)")
                continue
            }
            do {
                try move(URL(fileURLWithPath: cache.path, isDirectory: true))
            } catch {
                kept.append("\(cache.name): \(error.localizedDescription)")
            }
        }
        return kept
    }
}
