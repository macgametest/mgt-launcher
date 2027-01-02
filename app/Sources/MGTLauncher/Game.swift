import Foundation

/// Which graphics backend a game uses. Stored as "automatic", "mullion", "kosmickrisp", "custom:<driver folder>" …
enum DriverChoice: Hashable, Codable {
    /// The app picks: see Automatic.
    case automatic
    /// MGT DXMT (drivers/mgt-dxmt): Direct3D 10, 11 and 12 on Metal; Automatic's choice where D3DMetal is not used.
    case mgtDXMT
    /// Debug builds only since 2026-12-22: MGT DXMT took its place.
    case mullion
    /// Apple's D3DMetal (Game Porting Toolkit): Direct3D 11 and 12, 64-bit games; Automatic's first choice for them.
    /// Debug builds only, until a release with it is decided.
    case d3dMetal
    case wineD3D
    /// DXVK on the custom KosmicKrisp. Only ever chosen by hand, never by Automatic.
    case dxvkKosmicKrisp
    /// DXVK on a locally built MoltenVK. Debug builds only, like DXVK on KosmicKrisp.
    case dxvkMoltenVK
    /// MTLd3D: Direct3D 8 (32-bit games) and 9 (32-bit and 64-bit) on Metal.
    case mtld3d
    case kosmicKrisp
    /// 3Shain's DXMT (Mullion's origin), Direct3D 10/11 and its alpha Direct3D 12 on Metal, with DLSS for Direct3D 11
    /// games, to compare a game with Mullion. Debug builds only (graphics/dxmt), never picked by Automatic.
    case dxmt
    /// MGT Kiln: our Vulkan driver on Metal for id Tech's Vulkan games (graphics/mgt-kiln; once the trial driver idtech-metal).
    /// It took the place of MoltenVK (id Tech): "moltenvk" and "custom:idtech-metal" records read as this one.
    case kiln
    /// Detroit: Become Human's own KosmicKrisp build (graphics/kosmickrisp-detroit). In every build since 2026-11-21;
    /// offered only where a profile allows it.
    case kosmicKrispDetroit
    /// MGT Orbit (graphics/mgt-orbit, drivers/mgt-orbit): MGT Kiln with what Kitten Space Agency needs, a driver of its own,
    /// so that its changes never touch MGT Kiln's games. Offered only where a profile allows it.
    case mgtOrbit
    case custom(String)

    init(rawValue: String) {
        switch rawValue {
        case "automatic": self = .automatic
        // "Mullion-Next", the debug builds' newer Mullion, became Mullion on 2026-12-02: its games stay on that code
        // A copy of the app without Mullion (release builds) runs its games on MGT DXMT.
        case "mullion", "custom:Mullion-Next": self = GraphicsRuntime.hasMullion || !GraphicsRuntime.hasMGTDXMT ? .mullion : .mgtDXMT
        case "mgt-dxmt": self = .mgtDXMT
        case "d3dmetal": self = .d3dMetal
        // The trial driver of 2026-12-12 in the Drivers folder: the same files, now the app's own
        case "custom:D3DMetal 4.0b4" where GraphicsRuntime.hasD3DMetal: self = .d3dMetal
        // "zink", a debug trial of OpenGL on KosmicKrisp, went on 2026-12-14: its games are OpenGL games
        case "wined3d", "zink": self = .wineD3D
        case "dxvk-kosmickrisp": self = .dxvkKosmicKrisp
        case "dxvk-moltenvk": self = .dxvkMoltenVK
        case "mtld3d": self = .mtld3d
        // "kosmickrisp-latest", the debug builds' unpatched newer Mesa, went when KosmicKrisp itself moved to it (2026-12-14)
        case "kosmickrisp", "kosmickrisp-latest": self = .kosmicKrisp
        case "dxmt": self = .dxmt
        case "kiln", "moltenvk", "custom:idtech-metal": self = .kiln
        // "moltenvk-detroit", Detroit's other driver, went on 2026-12-23
        case "kosmickrisp-detroit", "moltenvk-detroit": self = .kosmicKrispDetroit
        // "ksa-metal", the native Mac port's driver, and "ksa-kiln", MGT Orbit's trial, went on 2026-12-26
        case "mgt-orbit", "ksa-metal", "ksa-kiln": self = .mgtOrbit
        // "mgt-proton", "mgt-highball" and "vkd3d-moltenvk" (VKD3D-Proton, gone since 2026-12-13) read as Automatic
        default:
            if rawValue.hasPrefix("custom:") {
                self = .custom(String(rawValue.dropFirst("custom:".count)))
            } else {
                self = .automatic
            }
        }
    }

    var rawValue: String {
        switch self {
        case .automatic: return "automatic"
        case .mgtDXMT: return "mgt-dxmt"
        case .mullion: return "mullion"
        case .d3dMetal: return "d3dmetal"
        case .wineD3D: return "wined3d"
        case .dxvkKosmicKrisp: return "dxvk-kosmickrisp"
        case .dxvkMoltenVK: return "dxvk-moltenvk"
        case .mtld3d: return "mtld3d"
        case .kosmicKrisp: return "kosmickrisp"
        case .dxmt: return "dxmt"
        case .kiln: return "kiln"
        case .kosmicKrispDetroit: return "kosmickrisp-detroit"
        case .mgtOrbit: return "mgt-orbit"
        case .custom(let name): return "custom:\(name)"
        }
    }

    init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Direct3D and OpenGL backends; the rest are Vulkan drivers.
    /// Mullion's own settings: DLSS, MetalFX upscaling.
    var isMullion: Bool { self == .mullion }
    var isD3DMetal: Bool { self == .d3dMetal }
    var isDirect3D: Bool { isMullion || self == .mgtDXMT || isD3DMetal || self == .dxmt || self == .wineD3D || isDXVK || isMTLd3D }
    var isMTLd3D: Bool { self == .mtld3d }

    var isDXVK: Bool { self == .dxvkKosmicKrisp || self == .dxvkMoltenVK }

    var isCustom: Bool {
        if case .custom = self { return true }
        return false
    }

    var customName: String? {
        if case .custom(let name) = self { return name }
        return nil
    }
}

enum DisplayMode: String, Codable, CaseIterable, Identifiable {
    case windowed, borderless, fullscreen

    var id: String { rawValue }

    var title: String {
        switch self {
        case .windowed: return "Windowed"
        case .borderless: return "Borderless"
        case .fullscreen: return "Fullscreen"
        }
    }

