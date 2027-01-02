import Foundation

/// A game's settings come from its profile (ProfileStore: the app's own ones, never modified, and newer ones from the data
/// folder). A game added since 2027-01-02 is a file of its own, linked to its profile (`basedOn`): it follows the profile
/// in every setting the user has not changed (ProfileValues). Games from before can be their profile's own entry, with the
/// user's changes as overrides. A checkmark decides which entries have a tile in the library.
///
/// Application Support/MGT Launcher/Profiles/
///   Overrides/<id>.json   only the keys that differ from the bundled profile (+ per-user state)
///   Custom/<id>.json      full custom profiles
///   checked.json          {"<id>": true|false}: every shipped profile (true = in the library) and the custom games in
///                         the library (always true). Written in full at every start, so it says exactly what All shows.
/// Removing a game deletes its definition (Custom file, or the Overrides file of a shipped one). Library.json in the
/// MGT Launcher folder is the readable copy of the list (LibraryRecord).
@MainActor
final class GameLibrary: ObservableObject {
    static let shared = GameLibrary()

    /// All profiles, bundled first (in their order), then custom ones.
    @Published private(set) var profiles: [Game] = []
    @Published private(set) var checked: [String: Bool] = [:]
    @Published var loadProblems: [String] = []
    /// Every game profile there is (ProfileStore), in order. Read again by `reloadProfiles`.
    @Published private(set) var bundled: [BundledProfile] = []
    /// Where a profile is from when it is not the app's own, and the number of the pack in use (0: none).
    private(set) var profileOrigins: [String: ProfileStore.Origin] = [:]
    private(set) var profilesNumber = 0
    private var profilesByID: [String: BundledProfile] = [:]
    /// Played games that keep the profile they last ran with, or can go back to it (KeptProfile), by game id.
    @Published private(set) var kept: [String: KeptProfile] = [:]
    /// What ProfileMatcher compares.
    private var matchEntries: [ProfileMatcher.Entry] = []

    init() {
        takeProfiles()
        linkCustomCopies()
        keepRetiredProfiles()
        migrateEditedPCs()
        reload()
    }

    // MARK: Queries

    /// The library tiles: checked profiles. A shipped profile adjusts the settings of a game the user has; it is never
    /// a tile waiting to be installed. A store launcher's game it has uninstalled is hidden (`launcherRemoved`).
    var games: [Game] { profiles.filter { isChecked($0.id) && isUsed($0) && $0.launcherRemoved == nil } }

    /// Each shipped profile's entry as it loads without any change by the user.
    private var untouched: [String: Game] = [:]

    /// Reads the profiles; true when they are not the ones in use.
    @discardableResult
    private func takeProfiles() -> Bool {
        let loaded = ProfileStore.load()
        for problem in loaded.problems where !loadProblems.contains(problem) { loadProblems.append(problem) }
        (profileOrigins, profilesNumber) = (loaded.origins, loaded.number)
        let list = loaded.profiles.filter(Self.isForThisApp)
        kept = KeptProfile.all()
        guard list != bundled else { return false }
        bundled = list
        profilesByID = Dictionary(list.map { ($0.id, $0) }) { first, _ in first }
        matchEntries = list.map(Self.matchEntry)
        untouched = Dictionary(list.compactMap { profile in
            Self.game(from: Self.dictionary(Self.defaults(profile))).map { (profile.id, $0) }
        }) { first, _ in first }
        return true
    }

    static func isForThisApp(_ profile: BundledProfile) -> Bool { AppUpdate.isDebug || profile.installer?.debugOnly != true }

    /// The profiles were changed in the data folder (one saved on this Mac, a newer pack): every game follows at once.
    func reloadProfiles() {
        let before = loadProblems.count
        let changed = takeProfiles()
        for problem in loadProblems.dropFirst(before) { Engine.shared.report(problem) }
        guard changed else { return }
        Engine.shared.report("Game profiles read again: \(bundled.count), \(profileOrigins.count) of them not the app's own")
        reload()
        linkNewGames()
    }

    /// A profile's entry before any change by the user, with the option these graphics use.
    private static func defaults(_ profile: BundledProfile, overrides: [String: Any] = [:]) -> Game {
        guard profile.options != nil else { return profile.defaults }
        let driver = (overrides["driver"] as? String).map { DriverChoice(rawValue: $0) } ?? .automatic
        return profile.with(profile.option(driver: driver, id: overrides["profileOption"] as? String)).defaults
    }

    /// False only for a shipped profile's entry that nobody used: no program, no download (running or paused), in no
    /// list, and nothing in it differs from the profile but what the app fills in by itself (its cover and place, and
    /// the store a download was started from). A game that was installed or played, or that has settings of the
    /// user's, stays until it is removed. Custom games are always used.
    func isUsed(_ game: Game) -> Bool {
        guard var plain = untouched[game.id] else { return true }
        if !game.exePath.isEmpty || LibraryLists.shared.holds(game.id) || Stores.shared.installs[game.id] != nil { return true }
        plain.coverFile = game.coverFile
        plain.order = game.order
        plain.source = game.source
        (plain.gogID, plain.epicAppName) = (game.gogID, game.epicAppName)
        (plain.amazonID, plain.xboxID) = (game.amazonID, game.xboxID)
        return game != plain
    }

    var customProfiles: [Game] { profiles.filter { !isBundled($0.id) } }

    /// Most recently created custom profiles first.
    func recentCustom(_ limit: Int) -> [Game] {
        Array(customProfiles.sorted { ($0.created ?? .distantPast) > ($1.created ?? .distantPast) }.prefix(limit))
    }

    func game(_ id: String) -> Game? { profiles.first { $0.id == id } }

    func isBundled(_ id: String) -> Bool { profilesByID[id] != nil }

    /// The profile behind a game, the one it is linked to or its own entry's, with the settings that go with the game's
    /// graphics (ProfileOption) in place.
    func profile(for game: Game) -> BundledProfile? {
        if let chosen = game.basedOn.flatMap({ record($0, for: game.id) }) { return chosen.forGame(game) }
        return game.notLinked == true ? nil : record(game.id, for: game.id)?.forGame(game)
    }

