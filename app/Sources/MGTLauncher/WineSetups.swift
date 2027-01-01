import Foundation

// MARK: Custom Wine setups

/// What a custom Wine setup is prepared for. Every setup runs 32- and 64-bit programs; this decides the runtimes.
enum WineSetupType: String, Codable, CaseIterable, Identifiable {
    case games64 = "64", games32 = "32", plain

    var id: String { rawValue }
    var title: String {
        switch self {
        case .games64: return "64-bit games"
        case .games32: return "32-bit games"
        case .plain: return "Plain Wine"
        }
    }
    /// What the setup gets, for hints and tooltips.
    var detail: String {
        switch self {
        case .games64: return "Windows 10 with Microsoft's Visual C++ 2005–2022 (32- and 64-bit), DirectX June 2010 libraries, OpenAL and PhysX."
        case .games32: return "Windows 7 with Microsoft's Visual C++ 2005–2022 (32- and 64-bit), DirectX June 2010 libraries, OpenAL and PhysX."
        case .plain: return "Wine only, nothing added."
        }
    }
    var defaultVersion: WindowsVersion { self == .games32 ? .win7 : .win10 }
    /// launch.py --gog-dependencies: Microsoft's runtimes for 32-bit setups, none at all for Plain Wine.
    var dependencies: String {
        switch self {
        case .games64: return "basic"
        case .games32: return "full"
        case .plain: return "none"
        }
    }
}

/// The Windows version a setup reports (winecfg -v).
enum WindowsVersion: String, Codable, CaseIterable, Identifiable {
    case winxp, win7, win81, win10, win11

    var id: String { rawValue }
    var short: String {
        switch self {
        case .winxp: return "WinXP"
        case .win7: return "Win7"
        case .win81: return "Win8.1"
        case .win10: return "Win10"
        case .win11: return "Win11"
        }
    }
    var title: String {
        switch self {
        case .winxp: return "Windows XP"
        case .win7: return "Windows 7"
        case .win81: return "Windows 8.1"
        case .win10: return "Windows 10"
        case .win11: return "Windows 11"
        }
    }
}

/// A Wine setup the user created (New Wine Setup…), usable by any number of games. Listed in
/// Application Support/MGT Launcher/Wine Setups.json; the folder can be anywhere, also on another drive.
struct WineSetup: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var folder: String
    var type: WineSetupType
    var windowsVersion: WindowsVersion
    var created: Date = Date()
    /// The profile id of the one game this setup was made for (a game that comes as an installer file and is
    /// installed inside its own setup, GameInstaller): no other game is offered it.
    var reservedFor: String?
    /// The Wine this setup runs on when not the one Wine (WineRuntimes.root(_:)): "app" for the "Old Wine setup" kept
    /// for comparisons, or the own Wine of the program it was made for (GameInstaller). Nil for every other setup.
    var wine: String?
    /// Variables for every Wine start in this setup, from the profile it was made for (`installer.setupVariables`):
    /// Battle.net's MGT_BATTLENET_WINE=1. Engine passes them to launch.py for any call on this setup. Nil for others.
    var variables: [String: String]?

    var url: URL { URL(fileURLWithPath: folder, isDirectory: true) }

    /// Saved relative to the data folder when it is inside it (DataFolderPath): the data folder is movable.
    enum CodingKeys: String, CodingKey { case id, name, folder, type, windowsVersion, created, reservedFor, wine, variables }

    init(id: String = UUID().uuidString, name: String, folder: String, type: WineSetupType, windowsVersion: WindowsVersion,
         created: Date = Date(), reservedFor: String? = nil, wine: String? = nil, variables: [String: String]? = nil) {
        self.id = id; self.name = name; self.folder = folder; self.type = type; self.windowsVersion = windowsVersion
        self.created = created; self.reservedFor = reservedFor; self.wine = wine; self.variables = variables
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decode(String.self, forKey: .name)
        var older = false
        folder = DataFolderPath.resolved(try c.decode(String.self, forKey: .folder), older: &older)
        if older { WineSetup.olderPathsFound = true }
        type = try c.decode(WineSetupType.self, forKey: .type)
        windowsVersion = try c.decode(WindowsVersion.self, forKey: .windowsVersion)
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
        reservedFor = try c.decodeIfPresent(String.self, forKey: .reservedFor)
        wine = try c.decodeIfPresent(String.self, forKey: .wine)
        variables = try c.decodeIfPresent([String: String].self, forKey: .variables)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(DataFolderPath.stored(folder), forKey: .folder)
        try c.encode(type, forKey: .type)
        try c.encode(windowsVersion, forKey: .windowsVersion)
        try c.encode(created, forKey: .created)
        try c.encodeIfPresent(reservedFor, forKey: .reservedFor)
        try c.encodeIfPresent(wine, forKey: .wine)
        try c.encodeIfPresent(variables, forKey: .variables)
    }

    /// A setup was read with a full path saved before paths were relative: the list is saved again (WineSetupStore).
    nonisolated(unsafe) static var olderPathsFound = false

    /// "LEGO test · Win11": the name the menus show.
    var displayName: String { "\(name) · \(windowsVersion.short)" }
    var exists: Bool { FileManager.default.fileExists(atPath: url.appendingPathComponent("system.reg").path) }
    /// The folder's drive or parent is gone (an unplugged drive): the setup can't be used or created now.
    var isMissing: Bool { !FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) }
}