    /// In the game window's Window mode menu.
    var playTitle: String {
        switch self {
        case .windowed: return "Window"
        case .borderless: return "Borderless window"
        case .fullscreen: return "Full screen"
        }
    }

    /// The engine's --display value.
    var engineValue: String {
        switch self {
        case .windowed: return "window"
        case .borderless: return "borderless"
        case .fullscreen: return "fullscreen"
        }
    }
}

/// Engine profiles: games whose command-line options (display mode, skip intro, dev mode) MGT Launcher knows.
/// The raw value is passed to launch.py as --profile; DOOM (2016) keeps its original --game path.
enum BuiltInGame: String, Codable, CaseIterable {
    case doom2016
    case doomEternal = "doometernal"
    case wolfenstein2
}

// MARK: Stores and profiles

enum Store: String, Codable, CaseIterable, Identifiable {
    case gog, epic, amazon, xbox

    /// Amazon Games (nile). Off hides every Amazon item; installed Amazon games still launch as plain games.
    static let amazonEnabled = true
    /// The stores the app offers: sign-in, install windows, menus. Xbox (experimental) only when the app carries
    /// the Xbox pack (XboxSupport.available, build_app.sh MGT_XBOX=1).
    static var offered: [Store] {
        allCases.filter { ($0 != .amazon || amazonEnabled) && ($0 != .xbox || XboxSupport.available) }
    }

    var id: String { rawValue }
    var title: String {
        switch self {
        case .gog: return "GOG"
        case .epic: return "Epic Games"
        case .amazon: return "Amazon Games"
        case .xbox: return "Xbox"
        }
    }
    /// In menus and sentences: "Install from Epic…".
    var short: String {
        switch self {
        case .gog: return "GOG"
        case .epic: return "Epic"
        case .amazon: return "Amazon"
        case .xbox: return "Xbox"
        }
    }
    var badge: String {
        switch self {
        case .gog: return "GOG"
        case .epic: return "EPIC"
        case .amazon: return "AMAZON"
        case .xbox: return "XBOX"
        }
    }
    var source: GameSource {
        switch self {
        case .gog: return .gog
        case .epic: return .epic
        case .amazon: return .amazon
        case .xbox: return .xbox
        }
    }
}

/// A game's identity in one store. For GOG `id` is the downloadable product id; for Epic it is the
/// Legendary app name.
struct StoreRef: Codable, Hashable {
    var store: Store
    var id: String
    var catalogId: String?
    var namespace: String?
    var free: Bool?
    var url: String?
}

enum DefaultDriverRule: String, Codable {
    case kosmicKrispIfAvailable = "kosmickrisp-if-available"
    /// MGT Kiln; KosmicKrisp when this copy of the app has none. "moltenvk" (MoltenVK (id Tech), gone) reads as it.
    case kiln
    case moltenVK = "moltenvk"
    case kosmicKrisp = "kosmickrisp"
    /// Detroit's own driver (graphics/kosmickrisp-detroit); KosmicKrisp when this copy of the app has none.
    case kosmicKrispDetroit = "kosmickrisp-detroit"
    /// MGT Orbit (graphics/mgt-orbit); MGT Kiln when this copy of the app has none.
    case mgtOrbit = "mgt-orbit"
    /// Direct3D 8 and 9 on Metal; Wine Direct3D when this copy of the app has no MTLd3D.
    case mtld3d
    /// An OpenGL game: Wine Direct3D's OpenGL, which is WineMetalGL.
    case wineMetalGL = "winemetalgl"
    /// Direct3D 10/11/12 on MGT DXMT; Wine Direct3D when this copy of the app has none.
    case mgtDXMT = "mgt-dxmt"
    /// Mullion; MGT DXMT when this copy of the app has no Mullion.
    case mullion
    /// Apple's D3DMetal; MGT DXMT when this copy of the app has none, or where Automatic does not use it yet (macOS 26).
    case d3dMetal = "d3dmetal"

    /// The driver this rule picks.
    var choice: DriverChoice {
        switch self {
        case .kiln, .moltenVK: return GraphicsRuntime.hasKiln ? .kiln : .kosmicKrisp
        case .kosmicKrispDetroit: return GraphicsRuntime.hasKosmicKrispDetroit ? .kosmicKrispDetroit : .kosmicKrisp
        case .mgtOrbit: return GraphicsRuntime.hasMGTOrbit ? .mgtOrbit : DefaultDriverRule.kiln.choice
        case .mtld3d: return GraphicsRuntime.hasMTLd3D ? .mtld3d : .wineD3D
        case .wineMetalGL: return .wineD3D
        case .mgtDXMT: return GraphicsRuntime.hasMGTDXMT ? .mgtDXMT : .wineD3D
        case .mullion: return GraphicsRuntime.hasMullion ? .mullion : DefaultDriverRule.mgtDXMT.choice
        case .d3dMetal: return GraphicsRuntime.hasD3DMetal && ApplesParts.isAutomatic ? .d3dMetal : DefaultDriverRule.mgtDXMT.choice
        case .kosmicKrisp, .kosmicKrispIfAvailable:
            return .kosmicKrisp
        }
    }
}

/// A renderer the game itself offers, declared in its profile (e.g. DOOM (2016) runs Vulkan or OpenGL).
/// The game window offers the profile's renderers when there are two or more; the first is the default. A single one
/// is not offered, but its start options still apply (DOOM (2016): Vulkan).
struct ProfileRenderer: Codable, Hashable {
    var id: String
    /// What the game window calls it ("Vulkan", "OpenGL").
    var title: String
    /// The program to start instead of the game's own, in the same folder ("DOOMx64.exe"); nil keeps the game's.
    var exe: String?
    /// Start options added before the user's launch arguments.
    var arguments: String?
    /// The graphics Automatic picks with this renderer.
    var driver: DefaultDriverRule
}

enum ProfileStatus: String, Codable {
    case tested
    case testedKnownIssues = "tested-known-issues"
    case untested
    case custom
    /// Confirmed working with the profile's default driver.
    case works

    var label: String {
        switch self {
        case .works: return "Works"
        case .tested: return "Tested"
        case .testedKnownIssues: return "Tested · known issues"
        case .untested: return "Untested"
        case .custom: return "Custom"
        }
    }
}

enum GameExtra: String, Codable {
    case skipIntro, devMode
}

