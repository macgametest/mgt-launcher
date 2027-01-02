import Foundation

// MARK: The profile a played game keeps

/// A game that was played keeps the profile it last ran with when an update brings other settings for it, until the user
/// takes them; then the one before stays here, for one step back. One file per game: Library/Profiles/Kept/<game id>.json.
struct KeptProfile: Codable, Equatable {
    var profile: BundledProfile
    /// true: the game runs with this one. false: it took the new settings, and can go back to this one.
    var inUse: Bool

    static func file(_ gameID: String) -> URL { Paths.keptProfiles.appendingPathComponent("\(gameID).json") }

    static func all() -> [String: KeptProfile] {
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.keptProfiles, includingPropertiesForKeys: nil)) ?? []
        return Dictionary(files.filter { $0.pathExtension == "json" }.compactMap { file in
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(KeptProfile.self, from: $0) }
                .map { (file.deletingPathExtension().lastPathComponent, $0) }
        }) { first, _ in first }
    }

    func write(_ gameID: String) throws {
        try FileManager.default.createDirectory(at: Paths.keptProfiles, withIntermediateDirectories: true)
        try JSONEncoder.pretty.encode(self).write(to: Self.file(gameID), options: .atomic)
    }

    static func remove(_ gameID: String) { try? FileManager.default.removeItem(at: file(gameID)) }
}

extension BundledProfile {
    /// What a profile holds beside the settings a game runs with: texts, results, and what finds the game. Any other field
    /// counts as a setting, so one added later is never changed for a played game without asking.
    static let notSettings: Set<String> = [
        "id", "name", "order", "titles", "sharedTitles", "projectNames", "searchNames", "stores", "launcherGames", "folderNames", "mainProgram",
        "exeNames", "programs", "clearPrograms", "argPresets", "displayModeNote", "options", "betterWith", "extras", "saveHints", "status", "note",
        "shortNote", "checkedByDefault", "antiCheat", "testedResults", "communitySummary", "added", "updated", "broken", "demanding", "fix", "why",
    ]

