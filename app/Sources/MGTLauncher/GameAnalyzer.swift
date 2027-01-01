import Foundation

// MARK: What is asked

/// A program a profile names: the game itself, or only its starter. `folder` is the end of its folder's path when the
/// name alone is not enough ("bin/x64_dx12").
struct ProfileProgram: Codable, Equatable, Sendable {
    enum Role: String, Codable, Sendable { case game, starter }
    var name: String
    var role: Role
    var folder: String?

    func fits(_ url: URL) -> Bool {
        guard url.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame else { return false }
        guard let folder, !folder.isEmpty else { return true }
        let end = "/" + folder.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return url.deletingLastPathComponent().path.lowercased().hasSuffix(end)
    }
}

/// The parameters of one look at a game (GameAnalyzer). Nothing here needs a window, and nothing is changed by it.
struct GameLookup: Sendable {
    struct Parts: OptionSet, Sendable {
        let rawValue: Int
        static let graphics = Parts(rawValue: 1)
        static let protection = Parts(rawValue: 2)
        static let dlss = Parts(rawValue: 4)
        static let all: Parts = [.graphics, .protection, .dlss]
        /// Only which profiles programs are near (GameFacts.profiles): names, and the header of those that fit.
        static let profilesOnly: Parts = []
    }

    struct Limits: Sendable {
        var seconds = 5.0
        var depth = 9
        /// Programs are looked for this many folders down (Unreal's are three down).
        var programDepth = 5
        var entries = 20_000
        var programs = 64
        var libraries = 200
        var textBytes = 48 << 20
    }

    struct Known: Sendable {
        var profileID: String
        var programs: [ProfileProgram]
    }

    /// Whether a file or folder is a launcher's own. A game's install folder can lie inside the launcher's folder
    /// (Ubisoft's "games"): it is the game's.
    func isLaunchers(_ url: URL) -> Bool {
        never.contains { own in
            guard GameAnalyzer.isInside(url, own) else { return false }
            guard let folder, GameAnalyzer.isInside(folder, own), !GameAnalyzer.isInside(own, folder) else { return true }
            return !GameAnalyzer.isInside(url, folder)
        }
    }

    /// The program that was added or chosen: the game or only its starter. Nil: look in `folder`.
    var program: URL?
    /// The game's program as its launcher records it: taken as it is.
    var recordedProgram: URL?
    /// The game's install folder; nil: worked out from the program.
    var folder: URL?
    /// A store launcher's own folders: nothing in them is ever read or taken for the game.
    var never: [URL] = []
    var known: [Known] = []
    /// Beginnings of file names (lowercase) only this launcher's games import.
    var gameLibraries: [String] = []
    var parts: Parts = .all
    var limits = Limits()
}

// MARK: What is found

/// What a look at a game's files found. Nil or `.notKnown` is never a "no".
struct GameFacts: Codable, Equatable, Sendable {
    struct Program: Codable, Equatable, Sendable {
        var path: String
        var is64Bit: Bool
        var largeAddressAware: Bool
        /// What its imports, its Direct3D 12 export or a DLL of the game it imports name, newest first.
        var apis: [GraphicsAPI]
        /// Only named in its data: it may use them.
        var hints: [GraphicsAPI]
        var protectedCode: Bool
        var vmProtect: Bool
        var reason: Reason

        var name: String { (path as NSString).lastPathComponent }
    }

    /// Why a program was taken for the game's.
    enum Reason: String, Codable, Sendable { case chosen, recorded, profile, unity, unreal, launcherLibrary, namedByStarter, graphics }

    enum DLSS: String, Codable, Sendable {
        /// nvngx_dlss.dll, a 64-bit Windows DLL.
        case found
        /// Only other DLSS files.
        case clues
        /// A finished look found none.
        case notFound
        case notKnown
    }

    enum End: String, Codable, Sendable {
        case finished
        /// A limit of time, entries or programs was reached: what is missing is not known.
        case partial
        case cancelled
        /// Another look still waits for this disk.
        case diskBusy
        /// The folder or program isn't there.
        case missing
    }