/// A profile's launch-argument shortcut. Checking it writes `args` into the game's Arguments field.
struct ArgPreset: Codable, Hashable, Identifiable {
    var title: String
    var args: String
    var note: String?

    var id: String { title }
    var tokens: [String] { args.split(separator: " ").map(String.init) }
}

/// One backend's result on one Mac, recorded in a bundled profile by the maintainer.
struct TestedResult: Codable, Hashable {
    var backend: String
    var result: String
    var mac: String?
    /// The copy it was tested with (Store's name), the day, and a word about this graphics choice.
    var store: String?
    var date: String?
    var note: String?
}

/// A game that no longer works and can't be repaired, said by the maintainer beside its result: what was known stays.
/// Nothing is locked by it; installing and starting ask first.
struct BrokenMark: Codable, Hashable {
    var reason: String
    /// The day it was seen (2027-01-02).
    var since: String
    /// Only this store's copy (Store's name); nil: every copy.
    var store: String?
    var gameVersion: String?
    /// What it was seen with ("macOS 27.2, build 1032").
    var app: String?

    /// "Broken since 2 Jan 2027: the game's servers are closed."
    var line: String { "Broken since \(ProfileDay.text(since)): \(reason)" }
}

/// A profile's days are written 2027-01-02.
enum ProfileDay {
    private static func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    static var today: String { formatter().string(from: Date()) }

    /// "2 Jan 2027"; what can't be read as a day stays as it is. (A time may follow the day.)
    static func text(_ day: String) -> String {
        guard let date = formatter().date(from: String(day.prefix(10))) else { return day }
        let shown = formatter()
        shown.dateFormat = "d MMM yyyy"
        return shown.string(from: date)
    }
}

/// A variable set only while this game runs, optionally only with one driver ("whenDriver").
/// Values may use {gameFolder} (the exe's folder), {setupCache} (a folder for a driver's own cache inside the game's
/// Wine setup, outside Windows' drive), {resources} (the app's Resources folder) and {resourcesWindows} (the same as
/// Windows programs see it, Z:\...).
/// A profile's switchable parts (BundledProfile.optionalParts), in the profile's own words.
struct OptionalParts: Codable, Equatable {
    var title: String
    var hint: String
    var variables: [String]
}

struct ProfileVariable: Codable, Hashable {
    var name: String
    var value: String
    var whenDriver: String?
    /// Only for the copy from this store (Store's name: "gog", "epic", "amazon", "xbox").
    var whenStore: String?
    /// Only while the installed game is this version (a game installed by its own installer, GameInstaller's record):
    /// parts made for one game version, such as Kitten Space Agency's add-on, stay off after a game update.
    var whenGameVersion: String?
}

/// A game's own settings file that holds its window mode, as a profile declares it. The file is a list of
/// XML-like elements with attributes (`<Screen FullScreen="false" Width="2560" Height="1440" />`).
struct GameSettingsFile: Codable, Equatable {
    /// Relative to the Windows user folder (Documents is the Mac's Documents).
    var path: String
    /// The element that holds the window mode and size, e.g. "Screen".
    var element: String
    /// The attribute for the window mode, e.g. "FullScreen".
    var modeAttribute: String
    /// The attribute value for each mode: keys "windowed", "borderless", "fullscreen".
    var modes: [String: String]
    /// Size attributes, written on a first start (no file yet) so the window fits the screen.
    var widthAttribute: String?
    var heightAttribute: String?
}