    /// The record as JSON values, as ProfileEdit compares them.
    var fields: [String: Any] {
        (try? JSONEncoder().encode(self)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    /// `game` runs the same with this profile and with `other`: with its graphics, and its store's copy.
    @MainActor func runsTheSame(as other: BundledProfile, for game: Game) -> Bool {
        func settings(_ profile: BundledProfile) -> [String: Any] {
            var own = profile.forGame(game)
            own.environment = (own.environment ?? []).filter { $0.whenStore == nil || $0.whenStore == game.source.store?.rawValue }.sorted { $0.name < $1.name }
            var fields = own.fields.filter { !Self.notSettings.contains($0.key) }
            if game.driver != .automatic { fields["defaultDriver"] = nil }   // the user's own choice
            return fields
        }
        return ProfileEdit.same(settings(self), settings(other))
    }
}

// MARK: What an update brings

/// Newer game profiles against those in use.
struct ProfilePlan {
    struct Item: Identifiable, Codable, Equatable {
        var id: String
        var name: String
        /// What is different, in plain words; empty for a new one.
        var changes: [String] = []
    }
    /// A played game that would run with other settings.
    struct Played: Identifiable, Equatable {
        var id: String
        var name: String
        var changes: [String]
    }
    var number: Int
    var made: String?
    var added: [Item] = []
    var updated: [Item] = []
    var gone: [Item] = []
    /// Profiles that are not used, each with the reason.
    var leftOut: [String] = []
    var played: [Played] = []

    var isEmpty: Bool { added.isEmpty && updated.isEmpty && gone.isEmpty }

    /// "3 new, 2 changed"
    var counts: String {
        [(added.count, "new"), (updated.count, "changed"), (gone.count, "withdrawn")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
    }

    @MainActor init(_ content: ProfilePack.Content, library: GameLibrary) {
        (number, made) = (content.number, content.made)
        let loaded = ProfileStore.load(pack: content.data)
        leftOut = loaded.problems
        let now = Dictionary(library.bundled.map { ($0.id, $0) }) { first, _ in first }
        let new = loaded.profiles.filter(GameLibrary.isForThisApp)
        for profile in new {
            guard let old = now[profile.id] else { added.append(Item(id: profile.id, name: profile.name)); continue }
            let words = Self.words(old, profile)
            if !words.isEmpty { updated.append(Item(id: profile.id, name: profile.name, changes: words)) }
        }
        let ids = Set(new.map(\.id))
        gone = library.bundled.filter { !ids.contains($0.id) }.map { Item(id: $0.id, name: $0.name) }
        let after = Dictionary(new.map { ($0.id, $0) }) { first, _ in first }
        for game in library.games where game.lastPlayed != nil {
            guard let id = library.profileID(of: game), let old = library.record(id, for: game.id), let next = after[id],
                  !old.runsTheSame(as: next, for: game) else { continue }
            // One that keeps its settings already is asked about again only when there are others than last time.
            if library.kept[game.id]?.inUse == true, let last = now[id], last.runsTheSame(as: next, for: game) { continue }
            played.append(Played(id: game.id, name: game.name, changes: Self.words(old, next, settingsOnly: true)))
        }
        // The user's own games first.
        let mine = Set(library.games.compactMap { library.profileID(of: $0) })
        func sorted(_ items: [Item]) -> [Item] {
            items.sorted { a, b in
                mine.contains(a.id) != mine.contains(b.id) ? mine.contains(a.id) : a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        (added, updated, gone) = (sorted(added), sorted(updated), sorted(gone))
    }

    /// What is different for a player. Texts, test results and what finds the game are named, not quoted.
    @MainActor static func words(_ old: BundledProfile, _ new: BundledProfile, settingsOnly: Bool = false) -> [String] {
        let a = old.fields, b = new.fields
        let shown: Set<String> = ["status", "broken", "options"]
        func kept(_ fields: [String: Any]) -> [String: Any] { fields.filter { !BundledProfile.notSettings.contains($0.key) || shown.contains($0.key) } }
        var words = ProfileEdit.changes(from: kept(a), to: kept(b)).map { change in
            change.kind == .changed ? change.text : "\(change.kind.rawValue): \(change.text)"
        }
        if settingsOnly { return words }
        func differs(_ keys: [String]) -> Bool { keys.contains { !ProfileEdit.same(["": a[$0] ?? NSNull()], ["": b[$0] ?? NSNull()]) } }
        if differs(["note", "shortNote", "testedResults", "fix", "why", "communitySummary", "demanding", "displayModeNote", "antiCheat", "betterWith"]) {
            words.append("Notes and test results")
        }
        if differs(["name", "titles", "sharedTitles", "projectNames", "searchNames", "stores", "launcherGames", "folderNames", "mainProgram", "exeNames",
                    "programs", "clearPrograms"]) {
            words.append("How the game is found")
        }
        if differs(["argPresets", "extras", "saveHints"]) { words.append("Ready-made arguments or save folders") }
        return words
    }
}

/// What the last update did, kept to be read again.
struct ProfileUpdateSummary: Codable, Equatable {
    var number: Int
    var made: String?
    var date: Date
    var added: [ProfilePlan.Item]
    var updated: [ProfilePlan.Item]
    var gone: [ProfilePlan.Item]
    var leftOut: [String]
}

// MARK: Looking and updating

/// Newer game profiles from the internet: the app looks once a day when the user allowed it, or when asked, and recommends
/// them. Nothing is used before the user presses Update.
@MainActor
final class ProfileUpdates: ObservableObject {
    static let shared = ProfileUpdates()
    static let windowID = "game-profiles"

    /// What could be taken now.
    @Published private(set) var plan: ProfilePlan?
    @Published private(set) var looking = false
    /// The answer to the user's last look ("Up to date.").
    @Published private(set) var answer: String?
    @Published private(set) var summary: ProfileUpdateSummary?
    /// Played games that take their new settings with the update (ids).
    @Published var ticked: Set<String> = []
    /// Settings/Game Profiles.json, in the data folder.
    private struct Kept: Codable, Equatable {
        /// Whether the app may look by itself; nil: not asked yet.
        var daily: Bool?
        var lastLook: Date?
        /// "Later": the line in the library is away until then.
        var later: Date?
    }
    private static var keptFile: URL { Paths.settingsFile("Game Profiles.json") }
    @Published private var state = (try? Data(contentsOf: keptFile)).flatMap { try? JSONDecoder.iso.decode(Kept.self, from: $0) } ?? Kept() {
        didSet {
            guard state != oldValue, let data = try? JSONEncoder.pretty.encode(state) else { return }
            try? data.write(to: Self.keptFile, options: .atomic)
        }
    }
    var daily: Bool? { state.daily }

    private static let day: TimeInterval = 86_400
    private let library: GameLibrary

    #if DEBUG
    /// Tests: as if the last look was long ago.
    func forgetLastLook() { state.lastLook = nil }
    #endif

    private init() {
        library = .shared
        summary = (try? Data(contentsOf: Paths.lastProfileUpdate)).flatMap { try? JSONDecoder.iso.decode(ProfileUpdateSummary.self, from: $0) }
        readOffered()
    }

    /// The line in the library.
    var recommends: Bool { plan != nil && (state.later ?? .distantPast) < Date() }

    /// The one question at the first start. Test runs and debug pictures don't show it unless they are about it.
    var asksForDaily: Bool {
        guard daily == nil, !AutoRun.isActive else { return false }
        let environment = ProcessInfo.processInfo.environment
        return (environment["MGT_SNAPSHOT"] ?? "").isEmpty || (environment["MGT_SNAPSHOT_OPEN"] ?? "").contains("game-profiles")
    }

    /// The number of the profiles in use.
    var number: Int { max(library.profilesNumber, ProfileStore.shippedNumber(ProfileStore.shipped)) }

    func setDaily(_ on: Bool) {
        state.daily = on
        if on { lookIfDue() }
    }

    func later() { state.later = Date().addingTimeInterval(Self.day) }

    /// At start, and every hour while the app is open: once a day, quietly. An answer that is no news is not shown.
    func lookIfDue() {
        guard daily == true, !looking, Date().timeIntervalSince(state.lastLook ?? .distantPast) > Self.day else { return }
        Task { await look(asked: false) }
    }

    func look() { Task { await look(asked: true) } }

    func look(asked: Bool) async {
        guard !looking else { return }
        looking = true
        if asked { answer = nil }
        defer { looking = false }
        do {
            let (file, content) = try await ProfilePack.download()
            state.lastLook = Date()
            offer(file, content)
            if asked { answer = plan == nil ? "Up to date." : nil }
        } catch {
            let problem = error as? ProfilePack.Problem ?? .offline
            // Without internet it is tried again at the next start or hour; a file that is no good, the next day.
            if problem != .offline { state.lastLook = Date() }
            if asked { answer = problem == .noneOnline ? "Up to date. \(problem.text)" : problem.text }
            else if problem != .offline, problem != .noneOnline { Engine.shared.report("Game profiles: \(problem.text)") }
        }
    }

    /// Keeps a newer pack for the user's yes. One that is not newer than what is in use is not offered.
    private func offer(_ file: Data, _ content: ProfilePack.Content) {
        guard content.number > number else { return forgetOffer() }
        let found = ProfilePlan(content, library: library)
        do {
            try FileManager.default.createDirectory(at: Paths.offeredProfiles.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.write(to: Paths.offeredProfiles, options: .atomic)
        } catch {
            Engine.shared.report("Game profiles: the download could not be kept: \(error.localizedDescription)")
            return
        }
        if plan?.number != found.number { ticked = [] }
        plan = found
        // Nothing a player would see: taken without a word.
        if found.isEmpty && found.played.isEmpty { take(quietly: true) }
    }

    private func forgetOffer() {
        plan = nil
        ticked = []
        try? FileManager.default.removeItem(at: Paths.offeredProfiles)
    }

    /// The one kept from an earlier start, if it is still newer.
    private func readOffered() {
        guard FileManager.default.fileExists(atPath: Paths.offeredProfiles.path) else { return }
        guard let content = try? ProfilePack.read(Paths.offeredProfiles), content.number > number else { return forgetOffer() }
        plan = ProfilePlan(content, library: library)
    }

    func update() { take(quietly: false) }

    private func take(quietly: Bool) {
        // Checked again as it is on disk: what is used is exactly what was signed.
        guard let file = try? Data(contentsOf: Paths.offeredProfiles), let content = try? ProfilePack.open(file), content.number > number else {
            forgetOffer()
            answer = ProfilePack.Problem.damaged.text
            return
        }
        // With the library as it is now (a game may have been played since).
        let plan = ProfilePlan(content, library: library)
        do {
            for game in plan.played { try library.keep(game.id, inUse: !ticked.contains(game.id)) }
            try file.write(to: Paths.onlineProfiles, options: .atomic)
        } catch {
            answer = "The game profiles could not be saved: \(error.localizedDescription)"
            Engine.shared.report("Game profiles: \(answer ?? "")")
            library.reloadProfiles()
            return
        }
        forgetOffer()
        library.reloadProfiles()
        Engine.shared.report("Game profiles: number \(plan.number) is in use" + (plan.isEmpty ? "" : " (\(plan.counts))"))
        guard !quietly else { return }
        let done = ProfileUpdateSummary(number: plan.number, made: plan.made, date: Date(), added: plan.added, updated: plan.updated, gone: plan.gone, leftOut: plan.leftOut)
        summary = done
        answer = nil
        if let data = try? JSONEncoder.pretty.encode(done) { try? data.write(to: Paths.lastProfileUpdate, options: .atomic) }
    }
}