    var end: End = .missing
    /// The game's programs; more than one when they can't be told apart.
    var programs: [Program] = []
    /// The profiles whose game programs were found near the program that was asked about.
    var profiles: [String] = []
    /// The program asked about, when it is only the game's starter.
    var starter: String?
    /// The program asked about can't be read as a Windows program (an encrypted Xbox game).
    var unreadable: String?
    var dlss: DLSS = .notKnown
    /// DLSS files found, relative to the folder.
    var dlssFiles: [String] = []
    var frameGeneration = false
    var rayReconstruction = false
    var antiCheat: [String] = []
    /// The folder that was looked through.
    var folder: String?

    /// A question is only answered when all programs agree.
    private func agreed<Value: Equatable>(_ value: (Program) -> Value) -> Value? {
        guard let first = programs.first.map(value), programs.allSatisfy({ value($0) == first }) else { return nil }
        return first
    }

    var is64Bit: Bool? { agreed(\.is64Bit) }
    var largeAddressAware: Bool? { agreed(\.largeAddressAware) }
    /// A program whose graphics can't be told doesn't speak against the others. Nil: they differ.
    var agreedAPIs: [GraphicsAPI]? {
        let lists = programs.map(\.apis).filter { !$0.isEmpty }
        guard let first = lists.first else { return [] }
        return lists.allSatisfy { $0 == first } ? first : nil
    }
    /// Everything the programs name.
    var allAPIs: [GraphicsAPI] { GameAnalyzer.sorted(Set(programs.flatMap(\.apis))) }
    var hints: [GraphicsAPI] { GameAnalyzer.sorted(Set(programs.flatMap(\.hints)).subtracting(allAPIs)) }
    var protectedCode: Bool { programs.contains(where: \.protectedCode) }
    var vmProtect: Bool { programs.contains(where: \.vmProtect) }
}

extension GraphicsAPI: Codable {}

// MARK: The analyzer

/// Looks at a game's files and says what the game is: its real program, 32- or 64-bit, graphics, protection and DLSS.
/// Used by the Analyze window, adding games, a launcher's games and new games' defaults, each with its own parameters.
/// It reads only, changes nothing, always ends in time, and has at most one look waiting for each disk.
enum GameAnalyzer {
    static func look(_ lookup: GameLookup) async -> GameFacts {
        guard let place = lookup.folder ?? lookup.program ?? lookup.recordedProgram else { return GameFacts() }
        switch await timed(place, seconds: lookup.limits.seconds, { read(lookup, limit: $0) }) {
        case .done(let facts): return facts
        case .tooLong: return GameFacts(end: .partial)
        case .cancelled: return GameFacts(end: .cancelled)
        case .diskBusy: return GameFacts(end: .diskBusy)
        }
    }

    enum Timed<Value: Sendable>: Sendable { case done(Value), tooLong, cancelled, diskBusy }