extension URL {
    /// True when `path` lies inside this folder. Plain paths, with "/private/tmp" and "/tmp" taken as one: Foundation's
    /// standardizing drops "/private" only for paths that exist, so a missing game file and its folder would differ.
    func containsFile(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        func plain(_ text: String) -> String {
            let trimmed = (text as NSString).standardizingPath
            return trimmed.hasPrefix("/private/") ? String(trimmed.dropFirst("/private".count)) : trimmed
        }
        return plain(path).hasPrefix(plain(self.path) + "/")
    }
}

/// The saved list, readable from any thread (Game.prefixURL, Stop All).
private final class WineSetupCache: @unchecked Sendable {
    static let shared = WineSetupCache()
    private let lock = NSLock()
    private var list: [WineSetup]?

    func get() -> [WineSetup] {
        lock.lock(); defer { lock.unlock() }
        if let list { return list }
        var loaded: [WineSetup] = []
        if let data = try? Data(contentsOf: WineSetupStore.file) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            loaded = (try? decoder.decode([WineSetup].self, from: data)) ?? []
        }
        list = loaded
        return loaded
    }

    func set(_ new: [WineSetup]) { lock.lock(); list = new; lock.unlock() }
}

/// The list of custom Wine setups, in Application Support/MGT Launcher/Wine Setups.json.
@MainActor
final class WineSetupStore: ObservableObject {
    static let shared = WineSetupStore()
    nonisolated static var file: URL { Paths.libraryFile("Wine Setups.json") }
    /// Default parent folder for new setups.
    nonisolated static var defaultParent: URL { Paths.support.appendingPathComponent("Wine Setups", isDirectory: true) }

    @Published private(set) var setups: [WineSetup]

    private init() {
        setups = WineSetupCache.shared.get()
        // Paths saved before they were relative: the list is saved once in the new form.
        if WineSetup.olderPathsFound { WineSetup.olderPathsFound = false; save(setups) }
    }

    nonisolated func all() -> [WineSetup] { WineSetupCache.shared.get() }
    /// For callers off the main actor (Game.prefixURL, Stop All).
    nonisolated static func allSetups() -> [WineSetup] { WineSetupCache.shared.get() }
    nonisolated static func lookup(_ id: String?) -> WineSetup? { guard let id else { return nil }; return allSetups().first { $0.id == id } }
    nonisolated func setup(_ id: String?) -> WineSetup? { guard let id else { return nil }; return all().first { $0.id == id } }

    func save(_ list: [WineSetup]) {
        let sorted = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        WineSetupCache.shared.set(sorted)
        setups = sorted
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(sorted) { try? DataFolderPath.write(data, to: Self.file) }
    }

    func add(_ setup: WineSetup) { save(all().filter { $0.id != setup.id } + [setup]) }
    func update(_ setup: WineSetup) { add(setup) }
    func remove(_ id: String) { save(all().filter { $0.id != id }) }

    /// True when another setup already has this name (trimmed, compared without case). The shared setups' folder
    /// names are reserved too. New Wine Setup… and Rename… say so; nothing gets a number added.
    nonisolated func nameTaken(_ name: String, except id: String? = nil) -> Bool {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if Paths.sharedSetupFolderNames.contains(where: { $0.lowercased() == wanted }) { return true }
        return all().contains { $0.id != id && $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted }
    }

    /// "Wine setup 1", "Wine setup 2" … for a setup made from Settings: the first whose name and folder are free.
    nonisolated func nextGenericName(in parent: URL = WineSetupStore.defaultParent) -> String {
        var n = 1
        while nameTaken("Wine setup \(n)")
                || FileManager.default.fileExists(atPath: Self.folder(named: "Wine setup \(n)", in: parent).path) { n += 1 }
        return "Wine setup \(n)"
    }

