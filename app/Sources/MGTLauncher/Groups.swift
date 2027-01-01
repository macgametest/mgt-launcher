import Foundation

/// A named set of variables a game turns on with one line, MGT_GROUP_<ID>=1 (launch.py expands it): the Wine's own
/// (lib/wine/mgt-groups.json, they follow the Wine's version) and the user's (Application Support/MGT Launcher/Groups/
/// user-groups.json; a name the Wine's file has is the Wine's). A group never contains another group.
struct VariableGroup: Identifiable, Hashable {
    var id: String
    var title: String
    var description: String
    var variables: [String: String]
    /// Other levels than 1 (`"levels": {"2": {...}}`): their variables over the group's.
    var levels: [String: [String: String]]
    var version: Int
    var user: Bool

    var key: String { GroupStore.prefix + id }
}

/// A game's group line, `<level>;-NAME;+NAME=VALUE`: the level (0, off, false or nothing is off), the group's variables
/// it leaves out, and the ones it gives another value.
struct GroupLine: Equatable {
    var level: String
    var leftOut: [String]
    var changed: [String]

    init(_ value: String) {
        let parts = value.split(separator: ";", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
        level = parts.first ?? "1"
        leftOut = parts.dropFirst().filter { $0.hasPrefix("-") }.map { String($0.dropFirst()) }
        changed = parts.dropFirst().filter { $0.hasPrefix("+") }
    }

    var isOn: Bool { !["", "0", "off", "false"].contains(level.lowercased()) }
    var text: String { ([level] + leftOut.map { "-" + $0 } + changed).joined(separator: ";") }

    /// The value this line gives one of the group's variables instead of the group's own, if any.
    func value(of name: String) -> String? {
        changed.first { $0.hasPrefix("+\(name)=") }.map { String($0.dropFirst(name.count + 2)) }
    }

    /// Gives a variable another value for this game; nil goes back to the group's. A value can't hold ";" (the line's
    /// separator): such a value is refused (false).
    @discardableResult
    mutating func setValue(_ value: String?, of name: String) -> Bool {
        if let value, value.contains(";") { return false }
        changed.removeAll { $0.hasPrefix("+\(name)=") }
        if let value { changed.append("+\(name)=\(value)") }
        return true
    }
}

/// A game's group lines: its own (extraEnvironment) and its profile's. A profile's group is shown and changed like the
/// game's own; a change is kept in the game's own line, which wins over the profile's, and the profile file is never
/// touched. A change that brings a profile's group back to the profile's line removes the game's own line.
@MainActor
extension Game {
    /// The profile's group lines for this game's graphics, in the profile's order (the value is the line: "1" on, "0" off).
    var profileGroups: [ProfileVariable] {
        let driver = resolvedDriver.profileRuleName
        return (GameLibrary.shared.profile(for: self)?.environment ?? []).filter {
            $0.name.hasPrefix(GroupStore.prefix) && ($0.whenDriver == nil || $0.whenDriver == driver)
        }
    }

    func isProfileGroup(_ key: String) -> Bool { profileGroups.contains { $0.name == key } }

    /// The line a group has for this game: its own, else the profile's (off when turned off in an older build); nil
    /// when the game has no such group.
    func groupLine(_ key: String) -> String? {
        if let own = extraEnvironment[key] { return own }
        guard let line = profileGroups.first(where: { $0.name == key }) else { return nil }
        return profileVariablesOff.contains(key) ? "0" : line.value
    }

    /// Whether the group is on for this game.
    func groupIsOn(_ key: String) -> Bool { groupLine(key).map { GroupLine($0).isOn } ?? false }

    /// Sets a group's line for this game; nil removes the game's own (a profile's group then follows the profile again).
    mutating func setGroupLine(_ key: String, _ text: String?) {
        profileVariablesOff.removeAll { $0 == key }
        if let text, profileGroups.first(where: { $0.name == key }).map({ GroupLine($0.value).text != GroupLine(text).text }) ?? true {
            extraEnvironment[key] = text
        } else {
            extraEnvironment.removeValue(forKey: key)
        }
    }

    /// The game's group keys: the profile's first, in its order, then its own.
    var groupKeys: [String] {
        let profile = profileGroups.map(\.name)
        return profile + extraEnvironment.keys.filter { $0.hasPrefix(GroupStore.prefix) && !profile.contains($0) }.sorted()
    }
}

@MainActor
final class GroupStore: ObservableObject {
    static let shared = GroupStore()
    static let prefix = "MGT_GROUP_"

    @Published private(set) var userGroups: [VariableGroup] = []
    private var shippedCache: [String: (Date, [VariableGroup])] = [:]

    static var userFile: URL { Paths.groups.appendingPathComponent("user-groups.json") }

    private init() { reloadUser() }

    // MARK: Reading

