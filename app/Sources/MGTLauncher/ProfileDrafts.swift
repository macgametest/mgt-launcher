import Foundation

/// Save as Profile (debug builds): a game's settings written as a whole profile to Library/Profiles/Local/<profile id>.json:
/// the last one saved there, else the one in use, else a new one, with the changes of the window (ProfileEdit). It counts at once on this Mac (ProfileStore), over the app's own. The app never writes its bundled
/// profiles (they are inside the signed app); a maintainer takes it into the project with app/scripts/profiles.py take.
/// One profile per game: each graphics choice is an option of it (ProfileOption), with its own result line
/// (testedResults) and its own variables (whenDriver); the game's status follows its default graphics.
/// (Library/Profiles/Drafts holds drafts of earlier builds; they never count.)
enum ProfileDrafts {
    static var folder: URL { Paths.localProfiles }

    static func file(_ id: String) -> URL { folder.appendingPathComponent("\(id).json") }

    /// The profile the draft is for: the game's bundled profile, else a new id made of its name.
    static func profileID(for game: Game, profile: BundledProfile?) -> String {
        if let profile { return profile.id }
        let slug = game.name.lowercased().unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-")
        return slug.isEmpty ? game.id : slug
    }

    static func read(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func draft(_ id: String) -> [String: Any]? { read(file(id)) }

    /// The profile in use as it is written, every field kept (also those the app doesn't read): the pack's, else the app's.
    @MainActor static func bundledFile(_ id: String) -> [String: Any]? {
        if GameLibrary.shared.profileOrigins[id] == .pack,
           let own = (read(Paths.onlineProfiles)?["profiles"] as? [[String: Any]])?.first(where: { $0["id"] as? String == id }) { return own }
        let profiles = Paths.resources.appendingPathComponent("Profiles", isDirectory: true)
        return read(profiles.appendingPathComponent("\(id).json")) ?? read(profiles.appendingPathComponent("debug/\(id).json"))
    }

    /// This Mac's own profile's results by graphics id (DriverChoice raw values), for the game window's Graphics drivers list.
    static func results(_ id: String) -> [String: String] {
        var out: [String: String] = [:]
        for entry in draft(id)?["testedResults"] as? [[String: Any]] ?? [] {
            if let backend = entry["backend"] as? String, let result = entry["result"] as? String { out[backend] = result }
        }
        return out
    }

    /// A new profile, from what the game's record knows (its store ids came from the store, its program is the one
    /// installed); nothing guessed.
    static func newProfile(_ game: Game, id: String) -> [String: Any] {
        var stores: [[String: Any]] = []
        if let gog = game.gogID, !gog.isEmpty { stores.append(["store": Store.gog.rawValue, "id": gog]) }
        if let epic = game.epicAppName, !epic.isEmpty { stores.append(["store": Store.epic.rawValue, "id": epic]) }
        if let amazon = game.amazonID, !amazon.isEmpty { stores.append(["store": Store.amazon.rawValue, "id": amazon]) }
        if let xbox = game.xboxID, !xbox.isEmpty { stores.append(["store": Store.xbox.rawValue, "id": xbox]) }
        let exe = game.exeURL?.lastPathComponent
        return ["id": id, "name": game.name, "order": 1000, "stores": stores, "exeNames": exe.map { [$0] } ?? [],
                "defaultDriver": "", "displayMode": game.displayMode.rawValue, "launchArguments": "", "extras": [],
                "saveHints": [], "status": ProfileStatus.untested.rawValue, "note": "", "checkedByDefault": false]
    }

    /// Where the game's program is, when the profile doesn't say it: its place in the game's folder, its name and the
    /// folder's name (ProfileMatcher).
    @MainActor static func addPlace(of game: Game, to profile: inout [String: Any]) {
        guard let exe = game.exeURL, !game.startsByLauncherLink else { return }
        var names = profile["exeNames"] as? [String] ?? []
        if !names.contains(where: { $0.lowercased() == exe.lastPathComponent.lowercased() }) { names.append(exe.lastPathComponent) }
        profile["exeNames"] = names
        guard names.first?.lowercased() == exe.lastPathComponent.lowercased() else { return }
        let given = game.installFolder.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        let folder = given.flatMap { GameAnalyzer.isInside(exe, $0) ? $0.standardizedFileURL : nil } ?? GameAnalyzer.gameFolder(for: exe)
        if profile["mainProgram"] == nil {
            let parts = exe.standardizedFileURL.pathComponents.dropFirst(folder.standardizedFileURL.pathComponents.count)
            profile["mainProgram"] = parts.isEmpty ? exe.lastPathComponent : parts.joined(separator: "/")
        }
        var folders = profile["folderNames"] as? [String] ?? []
        let name = folder.lastPathComponent
        if !GameAnalyzer.isCommonName(name), !folders.contains(where: { Stores.key($0) == Stores.key(name) }) { folders.append(name) }
        if !folders.isEmpty { profile["folderNames"] = folders }
    }

    /// The game's number in its store, when the profile has none for it, and the developers' name in its files
    /// (GameFolderLook.projectName): with them every store's copy is found.
    @MainActor static func addStore(of game: Game, project: String?, to profile: inout [String: Any]) {
        var stores = profile["stores"] as? [[String: Any]] ?? []
        for store in Store.allCases {
            guard let id = game.storeID(store), !id.isEmpty, !stores.contains(where: { $0["store"] as? String == store.rawValue }) else { continue }
            stores.append(["store": store.rawValue, "id": id])
        }
        profile["stores"] = stores
        guard let project, !GameAnalyzer.isCommonName(project) else { return }
        var projects = profile["projectNames"] as? [String] ?? []
        if !projects.contains(where: { Stores.key($0) == Stores.key(project) }) { projects.append(project) }
        profile["projectNames"] = projects
    }

    /// The settings that go with one graphics choice (ProfileOption's fields).
    static let optionFields = ["translator", "windowsPC", "windowsVersion", "machineName", "nvidiaDLSS", "launchArguments"]

    /// Writes `values` (optionFields; a missing one is none) for the graphics `driver`. The profile's own fields are its
    /// recommended option's; every other graphics choice is an option that says all of them.
    static func put(_ values: [String: Any], driver: String, asDefault: Bool, in profile: inout [String: Any]) {
        let old = profile["defaultDriver"] as? String ?? ""
        var options = profile["options"] as? [[String: Any]] ?? []
        func full(_ driver: String, _ values: [String: Any], over option: [String: Any]?) -> [String: Any] {
            var option = option ?? [:]
            option["id"] = option["id"] ?? driver
            option["driver"] = driver
            for field in optionFields { option[field] = values[field] ?? (field == "nvidiaDLSS" ? false as Any : "" as Any) }
            return option
        }
        let isDefault = old.isEmpty || old == driver || asDefault
        if isDefault, !old.isEmpty, old != driver {
            // The recommended one until now becomes an option of its own, with the values the profile had.
            var before: [String: Any] = [:]
            let first = options.first { $0["driver"] as? String == old }
            for field in optionFields { before[field] = first?[field] ?? profile[field] }
            options.removeAll { $0["id"] as? String == first?["id"] as? String }
            options.insert(full(old, before, over: first), at: 0)
        }
        if isDefault {
            for field in optionFields { profile[field] = values[field] }
            if profile["launchArguments"] == nil { profile["launchArguments"] = "" }
            profile["defaultDriver"] = driver
            guard !options.isEmpty else { return }
            var own = options.first { $0["driver"] as? String == driver } ?? ["id": driver]
            options.removeAll { $0["id"] as? String == own["id"] as? String }
            for field in optionFields { own.removeValue(forKey: field) }
            own["driver"] = driver
            options.insert(own, at: 0)
        } else {
            if options.isEmpty { options = [["id": old, "driver": old]] }
            if let index = options.firstIndex(where: { $0["driver"] as? String == driver }) {
                options[index] = full(driver, values, over: options[index])
            } else {
                options.append(full(driver, values, over: nil))
            }
        }
        profile["options"] = options
    }

    static func write(_ profile: [String: Any], id: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: profile, options: [.prettyPrinted, .sortedKeys])
        try (data + Data("\n".utf8)).write(to: file(id), options: .atomic)
    }