/// A profile shipped inside the app (Contents/Resources/Profiles/<id>.json). Never modified on disk;
/// user changes are layered on top as overrides.
struct BundledProfile: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var order: Int
    var engineProfile: BuiltInGame?
    var stores: [StoreRef]
    /// The program MGT Launcher starts, with its place in the game's folder ("bin/x64_dx12/witcher3.exe"). The place says
    /// where the game's own folder is (ProfileMatcher); a program found elsewhere is still this one by its name.
    var mainProgram: String?
    var exeNames: [String]
    /// Its programs whose name no other game has: one of them alone says which game it is.
    var clearPrograms: [String]?
    /// The game's programs with their roles, for matching (ProfileMatcher) and for finding the game behind a starter
    /// (GameAnalyzer). `exeNames` stays what an installed game is found, started and seen running by. Unset: `exeNames`.
    var programs: [ProfileProgram]?
    /// Store launchers that have this game: "<the launcher's profile id>/<its id for the game>".
    var launcherGames: [String]?
    /// Other titles stores sell the game under (the profile's `name` always counts). Matching ignores case,
    /// punctuation, ™/® and a trailing platform tag such as "(PC)" (GameLibrary.titleKey).
    var titles: [String]?
    /// Titles that another game has too ("Need for Speed", "DOOM"): this game is sold under them, but one of them alone only
    /// offers the profile.
    var sharedTitles: [String]?
    /// The developers' own names for the game in its files: Unreal's project folder ("Sandfall"), Unity's product
    /// (GameFolderLook.projectName). The same in every store's copy, so one of them says which game it is.
    var projectNames: [String]?
    /// More names the toolbar's search finds the game by: short names the store or the game itself uses ("GTA V"),
    /// from store metadata, never guesses (GameSearch; initials need no entry here).
    var searchNames: [String]?
    var defaultDriver: DefaultDriverRule
    var displayMode: DisplayMode
    var launchArguments: String
    var extras: [GameExtra]
    var saveHints: [String]
    var status: ProfileStatus
    var note: String
    var checkedByDefault: Bool
    var antiCheat: Bool?
    /// Exe folder names (Epic FolderName and common variants) that tell e.g. the demo from the full game.
    var folderNames: [String]?
    /// Bundled drivers this profile offers besides KosmicKrisp and MGT Kiln ("kosmickrisp-detroit").
    var extraDrivers: [String]?
    var environment: [ProfileVariable]?
    /// The game's own shader cache folder, relative to the game folder ("ShaderCache"). Games with it get
    /// one cache per Vulkan driver (DriverCaches).
    var gameShaderCache: String?
    /// Set when no launch option for the screen mode is known: the Display control is disabled and this is shown.
    var displayModeNote: String?
    /// Two-line version of `note` under the cover when the full text moves elsewhere (Cache & Fixes sheet).
    var shortNote: String?
    /// The game's graphics are prepared by an offline build before its first start (OfflineShaderBuild): the name of
    /// the folder in Resources with the build's script, tools and lists ("detroit").
    var offlineShaderBuild: String?
    var argPresets: [ArgPreset]?
    var testedResults: [TestedResult]?
    var communitySummary: String?
    /// The game keeps its window mode only in its own settings file: Window mode sets it there (GameSettingsFile.swift).
    var settingsFile: GameSettingsFile?
    /// An optional mod the game window offers as a switch, off by default (GameMods.swift).
    var gameMod: GameMod?
    /// Renderers the game itself offers (see ProfileRenderer); the first is the default.
    var renderers: [ProfileRenderer]?
    /// The graphics the game runs with (DriverChoice raw values). When set, any other choice is marked in the
    /// Graphics menu and warns before Play (GraphicsSupport); a custom Vulkan driver is not judged.
    var graphics: [String]?
    /// The game comes as one installer file from its maker: File › Install <name>… installs and updates it by itself,
    /// inside a Wine setup of its own (GameInstaller).
    var installer: ProfileInstaller?
    /// Release builds: the only graphics this game's menu offers and runs with. Debug builds offer everything, unless
    /// `releaseGraphicsInDebug` limits them too (a game that runs on its own driver only: Kitten Space Agency). A first
    /// step; how games are limited in general is still to be designed.
    var releaseGraphics: [String]?
    var releaseGraphicsInDebug: Bool?

    /// Files of the app (paths in Resources) put into the game's own Wine setup's system32 before each start, when they
    /// differ: the placeholder Wine needs to load a builtin module of the game's own (Kitten Space Agency's ksabridge).
    /// Only for a game in a setup reserved for it (GameInstaller).
    var setupSystemFiles: [String]?
    /// Parts of the game's start the game window can switch off (on by default): the switch's text, and the profile
    /// variables it leaves out when off (Kitten Space Agency: MGT Orbit's add-on and the bridge it uses).
    var optionalParts: OptionalParts?
    /// The Windows PC the game is given (an id of resources/WindowsPCs/pcs), and the Windows version and machine name
    /// it sees when they differ from the defaults.
    var windowsPC: String?
    var windowsVersion: String?
    var machineName: String?
    /// DLSS is on unless the user turns it off (DOOM Eternal and Youngblood on MGT Kiln, with the high-end NVIDIA PC).
    var nvidiaDLSS: Bool?
    /// What Automatic runs its 64-bit x86 code on: "crossarchitecture" or "fex" (Translator). Unset: the app's rule.
    var translator: String?
    /// Where the game keeps its shader caches unless the user chooses (CacheLocation: "shared", "gameFolder"); for
    /// games with large ones. Unset: the shared folder.
    var cacheLocation: String?
    /// The ways this game runs, the recommended one first (ProfileOption): at most three, each with a reason. Unset: the
    /// settings above are the only one.
    var options: [ProfileOption]?
    /// The first build of MGT Launcher the game runs on; Play says so on an older one.
    var minBuild: Int?
    /// It runs on older builds too, but better from this one.
    var betterWith: Int?
    /// The day the game came into the tested games, and the day the profile was last changed (2027-01-02).
    var added: String?
    var updated: String?
    /// The game no longer works (BrokenMark).
    var broken: BrokenMark?
    /// "Allow 4 GB of memory" is on unless the user turns it off: a 32-bit program without the large address aware
    /// flag that runs out of its 2 GB (Ubisoft Connect's browser).
    var largeAddressAware: Bool?

    func store(_ store: Store) -> StoreRef? { stores.first { $0.store == store } }

    /// The mark, when it is for the copy from `store` (nil: a copy from no store, or the profile itself).
    func broken(for store: Store?) -> BrokenMark? {
        broken.flatMap { $0.store == nil || $0.store == store?.rawValue ? $0 : nil }
    }

    /// The store whose copy a result was made with: named in it, else the profile's only store.
    func testedStore(_ result: TestedResult) -> Store? {
        result.store.flatMap(Store.init(rawValue:)) ?? (stores.count == 1 && launcherGames == nil ? stores[0].store : nil)
    }

    /// The programs matching goes by.
    var matchingPrograms: [ProfileProgram] {
        programs ?? exeNames.map { ProfileProgram(name: $0, role: GameAnalyzer.isStarterName($0) && installer == nil ? .starter : .game) }
    }

    /// The game as the profile defines it, before any user changes.
    var defaults: Game {
        var game = Game(id: id, name: name, builtin: engineProfile)
        game.driver = .automatic
        game.displayMode = displayMode
        game.launchArguments = launchArguments
        game.gogID = store(.gog)?.id
        game.epicAppName = store(.epic)?.id
        game.amazonID = store(.amazon)?.id
        game.xboxID = store(.xbox)?.id
        game.order = order
        game.source = stores.first?.store.source ?? .folder
        game.windowsPC = windowsPC
        game.windowsVersion = windowsVersion
        game.machineName = machineName
        game.nvidiaDLSS = nvidiaDLSS ?? false
        game.largeAddressAware = largeAddressAware ?? false
        return game
    }
}

/// Where a game's files come from. Folder games are never updated by MGT Launcher.
enum GameSource: String, Codable, CaseIterable, Identifiable {
    case gog, epic, amazon, xbox, folder

    var id: String { rawValue }
    var title: String { store?.title ?? "Folder on disk" }
    var store: Store? {
        switch self {
        case .gog: return .gog
        case .epic: return .epic
        case .amazon: return .amazon
        case .xbox: return .xbox
        case .folder: return nil
        }
    }
}

/// Which Wine setup (Wine prefix) a game runs in: one of the two shared ones or a custom one (Game.wineSetupID).
/// `separate` is the old per-game setup, moved over to a named custom setup at start (WineSetupMigration).
enum PrefixKind: String, Codable, CaseIterable, Identifiable {
    case older, newer, separate, custom

    var id: String { rawValue }
    static let shared: [PrefixKind] = [.older, .newer]
    var title: String {
        switch self {
        case .older: return "Shared · Win7 · 32-bit games"
        case .newer: return "Shared · Win10 · 64-bit games"
        case .separate: return "Separate setup"
        case .custom: return "Custom Wine setup"
        }
    }
}

// MARK: Game

