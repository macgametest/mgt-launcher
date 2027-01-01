import Foundation

/// Every game is a profile. Bundled profiles ship in the app (never modified); the user's changes to
/// them are stored as overrides. Custom profiles are the user's own. A checkmark decides which
/// profiles have a tile in the library.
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
    let bundled: [BundledProfile]

    init() {
        bundled = Self.loadBundled()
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
    private lazy var untouched: [String: Game] = Dictionary(bundled.compactMap { profile in
        Self.game(from: Self.dictionary(profile.defaults)).map { (profile.id, $0) }
    }) { first, _ in first }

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

    func isBundled(_ id: String) -> Bool { bundled.contains { $0.id == id } }

    /// The bundled profile behind a game: its own, or the one a custom duplicate was made from.
    func profile(for game: Game) -> BundledProfile? {
        bundled.first { $0.id == game.id } ?? game.basedOn.flatMap { base in bundled.first { $0.id == base } }
    }

    func isChecked(_ id: String) -> Bool {
        if let value = checked[id] { return value }
        return bundled.first { $0.id == id }?.checkedByDefault ?? true
    }

    func hasOverrides(_ id: String) -> Bool {
        guard isBundled(id) else { return false }
        return !Set(readOverrides(id).keys).isDisjoint(with: Game.settingKeys)
    }

    // MARK: Matching a game to a profile
    // One rule everywhere: the game's title and program name are the main source, so a profile
    // fits a copy from any store or folder; a store id is an extra layer that wins when it matches exactly.

    /// A title as matching compares it: letters and digits only (case, punctuation, ™ and ® ignored), without a
    /// trailing platform tag a store adds ("Wolfenstein: Youngblood (PC)" → "wolfensteinyoungblood").
    static func titleKey(_ title: String) -> String {
        var text = title
        let tag = #"\s*[\(\[](pc|windows|windows 10|windows edition|win|microsoft store|xbox|xbox pc|game pass|gog|epic|steam)[\)\]]\s*$"#
        while let range = text.range(of: tag, options: [.regularExpression, .caseInsensitive]) { text.removeSubrange(range) }
        return Stores.key(text)
    }

    /// The bundled profile sold under this title (its name or one of its `titles`).
    func bundledProfile(titled title: String) -> BundledProfile? {
        let key = Self.titleKey(title)
        guard !key.isEmpty else { return nil }
        return bundled.first { profile in ([profile.name] + (profile.titles ?? [])).contains { Self.titleKey($0) == key } }
    }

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
        if let store, let storeID { question.stores[store.rawValue] = storeID }
        return ProfileMatcher.match(question, in: matchEntries).sureID.flatMap(bundledProfile(id:))
    }

    func bundledProfile(id: String) -> BundledProfile? { bundled.first { $0.id == id } }

    /// What ProfileMatcher compares.
    private var matchEntries: [ProfileMatcher.Entry] {
        bundled.map { profile in
            var stores: [String: Set<String>] = [:]
            for ref in profile.stores {
                stores[ref.store.rawValue, default: []].formUnion([ref.id, ref.catalogId].compactMap { $0 })
            }
            return ProfileMatcher.Entry(id: profile.id,
                                        titles: Set(([profile.name] + (profile.titles ?? [])).map(Self.titleKey).filter { !$0.isEmpty }),
                                        folders: Set((profile.folderNames ?? []).map { Stores.key($0) }),
                                        programs: profile.matchingPrograms, stores: stores,
                                        launcherGames: Set(profile.launcherGames ?? []))
        }
    }

    /// The programs GameAnalyzer looks for near another one. A store launcher is no game.
    var knownPrograms: [GameLookup.Known] {
        bundled.filter { $0.installer?.launcherGames == nil }.map { GameLookup.Known(profileID: $0.id, programs: $0.matchingPrograms) }
    }

    private static func folderKeys(_ exe: URL) -> Set<String> {
        Set([exe.deletingLastPathComponent(), GameAnalyzer.gameFolder(for: exe, asksDisk: false)].map { Stores.key($0.lastPathComponent) })
    }

    /// The profile a game fits, by its ids, title and program. `near`: GameFacts.profiles. Nothing is changed.
    func match(_ game: Game, near: [String] = []) -> ProfileMatcher.Answer {
        var question = ProfileMatcher.Question(title: Self.titleKey(game.name), near: near)
        for store in Store.allCases { question.stores[store.rawValue] = game.storeID(store) }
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
        let answer = match(game)
        if answer.sureID != nil { return answer }
        var lookup = GameLookup.make(for: game, parts: .profilesOnly)
        guard lookup.program != nil else { return answer }
        lookup.limits = GameLookup.Limits(seconds: 2, depth: 4, programDepth: 4, entries: 5000)
        let facts = await GameAnalyzer.look(lookup)
        return facts.profiles.isEmpty ? answer : match(game, near: facts.profiles)
    }

    /// The profile a store launcher's game surely fits: by the launcher's id for it, else by its title and its program
    /// (`program`: found by a look at its files). Never a launcher's own profile.
    func launcherGameProfile(_ game: Game, program: URL? = nil) -> BundledProfile? {
        var id = match(game).sureID
        if id == nil, let program {
            id = ProfileMatcher.match(.init(title: Self.titleKey(game.name), program: program, folders: Self.folderKeys(program)), in: matchEntries).sureID
        }
        return id.flatMap(bundledProfile(id:)).flatMap { $0.installer == nil ? $0 : nil }
    }

    /// A store launcher's new tile starts as its game's profile says. Graphics, translator and variables come from the
    /// profile itself (`basedOn`). Its arguments are left out: the launcher decides those.
    static func use(_ profile: BundledProfile, for game: inout Game) {
        let defaults = profile.defaults
        game.basedOn = profile.id
        (game.windowsPC, game.windowsVersion, game.machineName) = (defaults.windowsPC, defaults.windowsVersion, defaults.machineName)
        (game.nvidiaDLSS, game.largeAddressAware) = (defaults.nvidiaDLSS, defaults.largeAddressAware)
        Engine.shared.report("\(game.name): starts with the settings of its profile (\(profile.name))")
    }

    /// The profile a custom game is linked to at start-up: its program name must match and its folder name or title
    /// confirm it (a program name alone, "game.exe", is not enough). Never one the user chose a custom profile over.
    func bundledProfileToLink(_ custom: Game) -> BundledProfile? {
        // A custom game with a bundled profile's own id (left when that profile was retired) is that game.
        if let same = bundled.first(where: { $0.id == custom.id }) { return same }
        guard custom.basedOn == nil, custom.notLinked != true, let exe = custom.exeURL else { return nil }
        // A store launcher's game is its own entry, never a copy of a profile: Ubisoft Connect's game tiles start
        // the launcher's own program (StoreLaunchers), which would otherwise match the launcher's profile.
        if custom.startsThrough != nil { return nil }
        if let profile = bundledProfileStrict(matching: exe) { return profile }
        let name = exe.lastPathComponent.lowercased()
        guard let profile = bundledProfile(titled: custom.name),
              profile.exeNames.contains(where: { $0.lowercased() == name }) else { return nil }
        return profile
    }

    /// Like bundledProfile(matching:), but only when the folder name confirms it (used for linking).
    func bundledProfileStrict(matching exe: URL) -> BundledProfile? {
        let name = exe.lastPathComponent.lowercased()
        let folder = Stores.key(exe.deletingLastPathComponent().lastPathComponent)
        return bundled.first { profile in
            profile.exeNames.contains { $0.lowercased() == name }
                && (profile.folderNames ?? []).contains { Stores.key($0) == folder }
        }
    }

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
        if let profile = bundled.first(where: { $0.id == game.id }) {
            writeOverrides(game, profile: profile)
        } else {
            if game.created == nil { game.created = Date() }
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

    /// Drops the user's setting overrides; keeps per-user state (exe path, play time, cover, saves).
    func resetToProfileDefaults(_ id: String) {
        guard isBundled(id) else { return }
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
        copy.basedOn = isBundled(id) ? id : original.basedOn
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
        for profile in bundled {
            var dictionary = Self.dictionary(profile.defaults)
            for (key, value) in readOverrides(profile.id) { dictionary[key] = value }
            if let game = Self.game(from: dictionary) {
                loaded.append(game)
            } else {
                problems.append("The saved changes for \(profile.name) could not be read; using the profile defaults.")
                loaded.append(profile.defaults)
            }
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.customProfiles, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            do {
                loaded.append(try JSONDecoder.iso.decode(Game.self, from: Data(contentsOf: file)))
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
        normalizeChecked()
        // Paths saved before they were relative (a copy, an import, another data folder): those games are written
        // once in the new form, quietly (nothing else about them changes).
        for id in Game.takeOlderPathIDs() {
            guard let game = profiles.first(where: { $0.id == id }) else { continue }
            if let profile = bundled.first(where: { $0.id == id }) { writeOverrides(game, profile: profile) }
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

    private static func loadBundled() -> [BundledProfile] {
        let folder = Paths.resources.appendingPathComponent("Profiles", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(BundledProfile.self, from: Data(contentsOf: $0)) }
            .filter { AppUpdate.isDebug || $0.installer?.debugOnly != true }
            .sorted { $0.order < $1.order }
    }

    // MARK: Overrides

    /// Stores only what differs from the bundled defaults, so later app updates can change the rest.
    private func writeOverrides(_ game: Game, profile: BundledProfile) {
        let defaults = Self.dictionary(profile.defaults)
        let current = Self.dictionary(game)
        var overrides: [String: Any] = [:]
        for (key, value) in current where key != "id" {
            if let base = defaults[key], Self.same(base, value) { continue }
            overrides[key] = value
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

    // MARK: Linking self-added copies to bundled profiles

    /// A game the user added from a folder before its bundled profile existed (e.g. Detroit) becomes
    /// that profile: exe path, saves, backups, cover and play time are kept, changed
    /// settings become overrides, and no second tile appears. The custom file is moved to
    /// Profiles/Custom/.linked/, not deleted.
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