    /// A profile as this game has it: the one it keeps, else the newest.
    func record(_ id: String, for gameID: String) -> BundledProfile? {
        if let own = kept[gameID], own.inUse, own.profile.id == id { return own.profile }
        return profilesByID[id]
    }

    /// The profile a game is linked to, or its own entry's.
    func profileID(of game: Game) -> String? {
        if let id = game.basedOn, record(id, for: game.id) != nil { return id }
        return game.notLinked == true || profilesByID[game.id] == nil ? nil : game.id
    }

    // MARK: Played games and newer profiles (ProfileUpdates)

    /// Before an update: what the game runs with now stays at hand. `inUse`: and it goes on with it.
    func keep(_ gameID: String, inUse: Bool) throws {
        guard let game = game(gameID), let id = profileID(of: game), let now = record(id, for: gameID) else { return }
        try KeptProfile(profile: now, inUse: inUse).write(gameID)
    }

    /// The games with a profile at hand that differs from the newest, by name: `inUse` those that still run with it.
    func keptGames(inUse: Bool) -> [Game] {
        games.filter { game in kept[game.id].map { $0.inUse == inUse && $0.profile.id == profileID(of: game) } ?? false }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// A game takes the newest settings of its profile, or goes back to those before; the user's own changes stay.
    func useNewest(_ newest: Bool, for gameID: String) {
        guard var own = kept[gameID], own.inUse == newest else { return }
        own.inUse = !newest
        do { try own.write(gameID) } catch { return Engine.shared.report("Game profiles: \(error.localizedDescription)") }
        kept[gameID] = own
        Engine.shared.report("\(game(gameID)?.name ?? gameID): \(newest ? "uses the new settings of its game profile" : "went back to the settings before")")
        reload()
    }

    /// Files for games that are gone, have another profile now, or whose kept settings are the newest again.
    private func tidyKept() {
        for (id, own) in kept {
            if let game = game(id), profileID(of: game) == own.profile.id {
                guard let newest = profilesByID[own.profile.id], own.profile.runsTheSame(as: newest, for: game) else { continue }
            }
            KeptProfile.remove(id)
            kept[id] = nil
        }
    }

    func isChecked(_ id: String) -> Bool {
        if let value = checked[id] { return value }
        return profilesByID[id]?.checkedByDefault ?? true
    }

    func hasOverrides(_ id: String) -> Bool {
        guard let game = game(id), game.notLinked != true else { return false }
        if game.basedOn != nil || !isBundled(id) { return atProfileDefaults(game).map { $0 != game } ?? false }
        return !Set(readOverrides(id).keys).isDisjoint(with: Game.settingKeys)
    }

    // MARK: Matching a game to a profile
    // One rule everywhere: the game's title and program name are the main source, so a profile
    // fits a copy from any store or folder; a store id is an extra layer that wins when it matches exactly.

    /// A title as matching compares it: letters and digits only (case, punctuation, ™ and ® ignored), without a
    /// trailing platform tag a store adds ("Wolfenstein: Youngblood (PC)" → "wolfensteinyoungblood").
    static func titleKey(_ title: String) -> String { Stores.key(titleWithoutTag(title)) }

    private static func titleWithoutTag(_ title: String) -> String {
        var text = title
        let tag = #"\s*[\(\[](pc|windows|windows 10|windows edition|win|microsoft store|xbox|xbox pc|game pass|gog|epic|steam)[\)\]]\s*$"#
        while let range = text.range(of: tag, options: [.regularExpression, .caseInsensitive]) { text.removeSubrange(range) }
        return text
    }

    /// The bundled profile sold under this title (its name or one of its `titles`).
    func bundledProfile(titled title: String) -> BundledProfile? {
        ProfileMatcher.match(.init(title: Self.titleKey(title), edition: Self.editionKey(title), storeTitle: true), in: matchEntries)
            .sureID.flatMap(bundledProfile(id:))
    }

    /// The mark of a game that no longer works, for this game's copy.
    func brokenMark(_ game: Game) -> BrokenMark? { profile(for: game)?.broken(for: game.source.store) }

    /// A title as titleKey compares it, without the words of an edition.
    static func editionKey(_ title: String) -> String { titleKey(ProfileMatcher.editionTitle(titleWithoutTag(title))) }

    /// The bundled profile that lists this store id (the extra layer).
    func bundledProfile(store: Store, id: String) -> BundledProfile? {
        bundled.first { $0.stores.contains { $0.store == store && ($0.id == id || $0.catalogId == id) } }
    }

    /// A store's own game: an exact store id first (when there is one), then the store's title, then a program that is
    /// surely this game's (never its name alone).
    func bundledProfile(title: String?, exe: URL? = nil, store: Store? = nil, storeID: String? = nil) -> BundledProfile? {
        if let store, let storeID, let profile = bundledProfile(store: store, id: storeID) { return profile }
        if let title, let profile = bundledProfile(titled: title) { return profile }
        guard let exe else { return nil }
        var question = ProfileMatcher.Question(title: title.map(Self.titleKey), program: exe, folders: Self.folderKeys(exe))
        question.edition = title.map(Self.editionKey)
        if let store, let storeID { question.stores[store.rawValue] = storeID }
        return ProfileMatcher.match(question, in: matchEntries).sureID.flatMap(bundledProfile(id:))
    }

    func bundledProfile(id: String) -> BundledProfile? { profilesByID[id] }

    private static func matchEntry(_ profile: BundledProfile) -> ProfileMatcher.Entry {
        var stores: [String: Set<String>] = [:]
        for ref in profile.stores {
            stores[ref.store.rawValue, default: []].formUnion([ref.id, ref.catalogId].compactMap { $0 })
        }
        let shared = Set((profile.sharedTitles ?? []).map(titleKey))
        let titles = ([profile.name] + (profile.titles ?? [])).filter { !shared.contains(titleKey($0)) }
        return ProfileMatcher.Entry(id: profile.id,
                                    titles: Set(titles.map(titleKey).filter { !$0.isEmpty }),
                                    folders: Set((profile.folderNames ?? []).map { Stores.key($0) }),
                                    programs: profile.matchingPrograms, stores: stores,
                                    launcherGames: Set(profile.launcherGames ?? []),
                                    mainProgram: profile.mainProgram, clear: Set((profile.clearPrograms ?? []).map { $0.lowercased() }),
                                    editions: Set(titles.map(editionKey).filter { !$0.isEmpty }), shared: shared,
                                    projects: Set((profile.projectNames ?? []).map { Stores.key($0) }))
    }

    /// The programs GameAnalyzer looks for near another one. A store launcher is no game.
    var knownPrograms: [GameLookup.Known] {
        bundled.filter { $0.installer?.launcherGames == nil }.map { GameLookup.Known(profileID: $0.id, programs: $0.matchingPrograms) }
    }

    private static func folderKeys(_ exe: URL) -> Set<String> {
        Set([exe.deletingLastPathComponent(), GameAnalyzer.gameFolder(for: exe, asksDisk: false)].map { Stores.key($0.lastPathComponent) })
    }

    /// The profile a game fits, by its ids, title and program. `near`: GameFacts.profiles. Nothing is changed.
    /// `stores`, `project`: read from the game's files (GameFolderLook.storeIDs, .projectName).
    func match(_ game: Game, near: [String] = [], stores: [String: String] = [:], project: String? = nil) -> ProfileMatcher.Answer {
        var question = ProfileMatcher.Question(title: Self.titleKey(game.name), near: near)
        question.edition = Self.editionKey(game.name)
        // A copy from a store has the title the store gives it.
        question.storeTitle = Store.allCases.contains { game.storeID($0) != nil }
        question.project = project.map { Stores.key($0) }
        question.isTrial = ProfileMatcher.isTrialTitle(game.name)
        for store in Store.allCases { question.stores[store.rawValue] = game.storeID(store) ?? stores[store.rawValue] }
        if let launcher = game.startsThrough, let id = game.launcherGameID {
            question.launcherGame = "\(profile(for: self.game(launcher) ?? Game())?.id ?? launcher)/\(id)"
        }
        // A tile that starts its launcher's program says nothing with it.
        if !game.startsByLauncherLink, let exe = game.exeURL {
            question.program = exe
            question.folders = Self.folderKeys(exe)
        }
        return ProfileMatcher.match(question, in: matchEntries)
    }

    /// The same, and when the program alone doesn't say it, looks for a profile's game near it (an added launcher's
    /// game). At most 2 seconds; without an answer in that time there is no match from the files.
    func findMatch(_ game: Game) async -> ProfileMatcher.Answer {
        var stores: [String: String] = [:], project: String?
        if let exe = game.exeURL, case .done(let read) = await GameAnalyzer.timed(exe, seconds: 2, { _ in
            (ids: GameFolderLook.storeIDs(near: exe), project: GameFolderLook.projectName(near: exe)) }) { (stores, project) = read }
        let answer = match(game, stores: stores, project: project)
        if answer.sureID != nil { return answer }
        var lookup = GameLookup.make(for: game, parts: .profilesOnly)
        guard lookup.program != nil else { return answer }
        lookup.limits = GameLookup.Limits(seconds: 2, depth: 4, programDepth: 4, entries: 5000)
        let facts = await GameAnalyzer.look(lookup)
        return facts.profiles.isEmpty ? answer : match(game, near: facts.profiles, stores: stores, project: project)
    }

    /// The profile a store launcher's game surely fits: by the launcher's id for it, else by its title and its program
    /// (`program`: found by a look at its files). Never a launcher's own profile.
    func launcherGameProfile(_ game: Game, program: URL? = nil) -> BundledProfile? {
        var id = match(game).sureID
        if id == nil, let program {
            id = ProfileMatcher.match(.init(title: Self.titleKey(game.name), program: program, folders: Self.folderKeys(program), edition: Self.editionKey(game.name)), in: matchEntries).sureID
        }
        return id.flatMap(bundledProfile(id:)).flatMap { $0.installer == nil ? $0 : nil }
    }

    /// The profiles that may fit a game, the surest first: for the list a user chooses from (SelectProfileSheet).
    func likelyProfiles(_ game: Game) -> [String] {
        switch match(game) {
        case .sure(let id), .offered(let id): return [id]
        case .several(let ids): return ids
        case .none: return []
        }
    }

    // MARK: Linking a game to its profile

    /// Links a game to a profile: graphics, translator and variables come from the profile itself (`basedOn`), the PC,
    /// DLSS, arguments and window mode are taken over where the user has set nothing. The name, the program, the cover and
    /// the store ids stay the game's own.
    func link(_ id: String, to game: inout Game) {
        guard let base = record(id, for: game.id) else { return }
        game.notLinked = nil
        // A profile's own entry: its settings are its defaults, only the user's changes are kept (writeOverrides).
        guard game.id != id else { return }
        game.basedOn = id
        if base.options?.contains(where: { $0.id == game.profileOption }) != true { game.profileOption = nil }
        let values = base.forGame(game).values(for: game)
        game.take(values, from: game.profileValues ?? ownValues(game))
        game.profileValues = values
        game.dlssDefaultOpen = false
    }

    /// What a game has before it is linked: a profile's own entry its profile's values, any other none.
    private func ownValues(_ game: Game) -> ProfileValues {
        record(game.id, for: game.id).map { $0.forGame(game).values(for: game) } ?? ProfileValues()
    }

    /// Takes a game off its profile: what it took over goes, the user's own changes stay. `forGood`: the user wants none,
    /// so it is never linked by itself again.
    func unlink(_ game: inout Game, forGood: Bool) {
        let values = game.profileValues ?? profile(for: game)?.values(for: game) ?? ProfileValues()
        (game.basedOn, game.profileValues, game.profileOption) = (nil, nil, nil)
        game.notLinked = forGood ? true : nil
        // A profile's own entry goes back to that profile's values, unless the user wants none.
        game.take(forGood ? ProfileValues() : ownValues(game), from: values)
    }

    /// A game that was just added and never played, whose profile is sure. A played one is only offered its profile
    /// (`profileToOffer`): what runs is not changed by itself. A store launcher's game has its own way (launcherGameProfile).
    private func linkIfNew(_ game: inout Game) {
        guard game.basedOn == nil, game.notLinked != true, game.startsThrough == nil, game.lastPlayed == nil, !game.exePath.isEmpty,
              !isBundled(game.id), let profile = match(game).sureID.flatMap(bundledProfile(id:)), profile.installer == nil else { return }
        if game.driver == NewGameGraphics.choice { game.driver = .automatic }
        link(profile.id, to: &game)
        Engine.shared.report("\(game.name): uses the game profile \(profile.name)")
    }

    /// Games added before there was a profile for them and never played: linked now (at the app's start, and when a profile
    /// came while it runs).
    func linkNewGames() {
        for stored in customProfiles {
            var game = stored
            linkIfNew(&game)
            if game.basedOn != nil, game != stored { save(game) }
        }
    }

    /// A profile that surely fits a game which has none.
    func profileToOffer(_ game: Game) -> BundledProfile? {
        guard profile(for: game) == nil, game.notLinked != true, !StoreLaunchers.isLauncher(game) else { return nil }
        if game.startsThrough != nil { return launcherGameProfile(game) }
        return match(game).sureID.flatMap(bundledProfile(id:)).flatMap { $0.installer == nil ? $0 : nil }
    }

    /// One that may fit, for a game that has none: the user is asked (a title two games have, a program's name alone).
    func profileToAsk(_ game: Game) -> BundledProfile? {
        guard profile(for: game) == nil, game.notLinked != true, game.startsThrough == nil, !StoreLaunchers.isLauncher(game),
              case .offered(let id) = match(game), let known = bundledProfile(id: id), known.installer == nil, !known.needsAppParts else { return nil }
        return known
    }

    /// A linked game follows its profile. Linked by an earlier build: from now on. Returns what changed in the settings
    /// (an empty text: only what it remembers of the profile); nil: nothing to write.
    private func followProfile(_ game: inout Game) -> String? {
        guard game.basedOn != nil, let values = profile(for: game)?.values(for: game), values != game.profileValues else { return nil }
        let before = game
        if let old = game.profileValues { game.take(values, from: old) }
        game.profileValues = values
        var same = before
        same.profileValues = values
        return same == game ? "" : "\(game.name): its game profile has new settings; what you changed yourself stays"
    }

    /// The custom game left when its profile was retired has the profile's own id: it becomes that profile's entry again.
    private func bundledProfileToLink(_ custom: Game) -> BundledProfile? { profilesByID[custom.id] }

    /// The game already in the profiles for this executable path, if any.
    func game(forExe path: String) -> Game? {
        // A launcher's game started through the launcher's own program (launcherGameFolder) does not own that program.
        profiles.first { !$0.exePath.isEmpty && $0.exePath == path && $0.launcherGameFolder == nil }
    }

    // MARK: Changes

    func save(_ game: Game) {
        // A store launcher's game (or the launcher) saved while that launcher is open: the setup's per-program
        // settings file is written again once the entry is stored.
        defer { StoreLaunchers.settingsSaved(game) }
        var game = game
        let stored = self.game(game.id)
        // A note about the last run no longer applies once the graphics change.
        if self.game(game.id)?.driver != game.driver { Engine.shared.failureNote.removeValue(forKey: game.id) }
        // A new exe (or one that was missing, chosen again after its drive is back) is read now: a user action.
        if !game.exePath.isEmpty, self.game(game.id)?.exePath != game.exePath || !game.isInstalled {
            GameFiles.shared.refresh(game.exePath)
        }
        if let profile = profilesByID[game.id] {
            writeOverrides(game, profile: profile)
        } else {
            if game.created == nil { game.created = Date() }
            // Installed, imported or pointed at another program: now its files say which game it is.
            if stored?.exePath != game.exePath { linkIfNew(&game) }
            // The user chose a PC or DLSS before the game's files were looked at: that counts.
            if let stored, stored.dlssDefaultOpen, game.dlssDefaultOpen,
               game.nvidiaDLSS != stored.nvidiaDLSS || game.windowsPC != stored.windowsPC
                || game.windowsPCCustom != stored.windowsPCCustom { game.dlssDefaultOpen = false }
            write(game, to: customFile(game.id))
        }
        reload()
        // Another program or folder: what is known about the game's files is from before.
        if let stored, stored.exePath != game.exePath || stored.launcherGameFolder != game.launcherGameFolder {
            GameNotes.shared.check(game)
        }
    }

    /// A saved install folder that doesn't hold the .exe (the game was moved) becomes the store's folder around the .exe,
    /// as Browse… does. Only when the store's own file or record shows that folder; otherwise the record stays and
    /// Check Games and the game's window say so. True when it was corrected. The disk is read off the main thread.
    func correctInstallFolder(_ id: String) async -> Bool {
        guard let game = game(id), let old = InstallFolderRecord.old(folder: game.installFolder, exe: game.exePath) else { return false }
        let exe = game.exePath, marker = Launcher.storeMarker(of: game)
        let epic = game.source == .epic ? game.epicAppName ?? profile(for: game)?.stores.first { $0.store == .epic }?.id : nil
        let inside = epic.flatMap { Stores.shared.epicRecordExe($0) }
        let found = await Task.detached(priority: .utility) { InstallFolderRecord.root(of: exe, marker: marker, inside: inside) }.value
        // Changed meanwhile (Browse…, an install): that wins.
        guard let found, var now = self.game(id), now.exePath == exe, now.installFolder == old else { return false }
        now.installFolder = found
        save(now)
        Engine.shared.report("\(now.name): saved install folder corrected from \(old) to \(found)")
        return true
    }

    /// Adds a new custom profile and shows its tile.
    /// `dlssChosen`: the user set DLSS while adding it, so it gets no default.
    func addCustom(_ game: Game, dlssChosen: Bool = false) {
        var game = game
        // A duplicate already has its date, and keeps its original's settings.
        let isNew = game.created == nil
        if game.created == nil { game.created = Date() }
        if game.order == 1000 {
            game.order = 100 + customProfiles.count
        }
        // Adding a game is a user action: read its .exe now. A path once recorded as missing (an unplugged drive, an
        // earlier copy) would otherwise keep the game "not installed", and the store window kept offering Install.
        if !game.exePath.isEmpty { GameFiles.shared.refresh(game.exePath) }
        linkIfNew(&game)
        // A new game without a choice of its own may get DLSS by default once its files were looked at (GameNotes).
        game.dlssDefaultOpen = isNew && !dlssChosen && profile(for: game) == nil && !game.nvidiaDLSS && game.windowsPC == nil
            && game.windowsPCCustom.isEmpty
        write(game, to: customFile(game.id))
        checked[game.id] = true
        writeChecked()
        reload()
        GameNotes.shared.check(game)
    }

    func setChecked(_ id: String, _ value: Bool) {
        checked[id] = value
        writeChecked()
        objectWillChange.send()
        LibraryRecord.scheduleWrite(self)
        // A shipped profile has no cover before its game is in the library.
        if value, isBundled(id), let game = game(id) { Covers.shared.fetchIfMissing(game, library: self) }
    }

    /// "Remove from Library": the game's definition goes: a custom game's file, or a shipped
    /// game's Overrides file (its settings), its cover, favorite and list entries. A shipped game stays known as not
    /// in the library (false in checked.json). Game files, saves, save backups, Wine setups and store records stay.
    func removeFromLibrary(_ id: String) {
        let fm = FileManager.default
        if isBundled(id) {
            try? fm.removeItem(at: overrideFile(id))
            checked[id] = false
        } else {
            try? fm.removeItem(at: customFile(id))
            checked.removeValue(forKey: id)
        }
        for file in (try? fm.contentsOfDirectory(at: Paths.covers, includingPropertiesForKeys: nil)) ?? []
        where file.deletingPathExtension().lastPathComponent == id {
            try? fm.removeItem(at: file)
        }
        Covers.shared.forgetMade(id)
        LibraryLists.shared.forget(id)
        GameNotes.shared.forget(id)
        writeChecked()
        reload()
    }

    /// Removes a custom profile file only. Game files, the Wine prefix and saves stay on disk.
    func deleteCustom(_ id: String) {
        guard !isBundled(id) else { return }
        try? FileManager.default.removeItem(at: customFile(id))
        checked.removeValue(forKey: id)
        LibraryLists.shared.forget(id)
        writeChecked()
        reload()
    }

    /// A linked game with every setting as its profile says; nil for a game without a profile. Its name stays, and a store
    /// launcher's game keeps its arguments and its Wine setup, which the launcher decides.
    private func atProfileDefaults(_ game: Game) -> Game? {
        guard let base = game.basedOn, record(base, for: game.id) != nil else { return nil }
        var values = Self.dictionary(game)
        let kept: Set<String> = game.startsThrough == nil ? ["name"] : ["name", "launchArguments", "prefixChoice", "wineSetupID"]
        for key in Game.settingKeys.subtracting(kept) { values.removeValue(forKey: key) }
        values.removeValue(forKey: "profileValues")
        guard var reset = Self.game(from: values) else { return nil }
        reset.profileValues = ProfileValues()
        link(base, to: &reset)
        return reset
    }

    /// Drops the user's setting overrides; keeps per-user state (exe path, play time, cover, saves).
    func resetToProfileDefaults(_ id: String) {
        guard let game = game(id), game.notLinked != true else { return }
        if game.basedOn != nil || !isBundled(id) {
            if let reset = atProfileDefaults(game) { save(reset) }
            return
        }
        var overrides = readOverrides(id)
        for key in Game.settingKeys { overrides.removeValue(forKey: key) }
        writeOverrideDictionary(overrides, id: id)
        reload()
    }

    /// A second, independent setup of the same game ("<name> (Custom)").
    func duplicateAsCustom(_ id: String) -> Game? {
        guard let original = game(id) else { return nil }
        var copy = original
        copy.id = UUID().uuidString
        copy.name = "\(original.name) (Custom)"
        copy.basedOn = original.basedOn ?? (isBundled(id) && original.notLinked != true ? id : nil)
        copy.created = Date()
        copy.lastPlayed = nil
        copy.lastBackup = nil
        if let cover = original.coverFile {
            let ext = (cover as NSString).pathExtension
            let name = "\(copy.id).\(ext)"
            try? FileManager.default.copyItem(at: Paths.covers.appendingPathComponent(cover),
                                              to: Paths.covers.appendingPathComponent(name))
            copy.coverFile = name
        }
        addCustom(copy)
        return copy
    }

    func markPlayed(_ id: String) {
        guard var game = game(id) else { return }
        game.lastPlayed = Date()
        save(game)
    }

    // MARK: Loading

    func reload() {
        var loaded: [Game] = []
        var problems: [String] = []
        var followed = Set<String>()
        for profile in bundled {
            let overrides = readOverrides(profile.id)
            let defaults = Self.defaults(record(profile.id, for: profile.id) ?? profile, overrides: overrides)
            var dictionary = Self.dictionary(defaults)
            for (key, value) in overrides { dictionary[key] = value }
            if var game = Self.game(from: dictionary) {
                // An entry the user gave another profile.
                if followProfile(&game) != nil { followed.insert(game.id) }
                loaded.append(game)
            } else {
                problems.append("The saved changes for \(profile.name) could not be read; using the profile defaults.")
                loaded.append(defaults)
            }
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.customProfiles, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            do {
                var game = try JSONDecoder.iso.decode(Game.self, from: Data(contentsOf: file))
                if let change = followProfile(&game) {
                    followed.insert(game.id)
                    if !change.isEmpty { Engine.append("\(Date()) \(change)\n", to: Paths.appLog) }   // (also runs while the library is first made)
                }
                loaded.append(game)
            } catch {
                let aside = file.appendingPathExtension("corrupt")
                try? FileManager.default.moveItem(at: file, to: aside)
                problems.append("\(file.lastPathComponent) could not be read and was moved to \(aside.lastPathComponent).")
            }
        }
        profiles = loaded.sorted { a, b in
            if a.order != b.order { return a.order < b.order }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        checked = (try? JSONDecoder().decode([String: Bool].self, from: Data(contentsOf: Paths.checkedProfiles))) ?? checked
        loadProblems += problems
        tidyKept()
        normalizeChecked()
        // Paths saved before they were relative (a copy, an import, another data folder): those games are written
        // once in the new form, quietly (nothing else about them changes).
        for id in Game.takeOlderPathIDs().union(followed) {
            guard let game = profiles.first(where: { $0.id == id }) else { continue }
            if let profile = profilesByID[id] { writeOverrides(game, profile: profile) }
            else { write(game, to: customFile(id)) }
        }
        // A store launcher's games saved with full Mac paths: the ones on its games drive are written once in the
        // launcher's Windows form, quietly. A path that is not there any more (copied data) stays until the next read
        // of the launcher's records, which gives it again.
        for id in Game.takeFullLauncherPathIDs() {
            guard !isBundled(id), let game = profiles.first(where: { $0.id == id }), let drive = savedDrive(for: game) else { continue }
            let paths = [game.exePath, game.launcherProgram, game.launcherInstallFolder, game.launcherGameFolder].compactMap { $0 }
            guard paths.contains(where: { LauncherDrivePath.stored($0, letter: drive.letter, setup: drive.setup) != $0 }) else { continue }
            write(game, to: customFile(id))
        }
        LibraryRecord.scheduleWrite(self)
    }

    /// checked.json says exactly what is in the library: every shipped profile with its value (a new one gets its
    /// checkedByDefault once), the custom games in the library as true, nothing for games that are gone.
    private func normalizeChecked() {
        var result: [String: Bool] = [:]
        for profile in bundled { result[profile.id] = checked[profile.id] ?? profile.checkedByDefault }
        for game in profiles where !isBundled(game.id) && (checked[game.id] ?? true) { result[game.id] = true }
        if result != checked {
            checked = result
            writeChecked()
        }
    }

    // MARK: Overrides

    /// Stores only what differs from the bundled defaults, so later app updates can change the rest.
    private func writeOverrides(_ game: Game, profile: BundledProfile) {
        let defaults = Self.dictionary((record(profile.id, for: game.id) ?? profile).forGame(game).defaults)
        let current = Self.dictionary(game)
        var overrides: [String: Any] = [:]
        for (key, value) in current where key != "id" {
            if let base = defaults[key], Self.same(base, value) { continue }
            overrides[key] = value
        }
        // With another profile, or none, an empty value is not this profile's (a null is read as empty).
        if game.basedOn != nil || game.notLinked == true {
            for key in ["windowsPC", "windowsVersion", "machineName"] where current[key] == nil && defaults[key] != nil { overrides[key] = NSNull() }
        }
        // A setting the user changed back to the default is no longer an override.
        writeOverrideDictionary(overrides, id: profile.id)
    }

    private func readOverrides(_ id: String) -> [String: Any] {
        guard let data = try? Data(contentsOf: overrideFile(id)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    private func writeOverrideDictionary(_ overrides: [String: Any], id: String) {
        let url = overrideFile(id)
        if overrides.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if let data = try? JSONSerialization.data(withJSONObject: Self.savedForm(overrides), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            try? DataFolderPath.write(data, to: url)
        }
    }

    private static func dictionary(_ game: Game) -> [String: Any] {
        guard let data = try? JSONEncoder.pretty.encode(game),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    /// `target` with what the user changed since `base`, for every setting there is (Game.settingKeys) but `except`: the
    /// changes made in the window that adds a game stay when a profile's settings are filled in there, or taken out
    /// again. Lists of values (variables, a PC's own values) are compared value by value.
    static func carry(from base: Game, to edited: Game, onto target: Game, except: Set<String> = []) -> Game {
        let was = dictionary(base), now = dictionary(edited)
        var result = dictionary(target)
        func changed(_ a: Any?, _ b: Any?) -> Bool { !same(a ?? NSNull(), b ?? NSNull()) }
        for key in Game.settingKeys.subtracting(except) where changed(was[key], now[key]) {
            if let old = was[key] as? [String: Any], let new = now[key] as? [String: Any] {
                var values = result[key] as? [String: Any] ?? [:]
                for name in Set(old.keys).union(new.keys) where changed(old[name], new[name]) { values[name] = new[name] }
                result[key] = values
            } else {
                result[key] = now[key]
            }
        }
        return game(from: result) ?? target
    }

    /// A Mac path of a store launcher's game as the launcher names it ("G:\Rockstar Games\GTA V"), when the game's
    /// paths are saved through its games drive and the path is on that drive; nil otherwise.
    func driveForm(_ path: String, for game: Game) -> String? {
        guard let drive = savedDrive(for: game) else { return nil }
        let windows = LauncherDrivePath.stored(path, letter: drive.letter, setup: drive.setup)
        return windows == path ? nil : windows
    }

    /// For a game of a store launcher that saves its games' paths through the games drive (its profile's
    /// `drivePaths`): that drive's letter and the launcher's setup. Nil for every other game. Read from this library
    /// itself (it also runs while the library is first loaded).
    private func savedDrive(for game: Game) -> (letter: String, setup: URL)? {
        guard let id = game.startsThrough, let launcher = profiles.first(where: { $0.id == id }),
              let spec = profile(for: launcher)?.installer?.launcherGames, spec.drivePaths == true,
              let setup = launcher.wineSetup,
              let letter = GamesDrive.letter(standard: spec.gamesDrive, old: spec.oldGamesDrive, in: setup.url) else { return nil }
        return (letter, setup.url)
    }

    /// A game's saved form: its paths into the data folder relative to it (the data folder is movable); a store
    /// launcher's game's paths on its games drive in the launcher's Windows form (`drive`, LauncherDrivePath).
    private static func savedForm(_ dictionary: [String: Any], drive: (letter: String, setup: URL)? = nil) -> [String: Any] {
        var saved = dictionary
        for key in Game.pathKeys {
            guard var path = saved[key] as? String else { continue }
            if let drive { path = LauncherDrivePath.stored(path, letter: drive.letter, setup: drive.setup) }
            saved[key] = LauncherDrivePath.isWindowsForm(path) ? path : DataFolderPath.stored(path)
        }
        return saved
    }

    private static func game(from dictionary: [String: Any]) -> Game? {
        guard let data = try? JSONSerialization.data(withJSONObject: dictionary) else { return nil }
        return try? JSONDecoder.iso.decode(Game.self, from: data)
    }

    private static func same(_ a: Any, _ b: Any) -> Bool {
        (a as AnyObject).isEqual(b as AnyObject)
    }

    // MARK: Files

    private func customFile(_ id: String) -> URL { Paths.customProfiles.appendingPathComponent("\(id).json") }
    private func overrideFile(_ id: String) -> URL { Paths.profileOverrides.appendingPathComponent("\(id).json") }

    private func write(_ game: Game, to url: URL) {
        do {
            let data = try JSONSerialization.data(withJSONObject: Self.savedForm(Self.dictionary(game), drive: savedDrive(for: game)),
                                                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try DataFolderPath.write(data, to: url)
        } catch {
            loadProblems.append("Could not save \(game.name): \(error.localizedDescription)")
        }
    }

    private func writeChecked() {
        if let data = try? JSONEncoder.pretty.encode(checked) {
            try? DataFolderPath.write(data, to: Paths.checkedProfiles)
        }
    }

    // MARK: A retired profile's game

    /// A game kept as a custom one when its profile was retired (it has the profile's own id) becomes the profile's entry
    /// again: exe path, saves, backups, cover and play time are kept, changed settings become overrides. The custom file is
    /// moved to Profiles/Custom/.linked/, not deleted. Any other game is linked in place (`link`).
    private func linkCustomCopies() {
        let fm = FileManager.default
        let linked = Paths.customProfiles.appendingPathComponent(".linked", isDirectory: true)
        let files = (try? fm.contentsOfDirectory(at: Paths.customProfiles, includingPropertiesForKeys: nil)) ?? []
        var checkedChanged = false
        for file in files where file.pathExtension == "json" {
            guard let custom = try? JSONDecoder.iso.decode(Game.self, from: Data(contentsOf: file)),
                  let exe = custom.exeURL, let profile = bundledProfileToLink(custom) else { continue }
            let overrides = readOverrides(profile.id)
            if let existing = overrides["exePath"] as? String, !existing.isEmpty, DataFolderPath.resolved(existing) != exe.path { continue }
            var game = profile.defaults
            game.exePath = custom.exePath
            game.source = custom.source
            // The store it came from (a profile matched by title may list no store id; Xbox needs its product id to start).
            if let id = custom.gogID { game.gogID = id }
            if let id = custom.epicAppName { game.epicAppName = id }
            if let id = custom.amazonID { game.amazonID = id }
            if let id = custom.xboxID { game.xboxID = id }
            game.epicLaunchWithLogin = custom.epicLaunchWithLogin
            game.installFolder = custom.installFolder
            game.gameModOn = custom.gameModOn
            game.optionalPartsOff = custom.optionalPartsOff
            game.nvidiaDLSS = custom.nvidiaDLSS
            game.lastPlayed = custom.lastPlayed
            game.lastBackup = custom.lastBackup
            game.backupBeforeLaunch = custom.backupBeforeLaunch
            game.displayMode = custom.displayMode
            game.launchArguments = custom.launchArguments
            game.saveOverrides = custom.saveOverrides
            // The user's own settings and Wine setup stay as they were (a new profile must not move the game's prefix).
            game.extraEnvironment = custom.extraEnvironment
            game.dllOverrides = custom.dllOverrides
            game.hiResDisplay = custom.hiResDisplay
            game.playDisplay = custom.playDisplay
            game.openOn = custom.openOn
            game.fullscreenTakeover = custom.fullscreenTakeover
            game.frameLimit = custom.frameLimit
            game.dxmtFrameLimit = custom.dxmtFrameLimit
            game.rayTracingOff = custom.rayTracingOff
            game.dxmtRayTracingOff = custom.dxmtRayTracingOff
            game.metal4Off = custom.metal4Off
            game.hideWine = custom.hideWine
            game.metalHUD = custom.metalHUD
            game.largeAddressAware = custom.largeAddressAware
            game.msyncOff = custom.msyncOff
            game.translator = custom.translator
            game.debugWine = custom.debugWine
            game.mtld3dCacheOff = custom.mtld3dCacheOff
            game.cacheLocation = custom.cacheLocation
            // The user's Windows PC; values of their own without a PC were set over Wine default. No choice: the profile's.
            game.windowsPC = custom.windowsPC ?? (custom.windowsPCCustom.isEmpty ? game.windowsPC : WindowsPCStore.defaultID)
            game.windowsPCCustom = custom.windowsPCCustom
            game.dlssPCCustom = custom.dlssPCCustom
            game.windowsVersion = custom.windowsVersion ?? game.windowsVersion
            game.machineName = custom.machineName ?? game.machineName
            game.profileVariablesOff = custom.profileVariablesOff
            game.prefixChoice = custom.prefixChoice
            game.prefixLock = custom.prefixLock
            game.separateFolder = custom.separateFolder
            game.wineSetupID = custom.wineSetupID
            game.coverFile = (overrides["coverFile"] as? String) ?? custom.coverFile
            game.driver = custom.driver
            writeOverrides(game, profile: profile)
            let oldBackups = Paths.backups.appendingPathComponent(custom.id, isDirectory: true)
            let newBackups = Paths.backups.appendingPathComponent(profile.id, isDirectory: true)
            if fm.fileExists(atPath: oldBackups.path), !fm.fileExists(atPath: newBackups.path) {
                try? fm.moveItem(at: oldBackups, to: newBackups)
            }
            try? fm.createDirectory(at: linked, withIntermediateDirectories: true)
            // An older MGT Launcher that was still running can write the custom file again; file each copy apart.
            var target = linked.appendingPathComponent(file.lastPathComponent)
            if fm.fileExists(atPath: target.path) {
                target = linked.appendingPathComponent("\(custom.id) \(Int(Date().timeIntervalSince1970)).json")
            }
            try? fm.moveItem(at: file, to: target)
            if checked.isEmpty {
                checked = (try? JSONDecoder().decode([String: Bool].self, from: Data(contentsOf: Paths.checkedProfiles))) ?? [:]
            }
            checked[profile.id] = checked[custom.id] ?? true
            LibraryLists.shared.replace(custom.id, with: profile.id)
            LibraryOrder.shared.replace(custom.id, with: profile.id)
            if custom.id != profile.id { checked.removeValue(forKey: custom.id) }
            checkedChanged = true
            Engine.append("\(Date()) Linked “\(custom.name)” (\(custom.id)) to the bundled profile \(profile.name); kept exe, saves and settings.\n",
                          to: Paths.appLog)
        }
        if checkedChanged { writeChecked() }
    }

    // MARK: Older and newer prefixes

    /// Called by a launch: Automatic's answer stays with the game from now on.
    func lockPrefix(_ id: String) {
        guard var game = game(id), game.prefixLock == nil else { return }
        game.prefixLock = game.automaticPrefix
        save(game)
    }

    /// Windows PCs edited in a game's settings become Windows PCs of their own (WindowsPCMigration).
    private func migrateEditedPCs() {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd-HHmmss"
        do {
            _ = try WindowsPCMigration.run(
                shipped: WindowsPCStore.readBuiltIn(), renamed: WindowsPCStore.renamed,
                profilePCs: Dictionary(bundled.compactMap { profile in profile.windowsPC.map { (profile.id, $0) } }) { first, _ in first },
                pcs: Paths.windowsPCs, overrides: Paths.profileOverrides, custom: Paths.customProfiles,
                backup: Paths.backups.appendingPathComponent("windows-pcs-\(stamp.string(from: Date()))", isDirectory: true))
        } catch {
            loadProblems.append("Your changes to the built-in Windows PCs could not be turned into presets: \(error.localizedDescription) They are kept, and the next start tries again.")
        }
    }

    // MARK: Bundled profiles that were removed

    /// Profiles no longer bundled (Wolfenstein: Youngblood: not sold on GOG or Epic). A user who set
    /// one up keeps it as a custom game with the same id, so its checkmark, backups and settings stay.
    /// The overrides file is moved to Overrides/.retired/, not deleted.
    /// Wolfenstein: Youngblood was retired once and is bundled again since 2026-11-20 (matched by title and
    /// program name, no store id); a custom game left by its retirement links back to it (bundledProfileToLink).
    private static let retired: [(id: String, name: String, saves: [String])] = []

    private func keepRetiredProfiles() {
        let fm = FileManager.default
        for old in Self.retired where !isBundled(old.id) {
            let file = overrideFile(old.id)
            guard fm.fileExists(atPath: file.path) else { continue }
            var object = readOverrides(old.id)
            object["id"] = old.id
            object["name"] = object["name"] ?? old.name
            object.removeValue(forKey: "builtin")
            if !fm.fileExists(atPath: customFile(old.id).path), var game = Self.game(from: object) {
                game.created = game.created ?? Date()
                for folder in old.saves where !game.saveOverrides.contains(folder) { game.saveOverrides.append(folder) }
                write(game, to: customFile(old.id))
                Engine.append("\(Date()) \(old.name) is no longer a bundled profile; kept as a custom game (\(old.id)).\n",
                              to: Paths.appLog)
            }
            let aside = Paths.profileOverrides.appendingPathComponent(".retired", isDirectory: true)
            try? fm.createDirectory(at: aside, withIntermediateDirectories: true)
            try? fm.moveItem(at: file, to: aside.appendingPathComponent("\(old.id) \(Int(Date().timeIntervalSince1970)).json"))
        }
    }

    // MARK: One shared Wine prefix

    /// Copies files and folders that are missing in `target`; never overwrites. Skips Wine's temp
    /// folder. Returns the paths (relative to `source`) of files that already existed.
    nonisolated static func copyMissing(from source: URL, to target: URL) -> [String] {
        let fm = FileManager.default
        var skipped: [String] = []
        func walk(_ relative: String) {
            let from = relative.isEmpty ? source : source.appendingPathComponent(relative)
            for name in (try? fm.contentsOfDirectory(atPath: from.path)) ?? [] where name != ".DS_Store" {
                let path = relative.isEmpty ? name : "\(relative)/\(name)"
                if path.hasSuffix("AppData/Local/Temp") { continue }
                let item = from.appendingPathComponent(name)
                let destination = target.appendingPathComponent(path)
                let isLink = (try? fm.destinationOfSymbolicLink(atPath: item.path)) != nil
                var isDirectory = ObjCBool(false)
                let exists = fm.fileExists(atPath: destination.path) || (try? fm.destinationOfSymbolicLink(atPath: destination.path)) != nil
                if !isLink, fm.fileExists(atPath: item.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    if !exists { try? fm.createDirectory(at: destination, withIntermediateDirectories: true) }
                    walk(path)
                } else if exists {
                    if !isLink { skipped.append(path) }
                } else {
                    try? fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fm.copyItem(at: item, to: destination)
                }
            }
        }
        walk("")
        return skipped
    }

    static func isGOGFolder(_ folder: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.contains { $0.hasPrefix("goggame-") && $0.hasSuffix(".info") }
    }
}