/// One library entry: a bundled profile with the user's changes, or a custom profile.
struct Game: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    /// Engine profile for known command-line options (nil for generic games).
    var builtin: BuiltInGame?
    var exePath: String = ""
    var driver: DriverChoice = .automatic
    var displayMode: DisplayMode = .windowed
    var launchArguments: String = ""
    var coverFile: String?
    /// The user chose MGT's own cover in Look Up Cover: no cover is looked up for this game until another is chosen.
    var ownCover: Bool = false
    var gogID: String?
    var lastPlayed: Date?
    var order: Int = 1000

    // Run 2
    var source: GameSource = .folder
    var epicAppName: String?
    /// Amazon Games product id (nile's game id).
    var amazonID: String?
    /// Xbox store product id (9PHFTS44F99K), from the game's MicrosoftGame.config.
    var xboxID: String?
    var epicLaunchWithLogin: Bool = true
    /// No longer used (no automatic backups); kept so existing game files still load.
    var backupBeforeLaunch: Bool = true
    var lastBackup: Date?
    /// Extra save folders relative to the prefix user folder ("Saved Games/Studio/Game").
    var saveOverrides: [String] = []
    /// For custom profiles made from a bundled one ("Duplicate as Custom Profile").
    var basedOn: String?
    /// The chosen option of its profile, when several have the graphics chosen in Graphics (ProfileOption.id).
    var profileOption: String?
    /// What the game took over from that profile (Game.take); nil: linked before builds had it, or not linked.
    var profileValues: ProfileValues?
    /// The game was installed and then uninstalled in a way that clears its program: it stays in the library until the
    /// user removes it (GameLibrary.isUsed).
    var wasInstalled: Bool?
    /// The user chose a custom profile although a bundled one matched: never linked to it at start-up.
    var notLinked: Bool?
    var created: Date?
    /// The user's own extra variables (Advanced). Profile variables are applied first.
    var extraEnvironment: [String: String] = [:]
    /// The user's Wine DLL overrides (Advanced), added after the launcher's own: "dinput8=n,b;xinput1_3=n".
    var dllOverrides: String = ""
    /// Hi Res Display: the game sees the display's full pixel size (Wine's Retina mode, set per launch).
    var hiResDisplay: Bool = false
    /// More display options (game window). Play's window mode: nil keeps the game's own setting.
    var playDisplay: DisplayMode?
    /// The display it opens on, on a Mac with several; nil: the main one.
    var openOn: GameDisplay?
    /// Full screen takes over the display (Wine's CaptureDisplaysForFullscreen, set per launch).
    var fullscreenTakeover: Bool = false
    /// MetalFX upscaling (MGT DXMT and Mullion: Direct3D 10/11; MGT Detroit): the factor, nil = off.
    var metalFXScale: Double?
    /// The switches of D3DMetal and MGT DXMT (GraphicsOption); a value typed in Variables wins. Each driver has its own
    /// choices. Frames a second at most, nil = no limit: on D3DMetal, and on MGT DXMT.
    var frameLimit: Int?
    var dxmtFrameLimit: Int?
    /// The game is told that the graphics card has no ray tracing: on D3DMetal, and on MGT DXMT.
    var rayTracingOff: Bool = false
    var dxmtRayTracingOff: Bool = false
    /// Direct3D 12 without Metal 4.
    var metal4Off: Bool = false
    /// The user's choice of Hide Wine; nil: on, but not where anti-cheat is known (HideWine).
    var hideWine: Bool?
    /// The Metal HUD for this game; nil follows Settings.
    var metalHUD: Bool?
    /// DLSS on Mullion or D3DMetal: the game is shown an NVIDIA GPU and DLSS runs on MetalFX (launch.py --nvidia-dlss).
    var nvidiaDLSS: Bool = false
    /// A 32-bit game without the large address aware flag gets 4 GB of memory (WINE_LARGE_ADDRESS_AWARE=1, Wine patch 1011).
    var largeAddressAware: Bool = false
    /// MSync (Wine's fast waits and signals) is on for every game; true turns it off for this game only (WINEMSYNC=0).
    var msyncOff: Bool = false
    /// What runs the game's 64-bit x86 code: nil is Automatic, else "crossarchitecture" or "fex" (Translator).
    var translator: String?
    /// Debug builds: the Wine this game runs on instead of its setup's (WineRuntimes.root(_:): "app", "xbox" or a Wine
    /// folder in Application Support/MGT Launcher); nil runs it on its setup's Wine. For comparisons only.
    var debugWine: String?
    /// MTLd3D saves its compiled shaders (mtld3d_shaders.bin in the game's cache folder, ShaderCaches) for every game; true turns that off.
    var mtld3dCacheOff: Bool = false
    /// Where the game keeps its shader caches (CacheLocation); nil follows the profile, else the shared folder.
    var cacheLocation: String?
    /// The profile's optional mod (GameMods.swift) in this game's folder; off by default.
    var gameModOn: Bool = false
    /// The profile's optional parts switched off in the game window (BundledProfile.optionalParts); on by default.
    var optionalPartsOff: Bool = false
    /// The id of the profile renderer chosen in the game window; nil is the profile's first (ProfileRenderer).
    var renderer: String?
    /// Epic cloud saves for this game: nil follows Settings > General > Sync Epic cloud saves.
    var cloudSync: Bool?
    /// "Detroit needs MGT Detroit" was shown once.
    var driverWarningShown: Bool = false
    /// Debug builds: the logging layer records every pipeline the game creates (Logs/vkrec-*.jsonl), for the list of
    /// an offline shader build.
    var recordPipelines: Bool = false
    /// The Windows PC the game sees (WindowsPC.swift); nil: the default PC of the Windows PCs window.
    var windowsPC: String?
    /// This game's own values in place of its PC's (WindowsPCField's keys; "" is the default).
    var windowsPCCustom: [String: String] = [:]
    /// This game's own values over the NVIDIA DLSS PC, which it gets while DLSS is on (WindowsPCStore.usesDLSSPC).
    var dlssPCCustom: [String: String] = [:]
    /// A store launcher only: the Windows PC its games get when they have none of their own (the launcher tab's
    /// Settings, "PC settings"); nil: Wine default. Never the launcher's own PC, and never groups or variables.
    var gamesWindowsPC: String?
    /// This game's Windows version (winxp ... win11; Wine's per-program setting); nil: the Wine setup's.
    var windowsVersion: String?
    /// This game's machine name (Windows computer name, set when its Wine session starts); nil: MGT-PC.
    var machineName: String?
    /// Variables of the game's profile turned off for this game (the Advanced section's switches).
    var profileVariablesOff: [String] = []
    /// The user's choice in Advanced; nil is Automatic.
    var prefixChoice: PrefixKind?
    /// What Automatic chose at the game's first launch, so an updated exe cannot move its saves.
    var prefixLock: PrefixKind?
    /// The old separate setup's folder in Separate Prefixes ("<name> <n>"); read once by WineSetupMigration.
    var separateFolder: String?
    /// The custom Wine setup (WineSetupStore) when prefixChoice is .custom.
    var wineSetupID: String?
    /// The folder MGT Launcher installed this game into (GOG or Epic install window); only these can be uninstalled.
    var installFolder: String?
    /// A game a store launcher installed (StoreLaunchers): the launcher's library id. The game shows in the launcher's
    /// tab, runs in the launcher's Wine setup and is started through the launcher.
    var startsThrough: String?
    /// The launcher's own name for that game (its key in the launcher's records).
    var launcherGameID: String?
    /// The game's folder (Mac path), for a launcher that records no program per game (Ubisoft Connect): the tile
    /// starts the launcher's own starter with the game's id, and the game is told by the programs in this folder.
    var launcherGameFolder: String?
    /// The game's main program as its launcher records it, when the tile starts another one (Rockstar's Play*.exe).
    var launcherProgram: String?
    /// The game's install folder (Mac path) as its launcher records it, for a tile that starts the game's own program:
    /// that program can be some folders down, and the game's other programs elsewhere in the folder. Apart from
    /// launcherGameFolder, which says that the tile starts the launcher's program.
    var launcherInstallFolder: String?
    /// A new game whose files were not looked at yet for its DLSS default (GameNotes). Games of earlier builds never
    /// have it: "off" and "never chosen" are saved the same way.
    var dlssDefaultOpen: Bool = false
    /// When the game's launcher took the game out of its records (uninstalled; profile `removeUninstalled`): the tile
    /// is hidden, its settings kept. The same game installed again brings the tile back with them.
    var launcherRemoved: Date?
    /// The code the game's launcher starts it by, from the launcher's own catalog (Battle.net's "OSI", profile
    /// `launchCodes`): the tile asks the open launcher to start the game with it. The tile's program stays the game's.
    var launcherLaunchCode: String?

    /// Takes the fields the app manages (not the game window) from `stored`, so an open game window
    /// never writes back an older shader cache state.
    mutating func keepAppState(from stored: Game) {
        driverWarningShown = stored.driverWarningShown
        // Set by Covers when a cover is chosen or the user goes back to MGT's own.
        ownCover = stored.ownCover
        prefixLock = stored.prefixLock
        separateFolder = stored.separateFolder
        installFolder = stored.installFolder
        launcherInstallFolder = stored.launcherInstallFolder
        launcherRemoved = stored.launcherRemoved
        launcherLaunchCode = stored.launcherLaunchCode
        // Set in the launcher tab's Settings only.
        gamesWindowsPC = stored.gamesWindowsPC
        // The DLSS default came while a window was open: it is taken in, unless something was chosen there.
        if dlssDefaultOpen, !stored.dlssDefaultOpen {
            if !nvidiaDLSS, windowsPC == nil, windowsPCCustom.isEmpty {
                (nvidiaDLSS, windowsPC, windowsPCCustom) = (stored.nvidiaDLSS, stored.windowsPC, stored.windowsPCCustom)
            }
            dlssDefaultOpen = false
        }
        // Set in the Graphics preparation window only (finding 3).
    }

    init(id: String = UUID().uuidString, name: String = "", builtin: BuiltInGame? = nil) {
        self.id = id
        self.name = name
        self.builtin = builtin
    }

    var exeURL: URL? {
        exePath.isEmpty ? nil : URL(fileURLWithPath: exePath)
    }

    /// Whether the game's exe was there when last checked (GameFiles): no disk access, so a sleeping or unplugged
    /// drive never slows the library. Play and Check Games check again.
    var isInstalled: Bool {
        guard !exePath.isEmpty else { return false }
        return GameFiles.shared.isFound(exePath)
    }

    /// 32-bit games share one Wine prefix and 64-bit games another, unless the user chose otherwise.
    var automaticPrefix: PrefixKind {
        if let prefixLock { return prefixLock }
        if !startsByLauncherLink, let exeURL, ExeInspector.inspect(exeURL)?.is64Bit == false { return .older }
        return .newer
    }
    /// The custom setup this game uses, nil for the shared ones. A removed setup reads as Automatic.
    /// An Xbox game without one of its own is in the Xbox games setup: the same rule Play applies
    /// (XboxSupport.wineSetup), so the game window, Show in Finder and the launch never disagree.
    var wineSetup: WineSetup? {
        let chosen = prefixChoice == .custom ? WineSetupStore.lookup(wineSetupID) : nil
        if chosen == nil, source == .xbox, XboxSupport.available,
           let xbox = WineSetupStore.allSetups().first(where: { XboxSupport.isXboxSetup($0) }) { return xbox }
        return chosen
    }
    var prefixKind: PrefixKind {
        if source == .xbox, wineSetup != nil { return .custom }
        if prefixChoice == .custom, wineSetup == nil { return automaticPrefix }
        return prefixChoice ?? automaticPrefix
    }
    var prefixURL: URL {
        switch prefixKind {
        case .newer: return Paths.prefix
        case .older: return Paths.olderPrefix
        case .separate: return Paths.separatePrefix(separateFolder ?? id)
        case .custom: return wineSetup?.url ?? Paths.prefix
        }
    }
    /// What the menus call the setup this game uses.
    var setupName: String { wineSetup?.displayName ?? prefixKind.title }

    // Tolerant decoding: missing keys get defaults, unknown keys are ignored.
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, builtin, exePath, driver, displayMode, launchArguments
        case coverFile, ownCover, gogID = "gogId", lastPlayed, order
        case source, epicAppName, amazonID = "amazonId", xboxID = "xboxId", epicLaunchWithLogin, backupBeforeLaunch, lastBackup
        case saveOverrides, basedOn, profileOption, profileValues, notLinked, created, wasInstalled
        case extraEnvironment, dllOverrides, hiResDisplay, playDisplay, openOn, fullscreenTakeover, metalFXScale, frameLimit, dxmtFrameLimit, rayTracingOff, dxmtRayTracingOff, metal4Off, hideWine, metalHUD, nvidiaDLSS, largeAddressAware, msyncOff, translator, debugWine, mtld3dCacheOff, cacheLocation, gameModOn, optionalPartsOff, renderer, cloudSync, driverWarningShown
        case prefixChoice, prefixLock, separateFolder, wineSetupID, installFolder
        case recordPipelines
        case windowsPC, windowsPCCustom, dlssPCCustom, gamesWindowsPC, windowsVersion, machineName, profileVariablesOff
        case startsThrough, launcherGameID, launcherGameFolder, launcherProgram, launcherInstallFolder, dlssDefaultOpen
        case launcherRemoved, launcherLaunchCode
    }

    /// Keys a bundled profile defines; "Reset to Profile Defaults" removes the user's values for these.
    static let settingKeys: Set<String> = ["name", "driver", "profileOption", "displayMode", "launchArguments", "extraEnvironment", "dllOverrides", "prefixChoice", "wineSetupID", "hiResDisplay",
                                          "playDisplay", "openOn", "fullscreenTakeover", "metalFXScale", "frameLimit", "dxmtFrameLimit", "rayTracingOff", "dxmtRayTracingOff", "metal4Off", "hideWine", "metalHUD", "nvidiaDLSS", "largeAddressAware", "msyncOff", "translator", "mtld3dCacheOff", "cacheLocation", "gameModOn", "optionalPartsOff", "renderer", "recordPipelines", "windowsPC", "windowsPCCustom", "dlssPCCustom", "windowsVersion", "machineName", "profileVariablesOff"]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        builtin = try? c.decodeIfPresent(BuiltInGame.self, forKey: .builtin)
        // Paths inside the data folder are saved relative to it (DataFolderPath); in memory they are full.
        var older = false
        // A store launcher's game on its games drive: saved in the launcher's Windows form (LauncherDrivePath), turned
        // into a Mac path below, once the setup is known.
        let resolvedPath = { (saved: String) in
            LauncherDrivePath.isWindowsForm(saved) ? saved : DataFolderPath.resolved(saved, older: &older)
        }
        exePath = resolvedPath(try c.decodeIfPresent(String.self, forKey: .exePath) ?? "")
        driver = try c.decodeIfPresent(DriverChoice.self, forKey: .driver) ?? .automatic
        displayMode = (try? c.decodeIfPresent(DisplayMode.self, forKey: .displayMode)) ?? .windowed
        launchArguments = try c.decodeIfPresent(String.self, forKey: .launchArguments) ?? ""
        coverFile = try c.decodeIfPresent(String.self, forKey: .coverFile)
        ownCover = try c.decodeIfPresent(Bool.self, forKey: .ownCover) ?? false
        gogID = try c.decodeIfPresent(String.self, forKey: .gogID)
        lastPlayed = try c.decodeIfPresent(Date.self, forKey: .lastPlayed)
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 1000
        source = (try? c.decodeIfPresent(GameSource.self, forKey: .source)) ?? .folder
        epicAppName = try c.decodeIfPresent(String.self, forKey: .epicAppName)
        amazonID = try c.decodeIfPresent(String.self, forKey: .amazonID)
        xboxID = try c.decodeIfPresent(String.self, forKey: .xboxID)
        epicLaunchWithLogin = try c.decodeIfPresent(Bool.self, forKey: .epicLaunchWithLogin) ?? true
        backupBeforeLaunch = try c.decodeIfPresent(Bool.self, forKey: .backupBeforeLaunch) ?? true
        lastBackup = try c.decodeIfPresent(Date.self, forKey: .lastBackup)
        saveOverrides = try c.decodeIfPresent([String].self, forKey: .saveOverrides) ?? []
        basedOn = try c.decodeIfPresent(String.self, forKey: .basedOn)
        profileOption = try c.decodeIfPresent(String.self, forKey: .profileOption)
        profileValues = try? c.decodeIfPresent(ProfileValues.self, forKey: .profileValues)
        wasInstalled = try c.decodeIfPresent(Bool.self, forKey: .wasInstalled)
        notLinked = try c.decodeIfPresent(Bool.self, forKey: .notLinked)
        created = try c.decodeIfPresent(Date.self, forKey: .created)
        extraEnvironment = try c.decodeIfPresent([String: String].self, forKey: .extraEnvironment) ?? [:]
        dllOverrides = try c.decodeIfPresent(String.self, forKey: .dllOverrides) ?? ""
        hiResDisplay = try c.decodeIfPresent(Bool.self, forKey: .hiResDisplay) ?? false
        playDisplay = try? c.decodeIfPresent(DisplayMode.self, forKey: .playDisplay)
        openOn = try? c.decodeIfPresent(GameDisplay.self, forKey: .openOn)
        fullscreenTakeover = try c.decodeIfPresent(Bool.self, forKey: .fullscreenTakeover) ?? false
        metalFXScale = try c.decodeIfPresent(Double.self, forKey: .metalFXScale)
        frameLimit = try c.decodeIfPresent(Int.self, forKey: .frameLimit)
        dxmtFrameLimit = try c.decodeIfPresent(Int.self, forKey: .dxmtFrameLimit)
        rayTracingOff = try c.decodeIfPresent(Bool.self, forKey: .rayTracingOff) ?? false
        dxmtRayTracingOff = try c.decodeIfPresent(Bool.self, forKey: .dxmtRayTracingOff) ?? false
        metal4Off = try c.decodeIfPresent(Bool.self, forKey: .metal4Off) ?? false
        hideWine = try c.decodeIfPresent(Bool.self, forKey: .hideWine)
        metalHUD = try c.decodeIfPresent(Bool.self, forKey: .metalHUD)
        nvidiaDLSS = try c.decodeIfPresent(Bool.self, forKey: .nvidiaDLSS) ?? false
        largeAddressAware = try c.decodeIfPresent(Bool.self, forKey: .largeAddressAware) ?? false
        msyncOff = try c.decodeIfPresent(Bool.self, forKey: .msyncOff) ?? false
        translator = try c.decodeIfPresent(String.self, forKey: .translator)
        debugWine = try c.decodeIfPresent(String.self, forKey: .debugWine)
        mtld3dCacheOff = try c.decodeIfPresent(Bool.self, forKey: .mtld3dCacheOff) ?? false
        cacheLocation = try c.decodeIfPresent(String.self, forKey: .cacheLocation)
        gameModOn = try c.decodeIfPresent(Bool.self, forKey: .gameModOn) ?? false
        optionalPartsOff = try c.decodeIfPresent(Bool.self, forKey: .optionalPartsOff) ?? false
        renderer = try c.decodeIfPresent(String.self, forKey: .renderer)
        cloudSync = try c.decodeIfPresent(Bool.self, forKey: .cloudSync)
        driverWarningShown = try c.decodeIfPresent(Bool.self, forKey: .driverWarningShown) ?? false
        recordPipelines = try c.decodeIfPresent(Bool.self, forKey: .recordPipelines) ?? false
        prefixChoice = try? c.decodeIfPresent(PrefixKind.self, forKey: .prefixChoice)
        prefixLock = try? c.decodeIfPresent(PrefixKind.self, forKey: .prefixLock)
        separateFolder = try c.decodeIfPresent(String.self, forKey: .separateFolder)
        wineSetupID = try c.decodeIfPresent(String.self, forKey: .wineSetupID)
        installFolder = try c.decodeIfPresent(String.self, forKey: .installFolder).map { DataFolderPath.resolved($0, older: &older) }
        windowsPC = try c.decodeIfPresent(String.self, forKey: .windowsPC)
        windowsPCCustom = try c.decodeIfPresent([String: String].self, forKey: .windowsPCCustom) ?? [:]
        dlssPCCustom = try c.decodeIfPresent([String: String].self, forKey: .dlssPCCustom) ?? [:]
        var pcValues = [windowsPCCustom, dlssPCCustom]
        HideWine.takeOver(&hideWine, variables: &extraEnvironment, pcValues: &pcValues)
        (windowsPCCustom, dlssPCCustom) = (pcValues[0], pcValues[1])
        gamesWindowsPC = try c.decodeIfPresent(String.self, forKey: .gamesWindowsPC)
        windowsVersion = try c.decodeIfPresent(String.self, forKey: .windowsVersion)
        machineName = try c.decodeIfPresent(String.self, forKey: .machineName)
        profileVariablesOff = try c.decodeIfPresent([String].self, forKey: .profileVariablesOff) ?? []
        startsThrough = try c.decodeIfPresent(String.self, forKey: .startsThrough)
        launcherGameID = try c.decodeIfPresent(String.self, forKey: .launcherGameID)
        launcherGameFolder = try c.decodeIfPresent(String.self, forKey: .launcherGameFolder).map(resolvedPath)
        launcherProgram = try c.decodeIfPresent(String.self, forKey: .launcherProgram).map(resolvedPath)
        launcherInstallFolder = try c.decodeIfPresent(String.self, forKey: .launcherInstallFolder).map(resolvedPath)
        dlssDefaultOpen = try c.decodeIfPresent(Bool.self, forKey: .dlssDefaultOpen) ?? false
        launcherRemoved = try c.decodeIfPresent(Date.self, forKey: .launcherRemoved)
        launcherLaunchCode = try c.decodeIfPresent(String.self, forKey: .launcherLaunchCode)
        if older { Game.noteOlderPaths(id) }
        if startsThrough != nil {
            let setup = WineSetupStore.lookup(wineSetupID)?.url
            var full = false
            func resolve(_ saved: String?) -> String? {
                guard let saved, !saved.isEmpty else { return saved }
                if saved.hasPrefix("/") { full = true }
                guard LauncherDrivePath.isWindowsForm(saved), let setup else { return saved }
                return LauncherDrivePath.resolved(saved, setup: setup)
            }
            exePath = resolve(exePath) ?? ""
            launcherProgram = resolve(launcherProgram)
            launcherInstallFolder = resolve(launcherInstallFolder)
            launcherGameFolder = resolve(launcherGameFolder)
            // Saved as full Mac paths (before 2026-12-05, or outside the games drive): GameLibrary saves the ones on the
            // games drive once in Windows form.
            if full { Game.noteFullLauncherPaths(id) }
        }
    }

    /// The keys that hold paths: saved relative to the data folder when inside it (GameLibrary.savedForm).
    static let pathKeys = ["exePath", "installFolder", "launcherGameFolder", "launcherProgram", "launcherInstallFolder"]

    /// Games read with full paths saved before paths were relative: GameLibrary saves them once in the new form.
    nonisolated(unsafe) private static var olderPathIDs = Set<String>()
    private static let olderPathLock = NSLock()
    private static func noteOlderPaths(_ id: String) { olderPathLock.lock(); olderPathIDs.insert(id); olderPathLock.unlock() }
    static func takeOlderPathIDs() -> Set<String> {
        olderPathLock.lock(); defer { olderPathLock.unlock() }
        let ids = olderPathIDs
        olderPathIDs = []
        return ids
    }

    /// Store launchers' games read with full Mac paths (GameLibrary saves those on a games drive once in Windows form).
    nonisolated(unsafe) private static var fullLauncherPathIDs = Set<String>()
    private static func noteFullLauncherPaths(_ id: String) { olderPathLock.lock(); fullLauncherPathIDs.insert(id); olderPathLock.unlock() }
    static func takeFullLauncherPathIDs() -> Set<String> {
        olderPathLock.lock(); defer { olderPathLock.unlock() }
        let ids = fullLauncherPathIDs
        fullLauncherPathIDs = []
        return ids
    }
}

