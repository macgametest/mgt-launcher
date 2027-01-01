import AppKit

/// Library.json in the MGT Launcher folder: the games under All, exactly as the library shows them, with where each
/// one is and which file holds its definition. Written by the app at start and whenever the library changes (one
/// write path: GameLibrary's published list), never read back by the app. For people and agents who need the list
/// without putting it together from Profiles/Custom, Profiles/Overrides, checked.json and the app's own profiles.
@MainActor
enum LibraryRecord {
    static var url: URL { Paths.libraryFile("Library.json") }

    struct Entry: Codable {
        var id: String
        var name: String
        /// "shipped" (a profile inside the app) or "custom" (added by the user).
        var kind: String
        var store: String?
        var storeID: String?
        var exe: String
        var installFolder: String?
        var installed: Bool
        var wineSetup: String
        /// The files that hold the definition, relative to the MGT Launcher folder, or inside the app ("app:").
        var definition: [String]
        var problems: [String]?
    }

    struct Document: Codable {
        var note = "Written by MGT Launcher (never read back): the games under All, in the library's order."
        var written: Date
        var app: String
        var count: Int
        /// Drive (/Volumes/<name>, or "This Mac") -> number of games on it.
        var drives: [String: Int]
        var problems: Int
        var games: [Entry]
    }

    /// The list as it is now. Only names and paths are compared: no game file is opened (a sleeping drive is never
    /// woken; Check Games looks at the files).
    static func document(_ library: GameLibrary) -> Document {
        let mounted = Set((FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? []).map(\.path))
        let epic = registrations(Paths.legendaryConfig.appendingPathComponent("installed.json"), path: "install_path")
        let amazon = amazonRegistrations()
        var drives: [String: Int] = [:]
        var problemCount = 0
        let entries = library.games.map { game -> Entry in
            let bundled = library.isBundled(game.id)
            let profile = library.profile(for: game)
            var definition: [String] = []
            if bundled {
                definition.append("app: Contents/Resources/Profiles/\(game.id).json")
                if FileManager.default.fileExists(atPath: Paths.profileOverrides.appendingPathComponent("\(game.id).json").path) {
                    definition.append("Library/Profiles/Overrides/\(game.id).json")
                }
            } else {
                definition.append("Library/Profiles/Custom/\(game.id).json")
            }
            let store = game.source.store
            let storeID: String? = {
                switch game.source {
                case .epic: return game.epicAppName ?? profile?.stores.first { $0.store == .epic }?.id
                case .amazon: return game.amazonID ?? profile?.stores.first { $0.store == .amazon }?.id
                case .gog: return game.gogID ?? profile?.stores.first { $0.store == .gog }?.id
                case .xbox: return game.xboxID
                default: return nil
                }
            }()
            var problems: [String] = []
            let exe = game.exePath
            if !exe.isEmpty {
                let drive = volume(of: exe)
                drives[drive ?? "This Mac", default: 0] += 1
                if let drive, !mounted.contains(drive) { problems.append("\(drive) is not connected") }
                let names = (profile?.exeNames ?? []) + (profile?.renderers ?? []).compactMap(\.exe)
                let file = (exe as NSString).lastPathComponent
                if !names.isEmpty, !names.contains(where: { $0.caseInsensitiveCompare(file) == .orderedSame }) {
                    problems.append("The .exe is \(file); this game's is \(names.joined(separator: " or "))")
                }
                if let folder = InstallFolderRecord.old(folder: game.installFolder, exe: exe) {
                    problems.append("The saved install folder is an old one: \(folder). The game is at \((exe as NSString).deletingLastPathComponent)")
                }
                if let storeID {
                    let registered = game.source == .epic ? epic[storeID] : game.source == .amazon ? amazon[storeID] : nil
                    if let registered, !exe.hasPrefix(registered.hasSuffix("/") ? registered : registered + "/") {
                        problems.append("\(store?.short ?? "The store") has it registered at \(registered)")
                    }
                }
            }
            problemCount += problems.isEmpty ? 0 : 1
            return Entry(id: game.id, name: game.name, kind: bundled ? "shipped" : "custom", store: store?.short,
                         storeID: storeID, exe: exe, installFolder: game.installFolder, installed: !exe.isEmpty,
                         wineSetup: game.setupName, definition: definition, problems: problems.isEmpty ? nil : problems)
        }
        return Document(written: Date(), app: WineSetupArchive.appVersion, count: entries.count, drives: drives,
                        problems: problemCount, games: entries)
    }

    /// The games with something that doesn't add up (Check Games lists them).
    static func problems(_ library: GameLibrary) -> [(id: String, name: String, problems: [String])] {
        document(library).games.compactMap { entry in entry.problems.map { (entry.id, entry.name, $0) } }
    }

    private static var pending: DispatchWorkItem?

    /// Writes the list a moment after the last change (several changes in a row write once).
    static func scheduleWrite(_ library: GameLibrary) {
        pending?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { write(library) } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    static func write(_ library: GameLibrary) {
        let document = document(library)
        let target = url
        DispatchQueue.global(qos: .utility).async {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(savedForm(document)) { try? DataFolderPath.write(data, to: target) }
        }
    }

    /// The paths of games inside the data folder relative to it, as saved (the data folder is movable).
    nonisolated private static func savedForm(_ document: Document) -> Document {
        var saved = document
        saved.games = document.games.map { entry in
            var entry = entry
            entry.exe = DataFolderPath.stored(entry.exe)
            entry.installFolder = entry.installFolder.map { DataFolderPath.stored($0) }
            return entry
        }
        return saved
    }

    /// "/Volumes/Games" for a path on that drive, nil for the Mac's own disk.
    static func volume(of path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return parts.count > 1 && parts[0] == "Volumes" ? "/Volumes/\(parts[1])" : nil
    }

    /// Store id -> folder, from a store tool's installed.json ({"<id>": {"<path key>": "..."}}).
    private static func registrations(_ file: URL, path key: String) -> [String: String] {
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return [:] }
        return object.compactMapValues { $0[key] as? String }
    }

    /// nile's installed.json: [{"id": "...", "path": "..."}].
    private static func amazonRegistrations() -> [String: String] {
        let file = Paths.nileConfig.appendingPathComponent("nile/installed.json")
        guard let data = try? Data(contentsOf: file),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [:] }
        var result: [String: String] = [:]
        for item in list { if let id = item["id"] as? String, let path = item["path"] as? String { result[id] = path } }
        return result
    }

    /// View > Show Library File: selects Library.json in Finder (written first, so it is current).
    static func reveal() {
        let library = GameLibrary.shared
        let document = document(library)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(savedForm(document)) { try? DataFolderPath.write(data, to: url) }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// More > Show Game Definition in Finder: the user's file for the game (Custom or Overrides), else the app's profile.
    static func revealDefinition(_ id: String) {
        let library = GameLibrary.shared
        let custom = Paths.customProfiles.appendingPathComponent("\(id).json")
        let override = Paths.profileOverrides.appendingPathComponent("\(id).json")
        let shipped = Paths.resources.appendingPathComponent("Profiles/\(id).json")
        let file = library.isBundled(id)
            ? (FileManager.default.fileExists(atPath: override.path) ? override : shipped)
            : custom
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }
}