    // MARK: The version before

    /// The one before the last save, one for each profile. `noneBefore`: there was no profile of this Mac's own.
    private static func before(_ id: String) -> URL { folder.appendingPathComponent("Before/\(id).json") }
    private static let noneBefore = "noneBefore"

    static func hasBefore(_ id: String) -> Bool { FileManager.default.fileExists(atPath: before(id).path) }

    /// Writes the profile; what was there stays as the version before.
    static func save(_ profile: [String: Any], id: String) throws {
        let now = draft(id) ?? [noneBefore: true]
        try keep(now, for: id)
        try write(profile, id: id)
    }

    /// Changes places with the version before, so going back a second time undoes it.
    static func goBack(_ id: String) throws {
        guard let old = read(before(id)) else { return }
        let now = draft(id) ?? [noneBefore: true]
        if old[noneBefore] != nil { try FileManager.default.removeItem(at: file(id)) } else { try write(old, id: id) }
        try keep(now, for: id)
    }

    private static func keep(_ profile: [String: Any], for id: String) throws {
        try FileManager.default.createDirectory(at: before(id).deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: profile, options: [.prettyPrinted, .sortedKeys]).write(to: before(id), options: .atomic)
    }

    /// A name for a new profile that no other has.
    @MainActor static func newID(for name: String) -> String {
        var game = Game(); game.name = name
        let base = profileID(for: game, profile: nil)
        var id = base, number = 2
        while GameLibrary.shared.bundledProfile(id: id) != nil || draft(id) != nil || bundledFile(id) != nil { id = "\(base)-\(number)"; number += 1 }
        return id
    }

    /// A variable name that looks like a diagnosis switch (left on after a hunt, it should not become a profile's).
    static func looksLikeDiagnosis(_ name: String) -> Bool {
        let upper = name.uppercased()
        return ["LOG", "TRACE", "DEBUG", "DIAG", "HUD", "DUMP", "VALIDATION", "CAPTURE"].contains { upper.contains($0) }
    }
}