    /// Reads from a disk with a time limit. `work` asks its limit between reads and returns what it has; when it can't
    /// (the disk doesn't answer), nobody waits for it, and no second one starts on that disk.
    static func timed<Value: Sendable>(_ place: URL, seconds: Double,
                                       _ work: @escaping @Sendable (LookLimit) -> Value) async -> Timed<Value> {
        let disk = disk(of: place.path)
        // A short look that is still running (a game's own in the background) is waited for, within the same time.
        let start = Date()
        while !DiskLooks.shared.begin(disk) {
            if Task.isCancelled { return .cancelled }
            guard Date().timeIntervalSince(start) < min(2, seconds / 2) else { return .diskBusy }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let left = max(0.1, seconds - Date().timeIntervalSince(start))
        let limit = LookLimit(seconds: left)
        let answer = OnceAnswer<Timed<Value>>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.wait(continuation)
                // A read that waits for a disk can't be ended from outside, so it has its own thread.
                Thread.detachNewThread {
                    let value = work(limit)
                    DiskLooks.shared.end(disk)
                    answer.give(.done(value))
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + left + 0.5) {
                    limit.cancel()
                    answer.give(.tooLong)
                }
            }
        } onCancel: {
            limit.cancel()
            answer.give(.cancelled)
        }
    }

    /// "/Volumes/Games", or "/" for the Mac's own disk: from the path only, so a disk that doesn't answer isn't asked.
    static func disk(of path: String) -> String {
        let parts = path.split(separator: "/")
        return parts.count > 1 && parts[0] == "Volumes" ? "/Volumes/\(parts[1])" : "/"
    }

    static func sorted(_ apis: Set<GraphicsAPI>) -> [GraphicsAPI] {
        let order: [GraphicsAPI] = [.vulkan, .d3d12, .d3d11, .d3d10, .d3d9, .d3d8, .openGL]
        return order.filter(apis.contains)
    }

    // MARK: Names

    private static func stem(_ name: String) -> String {
        (name as NSString).deletingPathExtension.lowercased()
    }

    /// Programs beside a game that are never the game.
    static func isHelper(_ name: String) -> Bool {
        let name = stem(name)
        let parts = ["unins", "redist", "vcredist", "vc_redist", "dxsetup", "dotnet", "crashhandler", "crashreport",
                     "crashsender", "crashpad", "crashdump", "crashclient", "bugreport", "easyanticheat", "beservice",
                     "battleye", "prereq", "touchup", "webhelper", "cefprocess", "subprocess", "updater", "autoupdate",
                     "installer", "dedicatedserver", "shadercompile", "oalinst", "physx"]
        let ends = ["setup", "splash", "config", "configtool", "settings", "service", "helper", "editor", "patcher",
                    "reporter", "cleanup", "benchmarktool", "diagnostics"]
        return parts.contains(where: name.contains) || ends.contains(where: name.hasSuffix)
    }

    /// Names that say "starter": a game isn't judged by one when another program is there.
    static func isStarterName(_ name: String) -> Bool {
        let name = stem(name)
        return name.contains("launcher") || name.hasPrefix("start_protected") || name.contains("bootstrap")
            || name.hasSuffix("starter") || name.hasSuffix("_be")
    }

    /// Names many games use: alone they say nothing about which game it is.
    static func isCommonName(_ name: String) -> Bool {
        let common: Set<String> = ["game", "launcher", "start", "main", "play", "run", "app", "client", "setup", "bootstrap",
                                   "shipping", "game64", "game32", "gamelauncher", "default", "engine", "player", "starter"]
        return common.contains(stem(name))
    }

    private static let skippedFolders: Set<String> = ["support", "tools", "installer_resources", "__installer", "redist",
                                                      "_redist", "redistributables", "_commonredist", "commonredist",
                                                      "directx", "vcredist", "dotnet", "easyanticheat", "battleye"]

    /// Folders games keep their programs in. The game's own folder is above them.
    static let programFolders: Set<String> = ["binaries", "win32", "win64", "wingdk", "x64", "x86", "x64_dx12", "bin", "bin32",
                                              "bin64", "bin_plus", "retail", "shipping"]

    /// The game's folder for a program: above the folders games keep programs in, never a disk, a folder of disks or the
    /// user's own folder.
    /// `asksDisk` false: from the path only.
    static func gameFolder(for program: URL, asksDisk: Bool = true) -> URL {
        var folder = program.deletingLastPathComponent().standardizedFileURL
        var climbed: [String] = []
        for _ in 0..<3 where programFolders.contains(folder.lastPathComponent.lowercased()) {
            let parent = folder.deletingLastPathComponent()
            guard isGameFolder(parent) else { break }
            climbed.append(folder.lastPathComponent.lowercased())
            folder = parent
        }
        // Unreal: <game>/<Project>/Binaries/Win64, with Engine beside <Project>.
        let parent = folder.deletingLastPathComponent()
        if asksDisk, climbed.contains("binaries"), folder.lastPathComponent.lowercased() != "engine", isGameFolder(parent),
           FileManager.default.fileExists(atPath: parent.appendingPathComponent("Engine").path) {
            folder = parent
        }
        return folder
    }

    private static func isGameFolder(_ folder: URL) -> Bool {
        let parts = folder.standardizedFileURL.path.split(separator: "/")
        guard let first = parts.first else { return false }
        if first == "Volumes" { return parts.count > 2 }
        if first == "Users" { return parts.count > 3 }
        return parts.count > 1
    }

    static func isInside(_ url: URL, _ folder: URL) -> Bool {
        let folder = folder.standardizedFileURL.path.lowercased()
        let path = url.standardizedFileURL.path.lowercased()
        return path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }

    // MARK: Looking through the folder

    private struct Walk {
        var finished = true
        var entries = 0
        var programs: [URL] = []
        /// Windows DLLs by folder (lowercased path): name in lowercase → the file.
        var libraries: [String: [String: URL]] = [:]
        var dlssNamed: [URL] = []
        /// Lowercased paths of folders that end in "_data".
        var dataFolders = Set<String>()
        var antiCheat = Set<String>()
    }

    /// The nearest folders first; links are not followed.
    private static func walk(_ root: URL, lookup: GameLookup, limit: LookLimit) -> Walk? {
        var result = Walk()
        var todo: [(path: String, depth: Int, skipped: Bool)] = [(root.path, 0, false)]
        var next = 0
        while next < todo.count {
            let (path, depth, skipped) = todo[next]
            next += 1
            if limit.isOver { result.finished = false; break }
            guard let folder = opendir(path) else {
                if depth == 0 { return nil }
                result.finished = false
                continue
            }
            defer { closedir(folder) }
            while let entry = readdir(folder) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                result.entries += 1
                if result.entries > lookup.limits.entries || (result.entries % 64 == 0 && limit.isOver) {
                    result.finished = false
                    return result
                }
                let lower = name.lowercased()
                let full = path + "/" + name
                var type = Int32(entry.pointee.d_type)
                if type == DT_UNKNOWN {
                    var status = stat()
                    guard lstat(full, &status) == 0 else { continue }
                    let kind = status.st_mode & S_IFMT
                    type = kind == S_IFDIR ? DT_DIR : kind == S_IFREG ? DT_REG : DT_LNK
                }
                if type == DT_DIR {
                    if !lookup.never.isEmpty, lookup.isLaunchers(URL(fileURLWithPath: full)) { continue }
                    if lower == "easyanticheat" { result.antiCheat.insert("Easy Anti-Cheat") }
                    if lower == "battleye" { result.antiCheat.insert("BattlEye") }
                    if lower.hasSuffix("_data") { result.dataFolders.insert(full.lowercased()) }
                    if depth < lookup.limits.depth {
                        todo.append((full, depth + 1, skipped || skippedFolders.contains(lower)))
                    } else {
                        result.finished = false
                    }
                } else if type == DT_REG {
                    if lower.hasSuffix(".exe"), !skipped, depth <= lookup.limits.programDepth {
                        if result.programs.count < lookup.limits.programs {
                            result.programs.append(URL(fileURLWithPath: full))
                        } else {
                            result.finished = false
                        }
                    } else if lower.hasSuffix(".dll") {
                        if depth <= lookup.limits.programDepth { result.libraries[path.lowercased(), default: [:]][lower] = URL(fileURLWithPath: full) }
                        if lower.contains("dlss") { result.dlssNamed.append(URL(fileURLWithPath: full)) }
                    }
                }
            }
        }
        return result
    }

    // MARK: Reading

    private struct Candidate {
        var url: URL
        var details: ExeDetails
        var apis: [GraphicsAPI] = []
        var hints: [GraphicsAPI] = []
        var score = 0
        var reason: GameFacts.Reason = .graphics
        var key: String { url.lastPathComponent.lowercased() }
    }

    private static let apiLibraries: [(String, GraphicsAPI)] = [
        ("vulkan-1.dll", .vulkan), ("d3d12.dll", .d3d12), ("d3d11.dll", .d3d11), ("d3d10.dll", .d3d10),
        ("d3d10_1.dll", .d3d10), ("d3d9.dll", .d3d9), ("d3d8.dll", .d3d8), ("opengl32.dll", .openGL)]

    private static func apis(of imports: Set<String>) -> Set<GraphicsAPI> {
        Set(apiLibraries.filter { imports.contains($0.0) }.map(\.1))
    }

    /// Engines import Direct3D 8, 9 and OpenGL beside a newer Direct3D without drawing with them: not counted then.
    private static func counted(_ apis: Set<GraphicsAPI>) -> [GraphicsAPI] {
        let newer = apis.contains(.d3d11) || apis.contains(.d3d12)
        return sorted(newer ? apis.subtracting([.d3d9, .d3d8, .openGL]) : apis)
    }

    private static func samePath(_ a: URL?, _ b: URL) -> Bool {
        a?.standardizedFileURL.path.lowercased() == b.standardizedFileURL.path.lowercased()
    }

    /// The whole look, on its own thread. Waits for a disk only in system calls.
    static func read(_ lookup: GameLookup, limit: LookLimit) -> GameFacts {
        func allowed(_ url: URL) -> Bool { !lookup.isLaunchers(url) }
        let asked = lookup.program.flatMap { allowed($0) ? $0 : nil }
        let recorded = lookup.recordedProgram.flatMap { allowed($0) ? $0 : nil }
        guard let place = asked ?? recorded else {
            guard let folder = lookup.folder, allowed(folder) else { return GameFacts() }
            return read(in: folder, asked: nil, recorded: nil, lookup: lookup, limit: limit)
        }
        var folder = gameFolder(for: place)
        // A folder the store or launcher records counts when the program is in it.
        if let given = lookup.folder, allowed(given), isInside(place, given) { folder = given }
        return read(in: folder, asked: asked, recorded: recorded, lookup: lookup, limit: limit)
    }

    private static func read(in folder: URL, asked: URL?, recorded: URL?, lookup: GameLookup, limit: LookLimit) -> GameFacts {
        var facts = GameFacts()
        facts.folder = folder.path
        guard let walk = walk(folder, lookup: lookup, limit: limit) else {
            facts.end = limit.isOver ? .partial : .missing
            return facts
        }
        facts.end = walk.finished ? .finished : .partial
        facts.antiCheat = walk.antiCheat.sorted()
        if lookup.parts.contains(.dlss) { readDLSS(&facts, walk: walk, folder: folder, limit: limit) }

        if lookup.parts.isEmpty {
            let games = lookup.known.flatMap { $0.programs.filter { $0.role == .game } }
            let near = walk.programs.filter { file in games.contains { $0.fits(file) } }
                .compactMap { file in ExeDetails.read(file, limit: limit).flatMap { $0.isDLL ? nil : Candidate(url: file, details: $0) } }
            facts.profiles = profiles(near, lookup: lookup)
            if limit.isOver { facts.end = .partial }
            return facts
        }
        var candidates = candidates(walk: walk, asked: asked, recorded: recorded, limit: limit)
        if let asked, !candidates.contains(where: { samePath(asked, $0.url) }) {
            // Not a Windows program as it lies on the disk. Another one isn't taken in its place.
            if !limit.isOver { facts.unreadable = asked.lastPathComponent }
            if limit.isOver { facts.end = .partial }
            if recorded == nil { return facts }
        }
        let picked = pick(&candidates, walk: walk, asked: asked, recorded: recorded, lookup: lookup, limit: limit)
        facts.profiles = profiles(candidates, lookup: lookup)
        if let asked, !picked.contains(where: { samePath(asked, $0.url) }) { facts.starter = asked.lastPathComponent }
        facts.programs = picked.map { candidate in
            GameFacts.Program(path: candidate.url.path, is64Bit: candidate.details.is64Bit,
                              largeAddressAware: candidate.details.largeAddressAware,
                              apis: lookup.parts.contains(.graphics) ? candidate.apis : [],
                              hints: lookup.parts.contains(.graphics) ? candidate.hints : [],
                              protectedCode: lookup.parts.contains(.protection)
                                  && candidate.details.writableCodeBytes >= ExeDetails.protectedCodeBytes,
                              vmProtect: lookup.parts.contains(.protection) && candidate.details.hasVMPSection,
                              reason: candidate.reason)
        }
        if limit.isOver { facts.end = .partial }
        return facts
    }

    private static func readDLSS(_ facts: inout GameFacts, walk: Walk, folder: URL, limit: LookLimit) {
        let base = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        var main = false
        for file in walk.dlssNamed {
            let name = file.lastPathComponent.lowercased()
            let details = ExeDetails.read(file, limit: limit)
            let valid = details?.isDLL == true && details?.machine == .x64
            if name == "nvngx_dlss.dll", valid { main = true }
            if name == "nvngx_dlssg.dll", valid { facts.frameGeneration = true }
            if name == "nvngx_dlssd.dll", valid { facts.rayReconstruction = true }
            facts.dlssFiles.append(file.path.hasPrefix(base) ? String(file.path.dropFirst(base.count)) : file.lastPathComponent)
        }
        facts.dlssFiles.sort()
        if main {
            facts.dlss = .found
        } else if limit.isOver {
            facts.dlss = .notKnown
        } else if !facts.dlssFiles.isEmpty {
            facts.dlss = .clues
        } else {
            facts.dlss = walk.finished ? .notFound : .notKnown
        }
    }

    /// The programs that can be the game, with what their files say.
    private static func candidates(walk: Walk, asked: URL?, recorded: URL?, limit: LookLimit) -> [Candidate] {
        var files: [URL] = []
        for file in [asked, recorded].compactMap({ $0 }) + walk.programs.filter({ !isHelper($0.lastPathComponent) })
        where !files.contains(where: { samePath($0, file) }) { files.append(file) }
        return files.compactMap { file in
            guard let details = ExeDetails.read(file, limit: limit), !details.isDLL, details.machine != .other else { return nil }
            return Candidate(url: file, details: details)
        }
    }

    private static func readGraphics(_ candidate: inout Candidate, walk: Walk, libraries: inout Int, limit: LookLimit) {
        var found = apis(of: candidate.details.imports)
        if candidate.details.exportsD3D12SDK { found.insert(.d3d12) }
        // A DLL of the game that the program imports draws for it (Unity's UnityPlayer.dll, an engine's own).
        let beside = walk.libraries[candidate.url.deletingLastPathComponent().path.lowercased()] ?? [:]
        let notTheGames = ["d3d", "dxgi", "sl.", "nvngx", "steam_api", "libcef", "libegl", "libglesv2", "opengl32", "vulkan",
                           "eossdk", "galaxy", "discord", "openvr", "amd_", "ffx_", "libxess", "gfsdk"]
        for name in candidate.details.imports.sorted() where libraries > 0 && !limit.isOver {
            guard let file = beside[name], !notTheGames.contains(where: name.hasPrefix) else { continue }
            libraries -= 1
            if let details = ExeDetails.read(file, limit: limit) { found.formUnion(apis(of: details.imports)) }
        }
        candidate.apis = counted(found)
    }

    /// The programs that are the game. The strongest clue wins; programs that fit equally well are all taken.
    private static func pick(_ candidates: inout [Candidate], walk: Walk, asked: URL?, recorded: URL?, lookup: GameLookup,
                             limit: LookLimit) -> [Candidate] {
        var libraries = lookup.limits.libraries
        for index in candidates.indices { readGraphics(&candidates[index], walk: walk, libraries: &libraries, limit: limit) }
        let askedIndex = asked.flatMap { asked in candidates.firstIndex { samePath(asked, $0.url) } }

        // Another program of the game was chosen in place of the recorded one, and draws itself: no starter for it.
        let choseAnother = asked.map { asked in !samePath(recorded, asked) && !isStarterName(asked.lastPathComponent) } ?? false
            && askedIndex.map { !candidates[$0].apis.isEmpty } == true
        if let recorded, !choseAnother, let index = candidates.firstIndex(where: { samePath(recorded, $0.url) }) {
            candidates[index].reason = .recorded
            readHints(&candidates[index], lookup: lookup, limit: limit)
            return [candidates[index]]
        }

        func known(_ url: URL, _ role: ProfileProgram.Role) -> Bool {
            lookup.known.contains { $0.programs.contains { $0.role == role && $0.fits(url) } }
        }
        // Unreal's starter has the name of the real program, or of its project, and draws nothing itself.
        let askedKey = askedIndex.map { candidates[$0].key }
        func isUnreal(_ url: URL) -> Bool {
            let parts = url.deletingLastPathComponent().pathComponents.map { $0.lowercased() }
            guard parts.count > 3, let last = parts.last, ["win64", "win32", "wingdk"].contains(last),
                  parts[parts.count - 2] == "binaries", parts[parts.count - 3] != "engine" else { return false }
            let name = url.lastPathComponent.lowercased()
            return name.hasSuffix("-shipping.exe") || name == askedKey || stem(name) == parts[parts.count - 3]
        }
        func isUnity(_ candidate: Candidate) -> Bool {
            let data = candidate.url.deletingPathExtension().path.lowercased() + "_data"
            return candidate.details.imports.contains("unityplayer.dll") && walk.dataFolders.contains(data)
        }
        func usesLauncherLibrary(_ candidate: Candidate) -> Bool {
            candidate.details.imports.contains { name in lookup.gameLibraries.contains(where: name.hasPrefix) }
        }

        let starterAsked = asked.map { known($0, .starter) || (isStarterName($0.lastPathComponent) && !known($0, .game)) } ?? false
        // The program that was asked about is the game when its file says so.
        if let index = askedIndex, !starterAsked {
            let candidate = candidates[index]
            if known(candidate.url, .game) || isUnity(candidate) || !candidate.apis.isEmpty || isUnreal(candidate.url) {
                candidates[index].reason = .chosen
                readHints(&candidates[index], lookup: lookup, limit: limit)
                return [candidates[index]]
            }
        }

        // Names of other programs in the starter, or in the small settings files beside it.
        let others = candidates.filter { !samePath(asked, $0.url) && !isCommonName($0.key) }
        let named = asked.map { namedPrograms(Array(Set(others.map(\.key))), by: $0, limit: limit) } ?? []
        let libraryNames = Set(candidates.filter(usesLauncherLibrary).map(\.key))
        let gameName = Set([folderKey(lookup.folder), folderKey(asked.map { gameFolder(for: $0) })].compactMap { $0 })

        for index in candidates.indices {
            let candidate = candidates[index]
            let isAsked = samePath(asked, candidate.url)
            let besideLibrary = libraryNames.contains(candidate.key)
                && (walk.libraries[candidate.url.deletingLastPathComponent().path.lowercased()] ?? [:]).keys
                    .contains { name in lookup.gameLibraries.contains(where: name.hasPrefix) }
            var score = 0
            var reason: GameFacts.Reason = .graphics
            func add(_ points: Int, _ why: GameFacts.Reason? = nil) {
                if let why, score < points { reason = why }
                score += points
            }
            // A profile's game counts here only with a name that says something, or with its folder.
            if known(candidate.url, .game) && !isCommonName(candidate.key) { add(100, .profile) }
            if isUnity(candidate) { add(60, .unity) }
            if isUnreal(candidate.url) { add(60, .unreal) }
            if usesLauncherLibrary(candidate) || besideLibrary { add(60, .launcherLibrary) }
            // A starter can have the game's name, and names itself.
            if !isAsked, named.contains(candidate.key) { add(30, .namedByStarter) }
            if !candidate.apis.isEmpty { add(30, .graphics) }
            if candidate.details.writableCodeBytes >= ExeDetails.protectedCodeBytes { add(15) }
            if gameName.contains(folderKey(candidate.url.deletingPathExtension()) ?? "") { add(10) }
            if candidate.details.isConsole { add(-30) }
            if known(candidate.url, .starter) || isStarterName(candidate.key) { add(-60) }
            if isAsked && !starterAsked { add(20, .chosen) }
            candidates[index].score = score
            candidates[index].reason = reason
        }
        // Programs without graphics imports can load them while they run: their data may name them.
        let order = candidates.indices.sorted { candidates[$0].score > candidates[$1].score }
        for index in order.prefix(6) where candidates[index].apis.isEmpty {
            readHints(&candidates[index], lookup: lookup, limit: limit)
            if !candidates[index].hints.isEmpty { candidates[index].score += 15 }
        }

        guard let best = candidates.map(\.score).max(), best >= 30 else {
            // Nothing says "game". The chosen program is still the best answer, unless it is only a starter.
            guard let index = askedIndex, !starterAsked else { return [] }
            candidates[index].reason = .chosen
            return [candidates[index]]
        }
        let top = Set(candidates.filter { $0.score >= best - 5 }.map(\.key))
        // Another edition of the winner (the same name in another folder) is the game too, when it is one at all.
        var result = candidates.filter {
            $0.score >= best - 5 || (top.contains($0.key) && $0.score >= 30 && !samePath(asked, $0.url))
        }
        result.sort { ($0.score, $1.url.path) > ($1.score, $0.url.path) }
        for index in result.indices where result[index].hints.isEmpty { readHints(&result[index], lookup: lookup, limit: limit) }
        return Array(result.prefix(4))
    }

    private static func folderKey(_ url: URL?) -> String? {
        guard let name = url?.lastPathComponent.lowercased() else { return nil }
        let key = name.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
        return key.isEmpty ? nil : key
    }

    private static func readHints(_ candidate: inout Candidate, lookup: GameLookup, limit: LookLimit) {
        guard lookup.parts.contains(.graphics), candidate.apis.isEmpty, candidate.hints.isEmpty else { return }
        let found = ExeDetails.texts(apiLibraries.map(\.0), in: candidate.url, wholeFile: false,
                                     bytes: lookup.limits.textBytes, limit: limit) ?? []
        candidate.hints = counted(apis(of: found))
    }

    /// Which of these programs the starter or a small settings file beside it names.
    private static func namedPrograms(_ names: [String], by starter: URL, limit: LookLimit) -> Set<String> {
        guard !names.isEmpty else { return [] }
        var found = ExeDetails.texts(names, in: starter, wholeFile: true, bytes: 8 << 20, limit: limit) ?? []
        let folder = starter.deletingLastPathComponent()
        let kinds: Set<String> = ["ini", "cfg", "json", "xml", "config", "txt"]
        var left = 20
        guard !limit.isOver, let entries = opendir(folder.path) else { return found }
        defer { closedir(entries) }
        while left > 0, !limit.isOver, let entry = readdir(entries) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            guard entry.pointee.d_type == UInt8(DT_REG), kinds.contains((name as NSString).pathExtension.lowercased()) else { continue }
            left -= 1
            found.formUnion(ExeDetails.texts(names, in: folder.appendingPathComponent(name), wholeFile: true,
                                             bytes: 256 << 10, limit: limit) ?? [])
        }
        return found
    }

    /// The profiles one of whose game programs is near. A common name counts only with its folder.
    private static func profiles(_ candidates: [Candidate], lookup: GameLookup) -> [String] {
        lookup.known.filter { entry in
            entry.programs.contains { program in
                program.role == .game && (!isCommonName(program.name) || program.folder != nil)
                    && candidates.contains { program.fits($0.url) }
            }
        }.map(\.profileID)
    }
}

// MARK: Waiting

/// The first answer counts; a late one is dropped.
private final class OnceAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var value: Value?
    private var done = false

    func wait(_ continuation: CheckedContinuation<Value, Never>) {
        lock.lock()
        if let value {
            self.value = nil
            lock.unlock()
            continuation.resume(returning: value)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func give(_ value: Value) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        guard let continuation else {
            self.value = value
            lock.unlock()
            return
        }
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: value)
    }
}

/// The disks a look is reading from: one at a time each, so a disk that doesn't answer holds one thread only.
private final class DiskLooks: @unchecked Sendable {
    static let shared = DiskLooks()
    private let lock = NSLock()
    private var busy = Set<String>()

    func begin(_ disk: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return busy.insert(disk).inserted
    }

    func end(_ disk: String) {
        lock.lock()
        busy.remove(disk)
        lock.unlock()
    }
}