/// Presets write their real tokens into the Arguments field, which stays the single source of truth.
enum ArgumentField {
    private static func tokens(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }

    static func contains(_ preset: ArgPreset, in text: String) -> Bool {
        let all = tokens(text), wanted = preset.tokens
        guard !wanted.isEmpty, all.count >= wanted.count else { return false }
        return (0...(all.count - wanted.count)).contains { Array(all[$0..<($0 + wanted.count)]) == wanted }
    }

    static func adding(_ preset: ArgPreset, to text: String) -> String {
        contains(preset, in: text) ? text : (tokens(text) + preset.tokens).joined(separator: " ")
    }

    static func removing(_ preset: ArgPreset, from text: String) -> String {
        var all = tokens(text)
        let wanted = preset.tokens
        var index = 0
        while index + wanted.count <= all.count {
            if Array(all[index..<(index + wanted.count)]) == wanted { all.removeSubrange(index..<(index + wanted.count)) } else { index += 1 }
        }
        return all.joined(separator: " ")
    }
}

extension Game {
    /// This game's id in a store: GOG product id, Legendary app name, Amazon product id.
    func storeID(_ store: Store) -> String? {
        switch store {
        case .gog: return gogID
        case .epic: return epicAppName
        case .amazon: return amazonID
        case .xbox: return xboxID
        }
    }

    mutating func setStoreID(_ store: Store, _ id: String) {
        switch store {
        case .gog: gogID = id
        case .epic: epicAppName = id
        case .amazon: amazonID = id
        case .xbox: xboxID = id
        }
    }
}