    private static func parse(_ groups: [String: Any], user: Bool) -> [VariableGroup] {
        groups.compactMap { id, value in
            guard let entry = value as? [String: Any] else { return nil }
            let variables = (entry["variables"] as? [String: Any] ?? [:]).mapValues { "\($0)" }
                .filter { !$0.key.hasPrefix(prefix) }
            var levels: [String: [String: String]] = [:]
            for (level, content) in entry["levels"] as? [String: Any] ?? [:] {
                levels[level] = (content as? [String: Any] ?? [:]).mapValues { "\($0)" }
            }
            return VariableGroup(id: id, title: entry["title"] as? String ?? id.replacingOccurrences(of: "_", with: " ").capitalized,
                                 description: entry["description"] as? String ?? "", variables: variables, levels: levels,
                                 version: entry["version"] as? Int ?? 1, user: user)
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private static func readFile(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    func reloadUser() {
        userGroups = Self.parse(Self.readFile(Self.userFile)?["groups"] as? [String: Any] ?? [:], user: true)
    }

    /// A Wine's own groups (read again when its file changes).
    func shipped(in wineRoot: URL) -> [VariableGroup] {
        let file = wineRoot.appendingPathComponent("lib/wine/mgt-groups.json")
        let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if let cached = shippedCache[file.path], cached.0 == date { return cached.1 }
        let groups = Self.parse(Self.readFile(file)?["groups"] as? [String: Any] ?? [:], user: false)
        shippedCache[file.path] = (date, groups)
        return groups
    }

    /// The Wine a game runs on, whose groups its lines name (as the game window's Wine (debug) row works it out).
    static func wineRoot(for game: Game) -> URL {
        if let chosen = game.debugWine, let root = WineRuntimes.root(chosen) { return root }
        if let fixed = WineRuntimes.fixedRoot(for: game) { return fixed }
        return WineRuntimes.root(forPrefix: game.prefixURL)
    }

    /// The groups a game can use: its Wine's, then the user's whose names the Wine's file doesn't have.
    func groups(for game: Game) -> [VariableGroup] {
        let own = shipped(in: Self.wineRoot(for: game))
        return own + userGroups.filter { user in !own.contains { $0.id == user.id } }
    }

    /// Every group there is (each Wine's, the newest version of a name, then the user's), for the Groups window.
    var allGroups: [VariableGroup] {
        var byID: [String: VariableGroup] = [:]
        for runtime in WineRuntimes.all() {
            for group in shipped(in: runtime.root) where (byID[group.id]?.version ?? 0) < group.version { byID[group.id] = group }
        }
        let shipped = byID.values.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return shipped + userGroups.filter { byID[$0.id] == nil }
    }

    func group(_ id: String, for game: Game) -> VariableGroup? { groups(for: game).first { $0.id == id } }

    /// Games whose variables name the group and have it on.
    func gamesUsing(_ id: String) -> [Game] {
        GameLibrary.shared.games.filter { game in
            game.groupIsOn(Self.prefix + id)
        }
    }

    // MARK: The user's groups

    /// The id a new group gets from its title: letters and digits in upper case, words joined with _, never a name
    /// that exists (FORZA_HORIZON_6, then FORZA_HORIZON_6_2).
    func newID(for title: String) -> String {
        let words = title.uppercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : " " }
        var base = String(words).split(separator: " ").joined(separator: "_")
        if base.isEmpty { base = "GROUP" }
        let taken = Set(allGroups.map(\.id))
        var id = base, number = 2
        while taken.contains(id) { id = "\(base)_\(number)"; number += 1 }
        return id
    }

    /// Saves one of the user's groups (its other fields in the file, like "games", are kept). Group names inside a
    /// group are dropped: a group never contains another one.
    func saveUser(_ group: VariableGroup) {
        var file = Self.readFile(Self.userFile) ?? [:]
        var groups = file["groups"] as? [String: Any] ?? [:]
        var entry = groups[group.id] as? [String: Any] ?? [:]
        entry["title"] = group.title
        entry["description"] = group.description
        entry["variables"] = group.variables.filter { !$0.key.hasPrefix(Self.prefix) }
        entry["version"] = max(group.version, 1)
        groups[group.id] = entry
        file["groups"] = groups
        write(file)
    }

    /// Deletes one of the user's groups. Games that have it on keep its variables as their own single variables
    /// (those they did not leave out), so nothing they ran with is lost.
    func deleteUser(_ id: String) {
        guard let group = userGroups.first(where: { $0.id == id }) else { return }
        for var game in GameLibrary.shared.games where game.extraEnvironment[group.key] != nil {
            let line = GroupLine(game.extraEnvironment[group.key] ?? "")
            game.extraEnvironment.removeValue(forKey: group.key)
            if line.isOn {
                for (name, value) in group.variables where !line.leftOut.contains(name) && game.extraEnvironment[name] == nil {
                    game.extraEnvironment[name] = value
                }
            }
            GameLibrary.shared.save(game)
        }
        var file = Self.readFile(Self.userFile) ?? [:]
        var groups = file["groups"] as? [String: Any] ?? [:]
        groups.removeValue(forKey: id)
        file["groups"] = groups
        write(file)
    }

    private func write(_ file: [String: Any]) {
        try? FileManager.default.createDirectory(at: Self.userFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: file, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            try? DataFolderPath.write(data, to: Self.userFile)
        }
        reloadUser()
    }
}