    /// Characters a setup name can't have (files and Windows refuse them): not accepted while typing.
    nonisolated static let blockedCharacters = CharacterSet(charactersIn: "\\/:*?\"<>|").union(.controlCharacters)

    /// The name without blocked characters and without a leading dot or space.
    nonisolated static func allowedName(_ text: String) -> String {
        var cleaned = String(String.UnicodeScalarView(text.unicodeScalars.filter { !blockedCharacters.contains($0) }))
        while cleaned.hasPrefix(".") || cleaned.hasPrefix(" ") { cleaned.removeFirst() }
        return cleaned
    }

    /// The setup's folder name on disk: the typed name with accents simplified (ü -> u, ğ -> g), other non-ASCII and
    /// characters Finder or Windows dislike turned into "-", spaces kept, no leading dot. Spaces in prefix paths are
    /// proven; non-ASCII ones are untested with our Wine build, so the menu name stays as typed and only the folder is plain.
    nonisolated static func folderName(for name: String) -> String {
        // Letters the transforms leave alone (Turkish dotless ı, ß, ø …); trademark signs are dropped, not dashed.
        let letters: [String: String] = ["ı": "i", "İ": "I", "ß": "ss", "ø": "o", "Ø": "O", "æ": "ae", "Æ": "AE",
                                         "œ": "oe", "Œ": "OE", "ł": "l", "Ł": "L", "đ": "d", "Đ": "D", "þ": "th",
                                         "®": "", "™": "", "©": ""]
        var mapped = name
        for (from, to) in letters { mapped = mapped.replacingOccurrences(of: from, with: to) }
        let folded = mapped.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? mapped
        var text = ""
        for scalar in folded.unicodeScalars {
            let c = Character(scalar)
            if scalar.isASCII, c.isLetter || c.isNumber || " -_.,()+&'!".contains(c) { text.append(c) } else { text.append("-") }
        }
        while text.contains("--") { text = text.replacingOccurrences(of: "--", with: "-") }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " -"))
        while text.hasPrefix(".") { text.removeFirst() }
        text = String(text.prefix(80)).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? "Wine setup" : text
    }

    /// The folder New Wine Setup… would make for `name` inside `parent` (it must not exist yet).
    nonisolated static func folder(named name: String, in parent: URL) -> URL {
        parent.appendingPathComponent(folderName(for: name), isDirectory: true)
    }
}

// MARK: Moving over the old separate setups

@MainActor
enum WineSetupMigration {
    /// Once per start: games on "Separate for this game" get a named setup in place (no files move), and folders in
    /// Separate Prefixes that no game uses are listed too, so Settings shows them and they can be removed.
    static func run(_ library: GameLibrary) {
        let store = WineSetupStore.shared
        var list = store.all()
        var changed = false
        func known(_ url: URL) -> Bool { list.contains { $0.url.standardizedFileURL.path == url.standardizedFileURL.path } }
        func version(of url: URL) -> WindowsVersion {
            guard let data = try? Data(contentsOf: url.appendingPathComponent(".mgt-runtimes.json")),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let raw = object["WindowsVersion"] as? String, let version = WindowsVersion(rawValue: raw) else { return .win7 }
            return version
        }
        func unique(_ base: String) -> String {
            let taken = Set(list.map { $0.name.lowercased() })
            if !taken.contains(base.lowercased()) { return base }
            var n = 2
            while taken.contains("\(base) \(n)".lowercased()) { n += 1 }
            return "\(base) \(n)"
        }
        for var game in library.profiles where game.prefixChoice == .separate {
            let url = Paths.separatePrefix(game.separateFolder ?? game.id)
            let setup: WineSetup
            if let existing = list.first(where: { $0.url.standardizedFileURL.path == url.standardizedFileURL.path }) {
                setup = existing
            } else {
                // Separate setups always got the older games' runtimes and Windows 7 (--gog-dependencies full).
                setup = WineSetup(name: unique(game.name.isEmpty ? "Wine setup" : game.name), folder: url.path,
                                  type: .games32, windowsVersion: version(of: url))
                list.append(setup)
            }
            game.prefixChoice = .custom
            game.wineSetupID = setup.id
            library.save(game)
            changed = true
            Engine.shared.report("Wine setups: \(game.name) now uses “\(setup.displayName)” (\(url.path))")
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Paths.separatePrefixes.path)) ?? []
        for name in names.sorted() where !name.hasPrefix(".") {
            let url = Paths.separatePrefixes.appendingPathComponent(name, isDirectory: true)
            guard !known(url) else { continue }
            list.append(WineSetup(name: unique(name), folder: url.path, type: .games32, windowsVersion: version(of: url)))
            changed = true
        }
        if changed { store.save(list) }
    }
}

