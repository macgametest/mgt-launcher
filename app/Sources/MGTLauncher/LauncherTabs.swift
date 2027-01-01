import AppKit
import SwiftUI

/// What a store launcher's profile says about the games it installs (the installer block's "launcherGames").
/// The first seven fields are read by launch.py (--launcher-games).
struct LauncherGamesSpec: Codable, Equatable {
    /// The registry key of the launcher's setup under which every product has a key of its own. Nil: the launcher's
    /// games are not listed yet (Ubisoft Connect): its tab holds the launcher's own tile only.
    var key: String?
    /// The value of a product's key that holds its folder.
    var folderValue: String?
    /// The product keys that are the launcher's own parts, not games.
    var ownKeys: [String]?
    /// Windows' list of installed programs, where a game's name, main program and version are read.
    var uninstallKey: String?
    var programValue: String?
    var nameValue: String?
    var versionValue: String?
    /// The launcher's own programs never get the Metal HUD.
    var noMetalHUD: Bool?
    /// The letter a new setup's drive for the user's games folder starts with ("G"); chosen at the install, and kept
    /// in the setup (GamesDrive).
    var gamesDrive: String?
    /// The letter of setups made before it could be chosen ("R"): their installed games have it in their paths.
    var oldGamesDrive: String?
    /// A key that also lists other programs: only entries whose values contain these texts are games (value: text).
    var onlyWhen: [String: String]?
    /// A file in each game's folder that names the program the launcher itself starts; it is a new tile's program.
    var installFile: String?
    /// Windows programs outside the launcher's folders that keep its settings (Windows' msiexec.exe, which runs the
    /// steps of the launcher's own updates).
    var ownPrograms: [String]?
    /// Folders directly inside a game's folder with its installer: their programs do not count as the game.
    var installerFolders: [String]?
    /// The tab's title ("Rockstar").
    var tabTitle: String?
    /// Whole words of the launcher's game names and what the stores write instead, for the cover search only.
    /// The tiles keep the launcher's names.
    var coverWords: [String: String]?
    /// One line for the tab while no game is installed, and for the games folder line while none is chosen.
    var emptyText: String?
    var gamesFolderHint: String?
    /// The launcher's own starter program in a game's folder ("Play*.exe"): a new game's tile starts it instead of
    /// the game's main program, when exactly one file fits.
    var starterPattern: String?
    /// The launcher's own main program ("Launcher.exe") and how many seconds it must have been running before a game
    /// is handed to it (default 10). A game played with the launcher closed waits for that: the launcher is started
    /// by itself first, so it stays open when the game ends (started for a game, Rockstar's launcher closes with it).
    var mainProgram: String?
    var readySeconds: Double?
    /// The launcher can be kept out of the way while its games are played: only its main window, and only when a
    /// game's Play started the launcher, is minimized once, when that window first shows. A launcher already open is left as the
    /// user has it, before, during and after the game; its other windows ("Connecting", sign-in) are never touched.
    /// `windowPrograms`: parts of the program paths of the launcher's windows ("\\Rockstar Games\\Launcher\\");
    /// `mainWindow`: the main window's exact title and/or class. Without a main window the switch is not offered.
    /// The user's switch is on the tab.
    var minimizeForGames: Bool?
    var windowPrograms: [String]?
    var mainWindow: MainWindow?
    /// The launcher's own programs keep a minimized window minimized when another program sends it the restore
    /// command (Rockstar's Launcher.exe does at every game start and end); only the Mac (a click in the Dock) restores
    /// it. Needs a Wine with our patch 0108 (`MGT_KEEP_MINIMIZED=1`); follows the tab's switch.
    var keepMinimized: Bool?
    struct MainWindow: Codable, Equatable {
        var title: String?
        var windowClass: String?
    }
    /// A launcher that records no program per game (Ubisoft Connect): a game's tile starts the launcher's own
    /// program with these arguments first ({id}: the game's key in the launcher's records, "uplay://launch/{id}/0"),
    /// and the game is told by the programs in its folder.
    var startArguments: String?
    /// Beginnings of the file names (lowercase) of the libraries only this launcher's games use ("upc_r2_loader"): a
    /// program that imports one is a game's, not a helper (GameAnalyzer).
    var gameLibraries: [String]?
    /// False when the launcher's own Wine does not read the setup's per-program settings file: its games then run with
    /// the launcher's settings, and no plan is written. Unset: it reads it. The app's own Wine never does.
    var programSettings: Bool?
    /// Windows folders of the launcher's own programs. They get the launcher's settings, also before the folder
    /// exists (a part the launcher installs at its first start); every other program of the setup gets the defaults.
    var ownFolders: [String]?
    /// Windows folders inside those where the launcher puts games: the defaults again.
    var gamesFolders: [String]?
    /// The folder inside a game's where the launcher keeps an unfinished download: with a file in it the game is still
    /// being downloaded (LauncherInstall). Unset: no such sign is known.
    var downloadFolder: String?
    /// A game's paths on the games drive are saved in the launcher's own Windows form ("G:\…", LauncherDrivePath), so
    /// they follow the drive when its folder changes (Change…, another Mac, a copy of the data). Unset: full Mac paths.
    var drivePaths: Bool?
    /// Before the games drive gets another letter: how the user lets the launcher find the games recorded on the old
    /// letter again (its own scan), in the launcher's words. Unset: a general sentence.
    var rescanHint: String?
    /// A game tile's arguments are added by the launcher's Wine (runtime/wines/rockstar patch 0006) to the command line
    /// of the game's own program, whoever starts it, the launcher too: the launcher starts its games with its own.
    var argumentsThroughWine: Bool?
    /// While the launcher's session is open its games are read again when it changes them, not only when it closes.
    var watch: Watch?
    /// `keys`: registry keys of the setup's HKEY_LOCAL_MACHINE whose changes the launcher's Wine reports
    /// (`<setup>/mgt-alerts`, patch 0005; default: `key` and `uninstallKey`) and saves to disk within seconds (patch
    /// 0007; the launcher's own keys, `ownKeys`, report without an early save); `files`: Windows files of the
    /// launcher's records, for the debug-only store trace (which files are opened in their folders).
    struct Watch: Codable, Equatable {
        var keys: [String]?
        var files: [String]?
    }
    /// A game the launcher no longer has in its records leaves the tab (its tile hidden, its settings kept).
    var removeUninstalled: Bool?
    /// A launcher that starts its games by a code of its own (Battle.net: `--exec="launch OSI"`, handed to the
    /// running launcher, which then starts the game with its sign-in). launch.py finds each game's code: its id from a
    /// registry value by a pattern (`idFrom`), its code in the launcher's catalog (`catalog`, a folder in the user's
    /// profile) or else in `known`. A tile with a code is handed over as the launcher's own program with `arguments`
    /// ({code}); its program stays the game's own (Analyze, settings, counting).
    var launchCodes: LaunchCodes?
    struct LaunchCodes: Codable, Equatable {
        var idFrom: [String: String]?
        var catalog: String?
        var known: [String: String]?
        var arguments: String?
    }
    /// The launcher's own list of installed games (launch.py located_products), for games it was only shown ("Locate
    /// the game"), which it does not put in Windows' list of installed programs. `file`: the list, a path on C:;
    /// `ownProducts`: ids that are no games; `programs`: each known id's name and program in its folder.
    var located: Located?
    struct Located: Codable, Equatable {
        struct Program: Codable, Equatable {
            var name: String
            var program: String
        }
        var file: String
        var ownProducts: [String]?
        var programs: [String: Program]?
    }
}

/// Store launchers in the library: a tab for each installed launcher (its own tile first, then a tile for every game
/// it has installed), the list of those games, the plan launch.py writes the setup's per-program settings file from,
/// and the games folder (a Mac folder or disk as a drive of the launcher's setup).
@MainActor
final class StoreLaunchers: ObservableObject {
    static let shared = StoreLaunchers()

    /// Launchers whose installed games are being read (no second read meanwhile).
    @Published private(set) var reading: Set<String> = []
    /// Launchers whose records were asked for again while a read ran (true: by Refresh); see refresh(_:asked:).
    private var readAgain: [String: Bool] = [:]
    /// Debug builds: launchers whose next start runs with the Wine's store trace (Logs/Traces): what the launcher
    /// installs, renames, deletes and lists on its games drive, which files it opens in its records' folder (names
    /// only), the programs it starts and their exit codes, and the values it writes under its watched keys. Never kept.
    @Published var traceNext: Set<String> = []
    /// The launchers' games that are not (fully) installed, by library id, as last seen. Kept between starts, so the
    /// app's start reads no game's disk.
    @Published private(set) var installStates: [String: LauncherInstall]
    private var checkingInstalls = false
    private var installsChecked = Date.distantPast
    /// A copy of Wine Setups.json in Backups before a store launcher's setup changes; the newest 5 are kept.
    nonisolated static func backUpSetupList() throws -> URL {
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let folder = Paths.madeFolder(Paths.backups)
        let copy = folder.appendingPathComponent("Wine Setups \(formatter.string(from: Date())).json")
        try fm.copyItem(at: WineSetupStore.file, to: copy)
        // The names sort by date ("Wine Setups yyyy-MM-dd HH-mm-ss…"): older copies than the newest 5 go to the Trash.
        let copies = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix("Wine Setups ") && $0.hasSuffix(".json") }.sorted()
        for name in copies.dropLast(5) { try? fm.trashItem(at: folder.appendingPathComponent(name), resultingItemURL: nil) }
        return copy
    }

    private static let statesFile = Paths.launcherInstallers.appendingPathComponent("launcher-installs.json")

    private init() {
        installStates = (try? Data(contentsOf: Self.statesFile)).flatMap { try? JSONDecoder().decode([String: LauncherInstall].self, from: $0) } ?? [:]
    }
    /// Bumped when a games folder changed, so the tab's line is drawn again.
    @Published private(set) var gamesFolderChange = 0
    /// A games drive gets another letter: no second change, and no start of a launcher, meanwhile.
    @Published private(set) var changingDrive = false

    // MARK: Which entries belong to a launcher

    static func spec(for game: Game) -> LauncherGamesSpec? {
        GameLibrary.shared.profile(for: game)?.installer?.launcherGames
    }

    /// The launcher's games are listed and its Wine reads the per-program settings file (a game's own settings reach it).
    static func readsProgramSettings(_ launcher: Game) -> Bool {
        guard let spec = spec(for: launcher), spec.key != nil, spec.programSettings != false else { return false }
        // The one Wine reads it (patch 0106) since the store launchers' Wines were dropped; a setup still on its own
        // store Wine reads it too.
        return launcher.wineSetup != nil
    }

    /// The Wine of its own a launcher's setup gets at its next start: its profile names one this app can make, and the
    /// setup was made before that (its record names none). A record that names a Wine is never changed.
    static func wineToAdopt(for launcher: Game) -> String? {
        guard let profile = GameLibrary.shared.profile(for: launcher), let wine = profile.installer?.wine,
              let setup = launcher.wineSetup, setup.reservedFor == profile.id, setup.wine == nil,
              WineRuntimes.pack(wine) != nil else { return nil }
        return wine
    }

    /// A launcher whose program is in a folder named by its version (the profile's `exe` starts with "*/"): its tile
    /// follows the newest one. Every other launcher returns at once. Off the main thread: the setup's disk may sleep.
    /// True when the tile was changed.
    @discardableResult
    static func followProgram(of launcher: Game) async -> Bool {
        guard let plan = GameLibrary.shared.profile(for: launcher)?.installer, plan.exe.hasPrefix("*/"),
              isLauncher(launcher), let setup = launcher.wineSetup,
              let folder = GameInstaller.model(for: launcher.id)?.gameFolder(setup) else { return false }
        let exe = plan.exe
        let found = await Task.detached(priority: .userInitiated) { () -> String? in
            let url = GameInstaller.program(exe, in: folder)
            return FileManager.default.fileExists(atPath: url.path) ? url.path : nil
        }.value
        guard let found, var stored = GameLibrary.shared.game(launcher.id), stored.wineSetupID == setup.id,
              stored.exePath != found else { return false }
        stored.exePath = found
        GameLibrary.shared.save(stored)
        Engine.shared.report("\(launcher.name): its program is now \(found)")
        return true
    }

    /// Writes `wine`, which is there, into the setup's record, after a copy of the list of setups in Backups. Only
    /// while nothing runs in the setup. Returns what is wrong, or nil. The setup itself is not touched.
    static func adopt(_ wine: String, for launcher: Game) async -> String? {
        guard WineRuntimes.root(wine) != nil else { return "“\(wine)” is not there." }
        guard let url = launcher.wineSetup?.url else { return "Its Wine setup is not there." }
        if await Task.detached(operation: { GuidedInstall.programsRun(in: url) }).value {
            return "A program still runs in its Wine setup."
        }
        guard wineToAdopt(for: launcher) == wine, var setup = launcher.wineSetup else { return "Its Wine setup has changed." }
        let copy: URL
        do { copy = try Self.backUpSetupList() } catch {
            return "The list of Wine setups could not be backed up: \(error.localizedDescription)"
        }
        setup.wine = wine
        WineSetupStore.shared.update(setup)
        Engine.shared.report("\(launcher.name): its Wine setup now uses “\(wine)” (the list before: Backups/\(copy.lastPathComponent))")
        return nil
    }

    /// A Wine of its own that a store launcher's setup may leave for the one Wine: this app has no pack for it and
    /// made it (its stamp), or it is not there any more. A Wine this app did not make is never left.
    nonisolated static func leavesWine(_ wine: String) -> Bool {
        guard wine != "app", WineRuntimes.pack(wine) == nil else { return false }
        guard let root = WineRuntimes.root(wine) else { return true }
        return ProgramWine.stamp(of: root) != nil
    }

    /// What a launcher's setup record must change to follow its profile: leave a store Wine this app no longer makes
    /// (the one Wine has the store launchers' changes since patches 0106-0116), and the profile's setup variables.
    struct SetupChange: Equatable {
        var leaveWine: String?
        var variables: [String: String]?
    }

    static func setupChange(for launcher: Game) -> SetupChange? {
        guard let profile = GameLibrary.shared.profile(for: launcher), let plan = profile.installer,
              let setup = launcher.wineSetup, setup.reservedFor == profile.id else { return nil }
        var leave: String? = nil
        if let wine = setup.wine, plan.wine == nil, leavesWine(wine) { leave = wine }
        let wanted = plan.setupVariables?.isEmpty == false ? plan.setupVariables : nil
        guard leave != nil || (setup.variables ?? [:]) != (wanted ?? [:]) else { return nil }
        return SetupChange(leaveWine: leave, variables: wanted)
    }

    /// Makes the setup's record follow its profile (setupChange), after a copy of the list of setups in Backups. Only
    /// while nothing runs in the setup. Returns what is wrong, or nil. The setup's files and the Wine are not touched.
    static func followProfile(for launcher: Game) async -> String? {
        guard let change = setupChange(for: launcher), var setup = launcher.wineSetup else { return nil }
        let url = setup.url
        if await Task.detached(operation: { GuidedInstall.programsRun(in: url) }).value {
            return "A program still runs in its Wine setup."
        }
        guard setupChange(for: launcher) == change else { return "Its Wine setup has changed." }
        let copy: URL
        do { copy = try Self.backUpSetupList() } catch {
            return "The list of Wine setups could not be backed up: \(error.localizedDescription)"
        }
        if change.leaveWine != nil { setup.wine = nil }
        setup.variables = change.variables
        WineSetupStore.shared.update(setup)
        var what: [String] = []
        if let wine = change.leaveWine { what.append("runs on the app's Wine, not on “\(wine)”") }
        if let variables = change.variables {
            what.append("has the variables " + variables.keys.sorted().map { "\($0)=\(variables[$0]!)" }.joined(separator: " "))
        } else {
            what.append("has no variables of its own")
        }
        Engine.shared.report("\(launcher.name): its Wine setup \(what.joined(separator: " and ")) (the list before: Backups/\(copy.lastPathComponent))")
        return nil
    }

    /// The folder of a launcher's game: the one its launcher recorded, else its program's.
    static func folder(of game: Game) -> URL? {
        if let folder = recordedFolder(of: game) { return URL(fileURLWithPath: folder, isDirectory: true) }
        return game.exeURL?.deletingLastPathComponent()
    }

    /// The install folder its launcher recorded for a game.
    static func recordedFolder(of game: Game) -> String? {
        [game.launcherGameFolder, game.launcherInstallFolder].compactMap { $0 }.first { !$0.isEmpty }
    }

    /// The launcher's own library entry: a profile with a launcherGames block, installed in a setup that is there.
    /// A copy of it is none: it would be a second launcher in the same setup.
    static func isLauncher(_ game: Game) -> Bool {
        guard spec(for: game) != nil, !isLauncherCopy(game), let setup = game.wineSetup else { return false }
        return !setup.isMissing
    }

    /// A launcher's entry made with Duplicate as Custom. It gets no tab, counts as nothing and is not started.
    static func isLauncherCopy(_ game: Game) -> Bool {
        guard game.startsThrough == nil, spec(for: game) != nil else { return false }
        return GameLibrary.shared.profile(for: game)?.id != game.id
    }

    /// The short name for a launcher's own buttons ("Stop Rockstar").
    static func shortName(_ launcher: Game) -> String {
        GameLibrary.shared.profile(for: launcher)?.installer?.guided?.startName ?? tabTitle(launcher)
    }

    /// The installed launchers, one tab each: in the user's order, else by name. A launcher the order
    /// doesn't name yet (newly installed) comes last.
    /// `order`: the stored order text, from a view's @AppStorage so the view is drawn again when it changes.
    static func launchers(in games: [Game], order: String? = nil) -> [Game] {
        let byName = games.filter(isLauncher).sorted { tabTitle($0).localizedStandardCompare(tabTitle($1)) == .orderedAscending }
        let saved = order.map { $0.split(separator: "\n").map(String.init) } ?? tabOrder
        guard !saved.isEmpty else { return byName }
        let known = saved.compactMap { id in byName.first { $0.id == id } }
        return known + byName.filter { !saved.contains($0.id) }
    }

    /// The launcher tabs' order as the user left it (ids); empty: by name. Library is always first and not in it.
    static let tabOrderKey = "launcherTabOrder"
    static var tabOrder: [String] {
        (UserDefaults.standard.string(forKey: tabOrderKey) ?? "").split(separator: "\n").map(String.init)
    }

    /// Moves a launcher's tab to `index` among the launcher tabs shown (`current`) and keeps that order.
    static func moveTab(_ id: String, to index: Int, in current: [Game]) {
        var ids = current.map(\.id)
        guard let from = ids.firstIndex(of: id) else { return }
        ids.remove(at: from)
        ids.insert(id, at: min(max(index, 0), ids.count))
        UserDefaults.standard.set(ids.joined(separator: "\n"), forKey: tabOrderKey)
    }

    /// Back to name order.
    static func resetTabOrder() { UserDefaults.standard.removeObject(forKey: tabOrderKey) }

    /// A launcher that is no longer installed leaves the order, so it comes last when installed again.
    static func pruneTabOrder(installed: [String]) {
        let saved = tabOrder
        let kept = saved.filter(installed.contains)
        guard kept.count != saved.count else { return }
        UserDefaults.standard.set(kept.joined(separator: "\n"), forKey: tabOrderKey)
    }

    static func tabTitle(_ launcher: Game) -> String { spec(for: launcher)?.tabTitle ?? launcher.name }

    /// Each launcher's tab colour ("<id>=<colour>", one per line); a launcher not named has the default look.
    static let tabColorsKey = "launcherTabColors"

    /// The tab colour of launcher `id` in `saved` (the stored text, so views drawn from @AppStorage follow it).
    static func tabColor(of id: String, in stored: String? = nil) -> TabColor? {
        let saved = stored ?? UserDefaults.standard.string(forKey: tabColorsKey) ?? ""
        for line in saved.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2, parts[0] == id { return TabColor(rawValue: String(parts[1])) }
        }
        return nil
    }

    /// Sets launcher `id`'s tab colour; nil: back to the default look.
    static func setTabColor(_ color: TabColor?, for id: String) {
        let saved = UserDefaults.standard.string(forKey: tabColorsKey) ?? ""
        var lines = saved.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("\(id)=") }
        if let color { lines.append("\(id)=\(color.rawValue)") }
        if lines.isEmpty { UserDefaults.standard.removeObject(forKey: tabColorsKey) }
        else { UserDefaults.standard.set(lines.joined(separator: "\n"), forKey: tabColorsKey) }
    }

    /// A store launcher is an app, not a game: its buttons say Start, not Play.
    static func startWord(_ game: Game?) -> String { game.map(isLauncher) == true ? "Start" : "Play" }

    /// The launcher a game was installed by, when that launcher is in the library.
    static func launcher(of game: Game) -> Game? {
        guard let id = game.startsThrough, let launcher = GameLibrary.shared.game(id), isLauncher(launcher) else { return nil }
        return launcher
    }

    // MARK: The PC for a launcher's games

    /// The launcher whose "PC settings" a game can follow: its Wine reads the per-program settings file (elsewhere a
    /// game runs with the launcher's own settings), and the game's profile names no PC (that one comes first).
    static func pcLauncher(of game: Game) -> Game? {
        guard let launcher = launcher(of: game), readsProgramSettings(launcher),
              GameLibrary.shared.profile(for: game)?.windowsPC == nil else { return nil }
        return launcher
    }

    /// The PC a launcher's game gets when it has none of its own (WindowsPCStore.preset): its launcher's PC for games.
    /// Never the launcher's own PC, and only a PC: no groups or variables reach the games this way.
    static func gamesPC(for game: Game) -> String? {
        guard game.windowsPC == nil, let launcher = pcLauncher(of: game) else { return nil }
        return launcher.gamesWindowsPC
    }

    /// The tab's PC for the launcher's games. Saving the launcher writes the setup's settings file again when the
    /// launcher is open (GameLibrary.save), so its next game start gets it.
    static func setGamesPC(_ id: String?, for launcher: Game) {
        guard var saved = GameLibrary.shared.game(launcher.id) else { return }
        let value = id == WindowsPCStore.defaultID ? nil : id
        guard saved.gamesWindowsPC != value else { return }
        saved.gamesWindowsPC = value
        GameLibrary.shared.save(saved)
    }

    /// The launcher whose Wine session a game joins (its settings for the whole session, such as Fast Sync, decide for
    /// the game too), or nil for a game that starts a session of its own.
    static func sessionOwner(of game: Game) -> Game? {
        game.startsThrough == nil ? nil : launcher(of: game)
    }

    /// Fast Sync (MSync) is one value for a whole Wine session: the server and every program must agree. A launcher's
    /// games join its session, so the launcher's own setting decides for it and all its games.
    static func setFastSync(_ on: Bool, for launcher: Game) {
        guard var saved = GameLibrary.shared.game(launcher.id), saved.msyncOff == on else { return }
        saved.msyncOff = !on
        GameLibrary.shared.save(saved)
    }

    /// The title a launcher's game is looked up by first for its cover: its name with the launcher's `coverWords`
    /// written out. Nil when nothing changes.
    static func coverTitle(for game: Game) -> String? {
        guard let launcher = launcher(of: game), let words = spec(for: launcher)?.coverWords else { return nil }
        let name = Launcher.cleanTitle(game.name)
        let title = writtenOut(name, words: words)
        return title == name ? nil : title
    }

    /// Longer entries first; only whole words ("GTA" in "GTA III", never in "GTAV").
    nonisolated static func writtenOut(_ name: String, words: [String: String]) -> String {
        words.sorted { ($0.key.count, $0.key) > ($1.key.count, $1.key) }.reduce(name) { text, entry in
            guard !entry.key.isEmpty else { return text }
            return text.replacingOccurrences(
                of: "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: entry.key) + "(?![\\p{L}\\p{N}])",
                with: NSRegularExpression.escapedTemplate(for: entry.value), options: .regularExpression)
        }
    }

    /// True for a launcher and for its games: they show in the launcher's tab, never in Library.
    static func inLauncherTab(_ game: Game) -> Bool { isLauncher(game) || launcher(of: game) != nil }

    /// The launcher's own programs never get the Metal HUD (LaunchPlanner).
    static func hidesHUD(_ game: Game) -> Bool { spec(for: game)?.noMetalHUD == true }

    static func games(of launcher: Game, in games: [Game]) -> [Game] { games.filter { $0.startsThrough == launcher.id } }

    // MARK: The games a launcher has installed

    private struct Found: Decodable {
        struct Record: Decodable {
            var id: String
            var name: String
            var program: String
            var starter: String?
            var folder: String?
            var missing: Bool
            /// The launcher's code for the game (profile `launchCodes`); "" when none was found.
            var launchCode: String?
        }
        var games: [Record]
        /// The Mac folders of the launcher's own parts (its own keys): none when its records could not be read.
        var launcherFolders: [String]?
        /// The setup's registry file was read whole: only then does a game missing from `games` mean uninstalled.
        var registryRead: Bool?
    }

    /// Reads the launcher's records in its setup (launch.py --launcher-games; no Wine is started) and makes a library
    /// entry for every installed game that has none. A game uninstalled in the launcher keeps its tile, which says its
    /// program is not there, unless the profile says `removeUninstalled` (removeUninstalled(_:for:)).
    /// `asked`: the user clicked Refresh, so the status bar says what came of it.
    /// Asked again while a read runs (a drive change, an alert, Refresh): the read under way may have started before
    /// the change, so its result is not used and a new read follows it.
    func refresh(_ launcher: Game, asked: Bool = false) {
        Task { await Self.followProgram(of: launcher) }
        if reading.contains(launcher.id) {
            readAgain[launcher.id] = (readAgain[launcher.id] ?? false) || asked
            return
        }
        guard let spec = Self.spec(for: launcher), spec.key != nil, let setup = launcher.wineSetup, !setup.isMissing,
              let specFile = Self.write(spec, name: "launcher-games-\(launcher.id).json") else {
            if asked { Engine.shared.status = "\(launcher.name): its games could not be read." }
            return
        }
        reading.insert(launcher.id)
        var output = ""
        let process = Engine.shared.runTask(["--launcher-games", specFile.path, "--prefix", setup.url.path], onLine: { line in
            if line.hasPrefix("{") { output = line }
        }, onExit: { [weak self] code in
            guard let self else { return }
            self.reading.remove(launcher.id)
            if let again = self.readAgain.removeValue(forKey: launcher.id) {
                if let current = GameLibrary.shared.game(launcher.id) { self.refresh(current, asked: again || asked) }
                return
            }
            guard code == 0, let found = try? JSONDecoder().decode(Found.self, from: Data(output.utf8)) else {
                if asked { Engine.shared.status = "\(launcher.name): its games could not be read." }
                self.checkInstalls(now: true)
                return
            }
            let added = self.record(found.games, for: launcher)
            self.removeUninstalled(found, for: launcher)
            if asked { Engine.shared.status = added.isEmpty ? "\(launcher.name): no new games." : "\(launcher.name): added \(added.joined(separator: ", "))." }
            self.checkInstalls(now: true)
        })
        if process == nil {
            reading.remove(launcher.id)
            readAgain.removeValue(forKey: launcher.id)
            if asked { Engine.shared.status = "\(launcher.name): its games could not be read." }
        }
    }

    // MARK: Games that are not fully installed

    /// Looks at the folders of the launchers' games, off the main thread: when their list was read, and now and then
    /// while a launcher is open. Never at the app's start.
    func checkInstalls(now: Bool = false) {
        guard !checkingInstalls, now || Date().timeIntervalSince(installsChecked) > 15 else { return }
        var asked: [(id: String, folder: String, download: String?)] = []
        for game in GameLibrary.shared.games {
            guard let launcher = Self.launcher(of: game), let folder = Self.recordedFolder(of: game) else { continue }
            asked.append((game.id, folder, Self.spec(for: launcher)?.downloadFolder))
        }
        let list = asked
        checkingInstalls = true
        DispatchQueue.global(qos: .utility).async {
            var states: [String: LauncherInstall] = [:]
            for game in list { states[game.id] = LauncherInstall.state(folder: game.folder, downloadFolder: game.download) }
            let found = states
            Task { @MainActor in
                let launchers = StoreLaunchers.shared
                launchers.checkingInstalls = false
                launchers.installsChecked = Date()
                guard launchers.installStates != found else { return }
                let done = launchers.installStates.keys.filter { found[$0] == nil }
                launchers.installStates = found
                // A download that is done now: its files can be looked at.
                for game in done.compactMap({ GameLibrary.shared.game($0) }) { GameNotes.shared.check(game) }
                if let data = try? JSONEncoder().encode(found) { try? DataFolderPath.write(data, to: Self.statesFile) }
            }
        }
    }

    /// A tile's status while its game is not fully installed. Play stays: the launcher decides what it can start.
    func installText(_ game: Game) -> String? {
        guard let state = installStates[game.id], let launcher = Self.launcher(of: game) else { return nil }
        switch state {
        case .downloading: return "Downloading in \(launcher.name)"
        case .missing: return "Folder not found"
        }
    }

    /// "12 games installed": games only, no store launcher, and none that is still being installed.
    func countsAsInstalled(_ game: Game) -> Bool {
        game.isInstalled && !Self.isLauncher(game) && !Self.isLauncherCopy(game) && installText(game) == nil
            && Stores.shared.installs[game.id]?.isFirstInstall != true
    }

    /// The names of the games it added.
    private func record(_ records: [Found.Record], for launcher: Game) -> [String] {
        let library = GameLibrary.shared
        var added: [String] = []
        // A launcher that records no program per game: the tile starts the launcher's own program (with the game's
        // id, sessionGame) and keeps the game's folder.
        let byLink = Self.spec(for: launcher)?.startArguments != nil
        for record in records where !record.program.isEmpty || (byLink && !(record.folder ?? "").isEmpty) {
            if byLink {
                recordByLink(record, for: launcher, added: &added)
                continue
            }
            // An entry the user took out of the library (unchecked) is still this game's entry: no second one.
            // What a new tile starts: the launcher's own starter for the game when there is one, else its main program.
            let preferred = record.starter.flatMap { $0.isEmpty ? nil : $0 } ?? record.program
            if var known = library.customProfiles.first(where: { $0.startsThrough == launcher.id && $0.launcherGameID == record.id }) {
                // The program on the tile is the user's to choose (Browse…): it is only changed when the launcher
                // moved the game to another folder (its own Move Installation), and then the same program is kept.
                // One in another folder of the game (Diablo III's x64) is still the user's choice.
                let folder = URL(fileURLWithPath: record.program).deletingLastPathComponent().standardizedFileURL.path
                let before = known
                // Installed again after the launcher had taken it out: the tile comes back with its settings.
                if known.launcherRemoved != nil {
                    known.launcherRemoved = nil
                    added.append(record.name)
                }
                if !record.missing { known.launcherProgram = record.program }
                if let code = record.launchCode, known.launcherLaunchCode != code { known.launcherLaunchCode = code.isEmpty ? nil : code }
                if !record.missing, let installed = record.folder, !installed.isEmpty { known.launcherInstallFolder = installed }
                if !record.missing, let current = known.exeURL,
                   current.deletingLastPathComponent().standardizedFileURL.path.lowercased() != folder.lowercased(),
                   !(Self.place(of: current, in: record.folder) != nil && FileManager.default.fileExists(atPath: current.path)) {
                    let samePlace = Self.place(of: current, in: before.launcherInstallFolder).flatMap { place in record.folder.map { $0 + "/" + place } }
                    known.exePath = [samePlace, folder + "/" + current.lastPathComponent].compactMap { $0 }
                        .first { FileManager.default.fileExists(atPath: $0) } ?? preferred
                }
                Self.nameAgain(&known, record)
                if known != before { library.save(known) }
                if known.name != before.name { Covers.shared.fetchIfMissing(known, library: library) }
                if !record.missing { GameNotes.shared.checkIfMissing(known) }
                continue
            }
            guard !record.missing else { continue }
            var game = Self.newTile(record.name, id: record.id, launcher: launcher)
            game.exePath = preferred
            game.launcherProgram = record.program
            game.launcherInstallFolder = record.folder.flatMap { $0.isEmpty ? nil : $0 }
            game.launcherLaunchCode = record.launchCode.flatMap { $0.isEmpty ? nil : $0 }
            if let profile = library.launcherGameProfile(game) { GameLibrary.use(profile, for: &game) }
            library.addCustom(game)
            added.append(record.name)
        }
        if !added.isEmpty {
            Engine.shared.report("\(launcher.name): added to its tab: \(added.joined(separator: ", "))")
            Covers.shared.fetchMissingCovers(library: library)
        }
        return added
    }

    /// Where a program is inside a game's folder ("x64/Game.exe"); nil when it is somewhere else.
    private static func place(of program: URL, in folder: String?) -> String? {
        guard let folder, !folder.isEmpty else { return nil }
        let base = URL(fileURLWithPath: folder).standardizedFileURL.path + "/", path = program.standardizedFileURL.path
        return path.lowercased().hasPrefix(base.lowercased()) ? String(path.dropFirst(base.count)) : nil
    }

    /// A game its launcher no longer has in its records (uninstalled there) leaves the launcher's tab: its tile is
    /// hidden (`launcherRemoved`), its settings stay, and the same game installed again brings it back (record).
    /// Only where the profile says `removeUninstalled`; only after the setup's registry file was read (a read that
    /// failed removes nothing); never for a game whose folder is only missing (a disk that is away: its records are
    /// still there), nor for one that is running.
    private func removeUninstalled(_ found: Found, for launcher: Game) {
        guard Self.spec(for: launcher)?.removeUninstalled == true, found.registryRead == true else { return }
        let library = GameLibrary.shared
        let recorded = Set(found.games.map { $0.id.lowercased() })
        var removed: [String] = []
        for var game in library.customProfiles where game.startsThrough == launcher.id && game.launcherRemoved == nil {
            guard let id = game.launcherGameID, !id.isEmpty, !recorded.contains(id.lowercased()),
                  !LauncherSessions.shared.isRunning(game) else { continue }
            game.launcherRemoved = Date()
            library.save(game)
            removed.append(game.name)
        }
        if !removed.isEmpty {
            Engine.shared.report("\(launcher.name): taken out of its tab (uninstalled there; settings kept): \(removed.joined(separator: ", "))")
        }
    }

    /// A game of a launcher that records no program per game (`startArguments`): its tile's program is the
    /// launcher's own, its folder the launcher's record. A folder the launcher moved is followed; a tile the launcher
    /// had taken out (removeUninstalled) comes back with its settings.
    private func recordByLink(_ record: Found.Record, for launcher: Game, added: inout [String]) {
        let library = GameLibrary.shared
        let folder = record.folder ?? ""
        if var known = library.customProfiles.first(where: { $0.startsThrough == launcher.id && $0.launcherGameID == record.id }) {
            let before = known
            if known.launcherRemoved != nil {
                known.launcherRemoved = nil
                added.append(record.name)
            }
            if !record.missing, known.launcherGameFolder?.lowercased() != folder.lowercased() {
                known.launcherGameFolder = folder
            }
            Self.nameAgain(&known, record)
            if known != before { library.save(known) }
            if known.name != before.name { Covers.shared.fetchIfMissing(known, library: library) }
            if !record.missing { GameNotes.shared.check(known) }
            return
        }
        guard !record.missing, !launcher.exePath.isEmpty else { return }
        var game = Self.newTile(record.name, id: record.id, launcher: launcher)
        game.exePath = launcher.exePath
        game.launcherGameFolder = folder
        if let profile = library.launcherGameProfile(game) { GameLibrary.use(profile, for: &game) }
        library.addCustom(game)
        added.append(record.name)
    }

    /// A tile that got the launcher's number for its name (none was recorded then) takes the one that is known now.
    private static func nameAgain(_ game: inout Game, _ record: Found.Record) {
        if game.name == record.id, !record.name.isEmpty { game.name = record.name }
    }

    /// A new tile for a launcher's game: it starts out with the defaults, like any new game, before its profile is
    /// used (GameLibrary.use) or its files are looked at (GameNotes). The launcher's groups,
    /// variables, Windows PC and graphics are for the launcher only (the fast path for protected code, which its own
    /// programs need, keeps its games from running).
    private static func newTile(_ name: String, id: String, launcher: Game) -> Game {
        var game = Game()
        game.name = name
        game.source = .folder
        game.startsThrough = launcher.id
        game.launcherGameID = id
        game.prefixChoice = .custom
        game.wineSetupID = launcher.wineSetupID
        return game
    }

    // MARK: The session and the per-program settings file

    /// What Play plans for a launcher's game: the launcher's own entry and settings, with the game's program.
    static func sessionGame(for game: Game) -> Game? {
        guard var session = launcher(of: game) else { return nil }
        session.exePath = game.exePath
        // A launcher started by a link per game (Ubisoft Connect): its program with the game's id first, then the
        // launcher's own arguments (its browser's switches).
        if let link = spec(for: session)?.startArguments, let id = game.launcherGameID, !id.isEmpty {
            let first = link.replacingOccurrences(of: "{id}", with: id)
            session.launchArguments = session.launchArguments.isEmpty ? first : first + " " + session.launchArguments
        }
        // Wine keeps a Windows version per program name in the setup: the game's own is written when the game is
        // started from its tile, and stays for later starts from inside the launcher.
        session.windowsVersion = game.windowsVersion
        session.launcherProgram = game.launcherProgram
        return session
    }

    /// A launcher's session, started from the launcher's tile or one of its games': the request is the tile's, and
    /// launch.py gets the plan it writes the setup's settings file from.
    static func adjust(_ request: inout LaunchRequest, for game: Game, once: OneStart? = nil) {
        guard let launcher = isLauncher(game) ? game : self.launcher(of: game) else { return }
        if game.id != launcher.id {
            request.gameID = game.id
            request.title = game.name
        }
        if launcher.driver.countsAsD3DMetal {
            Engine.shared.report("\(launcher.name): its own programs run on \(DriverStore.shared.title(for: launcher.resolvedDriver)), not on \(DriverText.d3dMetal)")
        }
        // Only a launcher whose games are listed and whose Wine reads the settings file gets the plan.
        let trace = AppUpdate.isDebug && shared.traceNext.remove(launcher.id) != nil
        if readsProgramSettings(launcher) { request.arguments += planArguments(for: launcher, once: once, trace: trace) }
    }

    /// The plan file: how the launcher itself starts, how every other program starts (a game without an entry yet
    /// too: as a new tile, with the defaults and nothing of the launcher's), and how each of its games would start on
    /// its own, all as launch.py arguments made by the same planner as every start. launch.py computes the
    /// environments and writes what differs per folder.
    /// A game's settings for one start inside its launcher's session, in place of its saved ones: a Test
    /// Run (the game window's settings as they are, its own options) or Play with other graphics. Nothing is saved; the
    /// next start writes the saved settings again.
    struct OneStart {
        var game: Game
        var run: LaunchPlanner.RunOptions?
    }

    static func planArguments(for launcher: Game, once: OneStart? = nil, trace: Bool = false) -> [String] {
        guard let spec = spec(for: launcher) else { return [] }
        func arguments(_ game: Game) -> [String]? {
            if case .ready(let request) = LaunchPlanner.plan(game, driverLog: false) { return request.arguments }
            return nil
        }
        guard let started = arguments(launcher) else { return [] }
        let own = started + keepMinimizedArguments(for: launcher)
        // The launcher's name and program only so that a start can be planned: the program says nothing about a game
        // (Game.inspectedProgram).
        var other = newTile(launcher.name, id: "", launcher: launcher)
        other.exePath = launcher.exePath
        other.launcherGameFolder = ""
        guard let fallback = arguments(other) else { return [] }
        var games: [String: [String]] = [:]
        for game in GameLibrary.shared.customProfiles where game.startsThrough == launcher.id {
            if let id = game.launcherGameID, let planned = arguments(game) { games[id] = planned }
        }
        if let once, let id = once.game.launcherGameID,
           case .ready(let request) = LaunchPlanner.plan(once.game, driverLog: once.run != nil, run: once.run) {
            games[id] = request.arguments
        }
        guard let specData = try? JSONEncoder().encode(spec),
              let specObject = try? JSONSerialization.jsonObject(with: specData) else { return [] }
        var plan: [String: Any] = ["launcherGames": specObject, "launcher": own, "default": fallback, "games": games]
        if trace { plan["trace"] = true }
        guard let data = try? JSONSerialization.data(withJSONObject: plan, options: [.sortedKeys]),
              let file = write(data, name: "launcher-plan-\(launcher.id).json") else { return [] }
        return ["--launcher-plan", file.path]
    }

    /// The launcher's own programs are told they are a launcher's (`keepMinimized` in its profile); its games are not
    /// (their sections in the settings file remove the variable). Whether it is on is the marker file below, so the
    /// tab's switch takes effect at once, also in an open session.
    static func keepMinimizedArguments(for launcher: Game) -> [String] {
        guard spec(for: launcher)?.keepMinimized == true else { return [] }
        return ["--env", "MGT_KEEP_MINIMIZED=1"]
    }

    /// The live switch (our Wine patch 0108): `<setup>/mgt-keep-minimized` present while the tab's
    /// switch is on. Wine looks for it whenever a restore command reaches a minimized window of the launcher.
    static func writeKeepMinimizedMarker(for launcher: Game) {
        guard spec(for: launcher)?.keepMinimized == true, let setup = launcher.wineSetup else { return }
        let marker = setup.url.appendingPathComponent("mgt-keep-minimized")
        if LauncherSessions.minimizesForGames(launcher) {
            if !FileManager.default.fileExists(atPath: marker.path) {
                FileManager.default.createFile(atPath: marker.path, contents: Data("on\n".utf8))
            }
        } else {
            try? FileManager.default.removeItem(at: marker)
        }
    }

    /// A game's settings were saved while its launcher's session is open: the settings file is written again, so the
    /// change applies the next time the game is started from inside the launcher.
    static func settingsSaved(_ game: Game) {
        guard let launcher = isLauncher(game) ? game : self.launcher(of: game), readsProgramSettings(launcher),
              let setup = launcher.wineSetup else { return }
        // The launcher is open: as an app's session, or (a Test Run) in the game slot.
        let inGameSlot = Engine.shared.runningGameID.flatMap { GameLibrary.shared.game($0) }
            .map { $0.id == launcher.id || $0.startsThrough == launcher.id } ?? false
        guard LauncherSessions.shared.isOpen(launcher.id) || inGameSlot else { return }
        let arguments = planArguments(for: launcher)
        guard !arguments.isEmpty else { return }
        Engine.shared.runTask(arguments + ["--write-program-settings", "--prefix", setup.url.path],
                              environment: ["MGT_WINE_ROOT": WineRuntimes.root(for: launcher).path],
                              onLine: { line in if line.hasPrefix("log launch: per-program settings") { Engine.shared.report(line) } },
                              onExit: { _ in })
    }

    private static func write(_ spec: LauncherGamesSpec, name: String) -> URL? {
        (try? JSONEncoder().encode(spec)).flatMap { write($0, name: name) }
    }

    /// Plans are handed to launch.py right away and made again before every use: they hold the start's full paths,
    /// so they live in the user's temporary folder, never in the data folder (it is movable).
    private static func write(_ data: Data, name: String) -> URL? {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MGT Launcher Plans/\(Bundle.main.bundleIdentifier ?? "app")", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        do { try data.write(to: file, options: .atomic) } catch { return nil }
        return file
    }

    // MARK: The games folder

    static func gamesDrive(of launcher: Game) -> String? { gamesDrive(spec(for: launcher), in: launcher.wineSetup) }

    /// The letter of `setup`, or the one a new setup starts with.
    static func gamesDrive(_ spec: LauncherGamesSpec?, in setup: WineSetup?) -> String? {
        GamesDrive.letter(standard: spec?.gamesDrive, old: spec?.oldGamesDrive, in: setup?.url)
    }

    /// A profile's text with the letter in it ("{drive}" is "G:").
    static func filled(_ text: String, letter: String?) -> String {
        text.replacingOccurrences(of: "{drive}", with: (letter ?? "G") + ":")
    }

    /// The Mac folder or disk that is the launcher's games drive; nil when none is chosen.
    static func gamesFolder(of launcher: Game) -> URL? {
        guard let letter = gamesDrive(of: launcher), let setup = launcher.wineSetup else { return nil }
        return gamesFolder(letter: letter, in: setup)
    }

    /// The Mac folder or disk that is drive `letter` of `setup`; nil when there is none.
    static func gamesFolder(letter: String, in setup: WineSetup) -> URL? {
        GamesDrive.folder(letter, in: setup.url)
    }

    /// How a games drive is made.
    enum DriveChange: Equatable {
        /// Another folder for the letter the setup has.
        case folder
        /// The setup's first games drive: its letter must be free, and is kept in the setup.
        case first
        /// Another letter for the same folder, instead of this one.
        case instead(of: String)
    }

    /// Asks for a folder or disk and makes it the launcher's games drive (launch.py --games-drive).
    func chooseGamesFolder(for launcher: Game) {
        guard var letter = Self.gamesDrive(of: launcher), let setup = launcher.wineSetup else { return }
        if LauncherSessions.shared.isOpen(launcher.id) || Engine.shared.runningGameID == launcher.id {
            Alerts.show("\(launcher.name) is open", "Close it first: its drives are set when it starts.")
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use as Drive \(letter):"
        panel.message = "A folder or a whole disk for the games \(launcher.name) installs. It becomes drive \(letter): in the launcher."
        if let current = Self.gamesFolder(of: launcher) {
            panel.directoryURL = current
            guard panel.runModal() == .OK, let folder = panel.url else { return }
            return setGamesFolder(folder, letter: letter, setup: setup, name: launcher.name)
        }
        // No games drive yet, so no game's path has a letter: it can be chosen here too.
        let letters = GamesDrive.choices(standard: Self.spec(for: launcher)?.gamesDrive, current: letter, in: setup.url)
        guard !letters.isEmpty else {
            Alerts.show("No drive letter is free", "Every letter from D: to Y: is used in “\(setup.name)”.")
            return
        }
        let menu = NSPopUpButton(frame: .zero, pullsDown: false)
        menu.addItems(withTitles: letters.map { "\($0):" })
        if letters.contains(letter) { menu.selectItem(withTitle: "\(letter):") }
        let row = NSStackView(views: [NSTextField(labelWithString: "Drive letter:"), menu])
        row.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        panel.accessoryView = row
        panel.isAccessoryViewDisclosed = true
        panel.prompt = "Use This Folder"
        panel.message = "A folder or a whole disk for the games \(launcher.name) installs. It becomes a drive in the launcher."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        letter = GamesDrive.clean(menu.titleOfSelectedItem) ?? letter
        setGamesFolder(folder, letter: letter, setup: setup, name: launcher.name, change: .first)
    }

    /// Another letter for a launcher's games drive (Manage and Reinstall). It replaces the old one, so games installed
    /// with that may not be found: the user is asked first. Nothing else is changed; only while the setup is closed.
    func changeGamesDrive(of launcher: Game, to new: String) {
        guard let old = Self.gamesDrive(of: launcher), new != old, let setup = launcher.wineSetup, !changingDrive else { return }
        let open = { LauncherSessions.shared.isOpen(launcher.id) || Engine.shared.runningGameID == launcher.id
            || Engine.shared.taskTitle != nil }
        let isOpen = { Alerts.show("\(launcher.name) is open", "Close it, its games and everything else in its Wine setup first.") }
        if open() { _ = isOpen(); return }
        let folder = Self.gamesFolder(letter: old, in: setup)
        // Asked only when the launcher has games on the drive: it keeps their old letter in its own records (they are
        // only read, never changed), so it finds them again only by its own scan.
        let onDrive = folder != nil && GameLibrary.shared.games.contains { game in
            guard game.startsThrough == launcher.id, let place = Self.folder(of: game)?.path else { return false }
            return LauncherDrivePath.isWindowsForm(LauncherDrivePath.stored(place, letter: old, setup: setup.url))
        }
        if onDrive {
            let rescan = Self.spec(for: launcher)?.rescanHint ?? "\(launcher.name)'s own scan for installed games may find them again."
            let answer = Alerts.show("Change drive \(old): to \(new):?",
                                     "\(launcher.name) keeps the games it installed on \(old): under that letter. They won't be found on "
                                     + "\(new): until \(launcher.name) finds them again. \(rescan) No game files are deleted.",
                                     buttons: ["Cancel", "Change to \(new):"])
            guard answer == 1 else { return }
        }
        changingDrive = true
        Task { @MainActor in
            let url = setup.url
            let running = await Task.detached(priority: .userInitiated) { GuidedInstall.programsRun(in: url) }.value
            guard !running, !open() else {
                changingDrive = false
                _ = isOpen()
                return
            }
            if let folder {
                setGamesFolder(folder, letter: new, setup: setup, name: launcher.name, change: .instead(of: old)) { [weak self] problem in
                    self?.changingDrive = false
                    if let problem { Alerts.show("The drive letter was not changed", "\(problem)\n\nDrive \(old): is still in use.") }
                }
                return
            }
            // No folder yet: only the choice is kept.
            do {
                if GamesDrive.isTaken(new, in: url) { throw CocoaError(.fileWriteFileExists) }
                try GamesDrive.save(new, in: url)
            } catch {
                Alerts.show("The drive letter was not changed", "Drive \(new): can't be used in this setup.")
            }
            changingDrive = false
            gamesFolderChange += 1
        }
    }

    /// Makes `folder` drive `letter` of `setup` (launch.py --games-drive). Also called by the launcher's install
    /// window once its setup is there. With `then` the caller is told the result (nil, or what went wrong) and shows
    /// it itself; without, a failure shows an alert.
    func setGamesFolder(_ folder: URL, letter: String, setup: WineSetup, name: String, change: DriveChange = .folder,
                        then: ((String?) -> Void)? = nil) {
        var problem = ""
        var arguments = ["--games-drive", letter, "--games-folder", folder.path, "--prefix", setup.url.path]
        switch change {
        case .folder: break
        case .first: arguments.append("--games-drive-new")
        case .instead(let old): arguments += ["--games-drive-instead-of", old]
        }
        let process = Engine.shared.runTask(arguments, onLine: { line in
            if line.hasPrefix("problem: ") { problem = String(line.dropFirst(9)) }
        }, onExit: { [weak self] code in
            let failure = code == 0 ? nil : (problem.isEmpty ? "Drive \(letter): could not be made." : problem)
            if let failure {
                if then == nil { Alerts.show("The games folder was not set", failure) }
            } else {
                Engine.shared.report("\(name): games folder \(folder.path) is drive \(letter):")
                // Tiles saved through the drive are read again (they follow its new folder, or show what the launcher
                // sees after another letter), then the launcher's records, at once.
                GameLibrary.shared.reload()
                for launcher in GameLibrary.shared.games where Self.isLauncher(launcher) && launcher.wineSetup?.id == setup.id {
                    self?.refresh(launcher)
                }
            }
            self?.gamesFolderChange += 1
            then?(failure)
        })
        if process == nil { then?("Drive \(letter): could not be made.") }
    }

    /// Before a start: the launcher's games folder and its games' folders that are not there (a disk that is away).
    /// The launcher takes a game whose folder is gone out of its own records, so Play asks first.
    static func missingFolders(for game: Game) -> [String] {
        guard let launcher = isLauncher(game) ? game : self.launcher(of: game) else { return [] }
        let fm = FileManager.default
        var missing: [String] = []
        if let folder = gamesFolder(of: launcher), !fm.fileExists(atPath: folder.path) { missing.append(folder.path) }
        for entry in GameLibrary.shared.games where entry.startsThrough == launcher.id {
            guard let folder = folder(of: entry)?.path, !fm.fileExists(atPath: folder),
                  !missing.contains(where: { folder.hasPrefix($0) }) else { continue }
            missing.append(folder)
        }
        return missing
    }
}

/// The tab row below the toolbar: Library, then one tab per installed launcher. Not shown without a launcher.
struct LauncherTabRow: View {
    let launchers: [Game]
    @Binding var selection: String
    /// While something is searched: the matches in each tab ("" Library), shown beside its title.
    var counts: [String: Int]? = nil
    /// The saved order: the row is drawn again when it changes.
    @AppStorage(StoreLaunchers.tabOrderKey) private var order = ""
    /// The tabs' colours: the row is drawn again when one changes.
    @AppStorage(StoreLaunchers.tabColorsKey) private var colors = ""

    var body: some View {
        HStack(spacing: 4) {
            tab("Library", id: "")
            ForEach(Array(launchers.enumerated()), id: \.element.id) { index, launcher in
                tab(StoreLaunchers.tabTitle(launcher), id: launcher.id)
                    // A launcher's tab is dragged left or right; Library stays first.
                    .draggable(launcher.id)
                    .dropDestination(for: String.self) { ids, _ in
                        guard let id = ids.first, id != launcher.id, launchers.contains(where: { $0.id == id }) else { return false }
                        StoreLaunchers.moveTab(id, to: index, in: launchers)
                        return true
                    }
                    .contextMenu {
                        Button("Move Left") { StoreLaunchers.moveTab(launcher.id, to: index - 1, in: launchers) }
                            .disabled(index == 0)
                        Button("Move Right") { StoreLaunchers.moveTab(launcher.id, to: index + 1, in: launchers) }
                            .disabled(index == launchers.count - 1)
                        Divider()
                        Button("Reset Tab Order") { StoreLaunchers.resetTabOrder() }
                            .disabled(order.isEmpty)
                        Divider()
                        Picker("Tab Color", selection: Binding(
                            get: { StoreLaunchers.tabColor(of: launcher.id, in: colors) },
                            set: { StoreLaunchers.setTabColor($0, for: launcher.id) })) {
                            Text("Default Look").tag(TabColor?.none)
                            Divider()
                            ForEach(TabColor.allCases) { color in
                                Label { Text(color.title) } icon: { Image(nsImage: color.swatch) }.tag(TabColor?.some(color))
                            }
                        }
                    }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.background)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }

    private func tab(_ title: String, id: String) -> some View {
        let chosen = selection == id
        let count = counts.map { $0[id] ?? 0 }
        // A tab colour fills the tab, stronger when it is the tab shown; without one only the tab shown is filled.
        let tint = id.isEmpty ? nil : StoreLaunchers.tabColor(of: id, in: colors)
        let fill: Color = tint.map { $0.color.opacity(chosen ? 0.32 : 0.14) } ?? (chosen ? Theme.fillStrong : Color.clear)
        return Button { selection = id } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 13, weight: chosen ? .semibold : .regular))
                    .foregroundStyle(chosen ? Theme.text : Theme.textSecondary)
                if let count {
                    Text("\(count)").font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .foregroundStyle(count > 0 ? Theme.text : Theme.textSecondary.opacity(0.7))
                        .padding(.horizontal, count > 0 ? 6 : 0).padding(.vertical, 1)
                        .background(Capsule().fill(count > 0 ? Theme.fillStrong : Color.clear))
                        .accessibilityLabel(count == 1 ? "1 match" : "\(count) matches")
                }
            }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(fill))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? [.isSelected] : [])
        .accessibilityLabel("\(title) tab")
    }
}

/// The bar under the tab row of a launcher's tab, and its Settings panel.
/// The bar: the games folder in short (its drive, two folder names, free space) and the launcher's own controls. The
/// panel: the games folder's actions, the PC for the launcher's games, and the launcher's Wine with its tools. One view
/// for every launcher: each part shows by the launcher's profile or a fact, never by which launcher it is. While the
/// launcher has installed no game, one more line says where its games will show.
struct LauncherGamesFolderLine: View {
    let launcher: Game
    var hasGames = true
    @ObservedObject private var model = StoreLaunchers.shared
    @ObservedObject private var library = GameLibrary.shared
    @ObservedObject private var pcs = WindowsPCStore.shared
    @ObservedObject private var usage = StorageUsage.shared
    /// The Wine row's Windows version follows a change from its Tools menu.
    @ObservedObject private var setups = WineSetupStore.shared
    /// The launcher's tab colour tints the bar.
    @AppStorage(StoreLaunchers.tabColorsKey) private var tabColors = ""
    @State private var minimizeChange = 0
    @State private var runtimesOpen = false
    @State private var choosingPC = false
    /// The launchers whose panel is open (ids, one per line): kept per launcher while the app runs, closed at each start.
    @AppStorage("launcherSettingsOpen") private var openIDs = ""
    @Environment(\.openWindow) private var openWindow

    private var name: String { StoreLaunchers.shortName(launcher) }
    private var isOpen: Bool { openIDs.split(separator: "\n").contains { $0 == launcher.id } }

    var body: some View {
        // Drawn again when the folder was changed.
        let _ = model.gamesFolderChange
        let letter = StoreLaunchers.gamesDrive(of: launcher)
        let folder = letter == nil ? nil : StoreLaunchers.gamesFolder(of: launcher)
        let there = folder.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        VStack(spacing: 0) {
            bar(letter: letter, folder: folder, there: there)
            if isOpen { panel(letter: letter, folder: folder, there: there) }
            if !hasGames {
                Text(StoreLaunchers.spec(for: launcher)?.emptyText ?? "Games you install in \(launcher.name) appear here.")
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 24).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.background)
            }
        }
        // The panel never opens by itself, a games folder that is not connected included: the bar has Change… then.
        .sheet(isPresented: $runtimesOpen) {
            if let setup = launcher.wineSetup {
                RuntimesSheet(prefix: setup.url, title: setup.name).themed().quietFocus()
            }
        }
    }

    // MARK: The bar

    private func bar(letter: String?, folder: URL?, there: Bool) -> some View {
        HStack(spacing: 8) {
            if let letter {
                if let folder {
                    DriveBadge(letter: letter)
                    Text(Self.shortPath(folder)).font(.system(size: 13)).foregroundStyle(Theme.text)
                        .lineLimit(1).truncationMode(.middle).help(folder.path)
                    if there {
                        if let free = Self.freeSpace(folder) {
                            Text("\(free) free").font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize()
                        }
                    } else {
                        Text("not connected").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.warning).fixedSize()
                        Button("Change…") { model.chooseGamesFolder(for: launcher) }
                            .buttonStyle(QuietButtonStyle(small: true))
                            .help("Choose the folder or disk that is drive \(letter): now")
                    }
                } else {
                    Image(systemName: "externaldrive").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    Text(StoreLaunchers.spec(for: launcher)?.gamesFolderHint.map { StoreLaunchers.filled($0, letter: letter) }
                         ?? "No games folder yet. A folder or disk you choose becomes drive \(letter): in \(launcher.name).")
                        .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    Button("Choose a Games Folder…") { model.chooseGamesFolder(for: launcher) }
                        .buttonStyle(QuietButtonStyle(small: true))
                }
            }
            Spacer(minLength: 8)
            minimizeSwitch
            if StoreLaunchers.spec(for: launcher)?.key != nil {
                Button { model.refresh(launcher, asked: true) } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium)).frame(width: 14, height: 14)
                }
                .buttonStyle(QuietButtonStyle())
                .disabled(model.reading.contains(launcher.id))
                .help("Refresh: reads the games \(launcher.name) has installed, and whether one is still being downloaded")
                .accessibilityLabel("Refresh")
            }
            Button { LauncherSessions.shared.stopAll(of: launcher) } label: {
                Label("Stop", systemImage: "stop.circle").labelStyle(.titleAndIcon)
            }
            .buttonStyle(QuietButtonStyle(destructive: true))
            .help("Closes \(launcher.name) and every game started through it. Other games and launchers are left alone. Option-click skips the question.")
            .accessibilityLabel("Stop \(name)")
            Button { withAnimation(.easeOut(duration: 0.15)) { setOpen(!isOpen) } } label: {
                HStack(spacing: 4) {
                    Text("Settings")
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(isOpen ? 180 : 0))
                }
            }
            .buttonStyle(QuietButtonStyle())
            .help(isOpen ? "Hide \(name)'s settings" : "The games folder, the PC for \(name) games and \(name)'s Wine")
            .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                Theme.surface
                if let tint = StoreLaunchers.tabColor(of: launcher.id, in: tabColors) { tint.color.opacity(0.16) }
            }
        }
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }

    /// "Minimize for games" (on unless switched off): shown where the launcher's profile offers it
    /// and names the launcher's main window.
    @ViewBuilder private var minimizeSwitch: some View {
        if LauncherSessions.offersMinimize(launcher) {
            HStack(spacing: 6) {
                Text("Minimize for games").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                Toggle("Minimize for games", isOn: Binding(
                    get: { let _ = minimizeChange; return LauncherSessions.minimizesForGames(launcher) },
                    set: { LauncherSessions.setMinimizesForGames($0, for: launcher); minimizeChange += 1 }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(Theme.ember)
            }
            .padding(.trailing, 4)
            .help(StoreLaunchers.spec(for: launcher)?.keepMinimized == true
                  ? "When Play on a game starts \(launcher.name), its main window is minimized once, when it first shows. A minimized \(launcher.name) stays minimized when a game starts or ends; a click on its Dock icon brings it back."
                  : "When Play on a game starts \(launcher.name), its main window is minimized once, when it first shows. A \(launcher.name) that is already open is left as it is.")
        }
    }

    // MARK: The panel

    private func panel(letter: String?, folder: URL?, there: Bool) -> some View {
        VStack(spacing: 0) {
            if let letter {
                row("Games folder", caption: folder.map { "Drive \(letter): · \($0.path)" } ?? "Not chosen yet") {
                    if let folder, there {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                    }
                    Button(folder == nil ? "Choose…" : "Change…") { model.chooseGamesFolder(for: launcher) }
                }
            }
            if StoreLaunchers.readsProgramSettings(launcher) {
                row("PC settings", caption: "Default for \(name) games; each game can set its own") { gamesPCMenu }
                    .help("The Windows PC \(name)'s games get when they have none of their own. A game's own PC (in its window) always wins. \(launcher.name) itself keeps the PC of its tile.")
            }
            if let setup = launcher.wineSetup {
                row("\(name) Wine", caption: wineCaption(setup)) { tools(setup) }
                    .onAppear { if usage.setups[setup.url.path] == nil { usage.measureSetups([setup.url]) } }
                row("Fast Sync", caption: fastSyncCaption) {
                    Toggle("Fast Sync", isOn: Binding(
                        get: { !(library.game(launcher.id)?.msyncOff ?? false) },
                        set: { StoreLaunchers.setFastSync($0, for: launcher) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(Theme.ember)
                        .accessibilityLabel("Fast Sync for \(name) and its games")
                }
                .help("Fast Sync (MSync): how quickly programs hand work to each other. One setting for \(launcher.name) and every game it starts, because they all run in its Wine session. On by default; turn it off only if its games freeze or stutter and run better without it.")
            }
            if AppUpdate.isDebug, StoreLaunchers.spec(for: launcher)?.watch != nil, StoreLaunchers.readsProgramSettings(launcher) {
                row("Install trace", caption: "Debug: the next start of \(name) writes a trace to Logs/Traces") {
                    Toggle("Install trace", isOn: Binding(
                        get: { model.traceNext.contains(launcher.id) },
                        set: { on in if on { model.traceNext.insert(launcher.id) } else { model.traceNext.remove(launcher.id) } }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(Theme.ember)
                        .accessibilityLabel("Install trace for the next start of \(name)")
                }
                .help("For one start of \(launcher.name): what it installs, renames, deletes and lists on its games drive, which files it opens in its own records' folder (names only, never contents), the programs it starts and their exit codes, and what it writes under its game keys. No account folders. Close \(launcher.name) first; the switch turns itself off at the start.")
            }
        }
        .buttonStyle(QuietButtonStyle())
        .padding(.horizontal, 24)
        .padding(.vertical, 4)
        .background(Theme.background)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }

    private func row<Controls: View>(_ title: String, caption: String, @ViewBuilder controls: () -> Controls) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                .frame(width: 130, alignment: .leading)
            Text(caption).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                .lineLimit(1).truncationMode(.middle).help(caption)
            Spacer(minLength: 8)
            HStack(spacing: 6) { controls() }
        }
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The PC chooser every place uses (WindowsPCsView), as a popover: Use sets the PC for the launcher's games.
    private var gamesPCMenu: some View {
        let current = library.game(launcher.id)?.gamesWindowsPC
        let chosen = pcs.pc(current) ?? pcs.pc(WindowsPCStore.defaultID)
        return Button { choosingPC = true } label: {
            MenuLabel(title: chosen?.name ?? "Wine default")
        }
        .accessibilityLabel("PC for \(name) games")
        .popover(isPresented: $choosingPC, arrowEdge: .bottom) {
            WindowsPCsView(gameName: "\(name) games", current: chosen?.id ?? WindowsPCStore.defaultID,
                           use: { id in StoreLaunchers.setGamesPC(id, for: launcher); choosingPC = false },
                           cancel: { choosingPC = false })
                .frame(width: WindowsPCsView.popoverSize.width, height: WindowsPCsView.popoverSize.height)
                .themed().quietFocus()
        }
    }

    private var fastSyncCaption: String {
        let on = !(library.game(launcher.id)?.msyncOff ?? false)
        return "MSync \(on ? "on" : "off") for \(name) and all its games"
            + (LauncherSessions.shared.isOpen(launcher.id) ? "; a change applies when \(name) starts again" : "")
    }

    private func wineCaption(_ setup: WineSetup) -> String {
        let size = usage.setups[setup.url.path].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…"
        return "\(setup.windowsVersion.title) · \(size)"
    }

    /// The same actions as the setup's row in Wine Setups (WindowsSetupMenu).
    private func tools(_ setup: WineSetup) -> some View {
        let url = setup.url, title = setup.name
        let exists = SetupPreparation.exists(url)
        return Menu {
            Button("Wine Configuration…") { SetupTools.open("winecfg", title: "Wine Configuration", in: url, label: title) }
                .disabled(!exists)
            Button("Registry Editor…") { SetupTools.open("regedit", title: "Registry Editor", in: url, label: title) }
                .disabled(!exists)
            Button("Command Prompt…") { SetupTools.open("cmd", title: "Command Prompt", in: url, label: title) }
                .disabled(!exists)
            Button("Winetricks…") { openWindow(id: "winetricks", value: "\(url.path)|\(title)") }
                .disabled(!exists)
            if setup.type != .plain {
                Button("Windows Runtimes…") { runtimesOpen = true }
            }
            Divider()
            Menu("Windows Version") {
                ForEach(WindowsVersion.allCases) { version in
                    Button {
                        WindowsSetupActions.setVersion(setup, version)
                    } label: {
                        if version == setup.windowsVersion { Label(version.title, systemImage: "checkmark") } else { Text(version.title) }
                    }
                }
            }
            Button("Back Up Now") { SetupTools.backUp(url, label: title) }
                .disabled(!exists)
        } label: {
            MenuLabel(title: "Tools")
        }
        .menuStyle(.button).menuIndicator(.hidden).fixedSize().focusEffectDisabled()
        .help("Wine's own tools, Winetricks, Windows runtimes, the Windows version and a backup of \(name)'s Wine")
    }

    private func setOpen(_ open: Bool) {
        var ids = openIDs.split(separator: "\n").map(String.init).filter { $0 != launcher.id }
        if open { ids.append(launcher.id) }
        openIDs = ids.joined(separator: "\n")
    }

    /// The folder's last two names ("Games › Rockstar"); a disk's own name for a whole disk.
    static func shortPath(_ folder: URL) -> String {
        let names = folder.standardizedFileURL.pathComponents.filter { $0 != "/" }
        let shown = names.first == "Volumes" ? Array(names.dropFirst()) : names
        return shown.suffix(2).joined(separator: " › ")
    }

    private static func freeSpace(_ folder: URL) -> String? {
        guard let bytes = DiskSpace.free(at: folder) else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// A menu's title with a down chevron, so it reads as a menu in the panel's quiet buttons.
private struct MenuLabel: View {
    let title: String
    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
    }
}

/// A drive letter as a small badge ("R:").
private struct DriveBadge: View {
    let letter: String
    var body: some View {
        // A drive symbol before the letter: the games folder is a drive in the launcher's Windows.
        HStack(spacing: 4) {
            Image(systemName: "externaldrive").font(.system(size: 11, weight: .semibold))
            Text("\(letter):").font(.system(size: 12, weight: .semibold))
        }
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Theme.ember))
            .accessibilityLabel("Drive \(letter)")
    }
}

/// Open store launchers: apps beside games. An open launcher never prevents starting its games; a game is started
/// from MGT Launcher: a launcher that is not running starts first, then the game follows; when the game closes, the
/// launcher stays open.
/// A launcher's session is its own launch.py process here, not the game slot of `Engine`: Play stays available for
/// every game, a Library game's launch path is untouched, and nothing of an open launcher is counted as a game.
/// Which of a launcher's games runs is read from the programs running on the launcher's Wine, by the game's folder.
@MainActor
final class LauncherSessions: ObservableObject {
    static let shared = LauncherSessions()

    struct Session {
        let launcherID: String
        let process: Process
        /// The Wine the session runs on: its programs are found by it (Wine shows no environment for them).
        let wineRoot: String
        let prefix: String
        /// Where its starter writes what the session's programs do (StarterReport).
        let starterFile: URL
        /// The display its programs count from (GameDisplay.value); nil: none named.
        let gameDisplay: String?
        let began = Date()
    }

    /// Open sessions by launcher id.
    @Published private(set) var open: [String: Session] = [:]
    /// The Windows programs running on each open session's Wine, each as "<its folder>\<file>.exe" (lowercased): a
    /// game's programs are told from the launcher's by their folder, not only by their name. Looked at every 3 s.
    @Published private(set) var programs: [String: Set<String>] = [:]
    /// Games handed to a launcher whose program has not shown yet: game id and when.
    @Published private(set) var handed: [String: Date] = [:]
    /// Games handed over by their launcher's code (profile `launchCodes`) and when: the launcher accepts a code it
    /// cannot act on without a word, so a game not seen within `codeWait` seconds is reported.
    private var byCode: [String: Date] = [:]
    private let codeWait: TimeInterval = 90
    /// Games waiting for their launcher to be up (launcher id: game ids in the order asked).
    @Published private(set) var waiting: [String: [String]] = [:]
    /// When each open launcher's main program was first seen, and the launchers a game can be handed to.
    private var seenSince: [String: Date] = [:]
    private var ready: Set<String> = []
    /// Launchers started by a game's Play (not from their own tile), until that game is handed over.
    private var startedForGame: Set<String> = []
    /// Launchers whose own Wine is being checked before their start, and those whose check is done.
    private var checkingWine: Set<String> = []
    private var checkedWine: Set<String> = []
    private var timer: Timer?
    private var looking = false
    /// Settings for the next hand-over of a game, in place of its saved ones (a Test Run, other graphics).
    private var oneStart: [String: StoreLaunchers.OneStart] = [:]
    /// The running programs of the launchers' games by library id (file names, lowercased), told by the file each
    /// process has open (ProgramSorter): the same answer as the number of running games and Stop. Looked at every 3 s.
    @Published private(set) var gamePrograms: [String: Set<String>] = [:]
    /// While a session is open: the launcher's records watched (`watch` in its profile), by launcher id; and the
    /// launchers whose Wine reported a change that its registry file does not have yet.
    private var watchers: [String: FileWatcher] = [:]
    /// Launchers whose own list of games was read for a change less than 20 s ago (watch).
    private var listReads: Set<String> = []
    private var unsaved: Set<String> = []
    /// What each open launcher's starter has said (LauncherReport); empty while it has said nothing.
    private var reports: [String: LauncherReport] = [:]
    /// Games the user stopped: their end is no news. And how many programs the session had when a game was handed over.
    private var stopping: Set<String> = []
    private var programsBefore: [String: Int] = [:]

    // MARK: State

    func isOpen(_ launcherID: String) -> Bool { open[launcherID] != nil }

    /// A launcher: its session is open. One of its games: a program of the game's folder runs in that session.
    func isRunning(_ game: Game) -> Bool {
        if open[game.id] != nil { return true }
        guard let launcher = game.startsThrough, open[launcher] != nil else { return false }
        return !running(game).isEmpty
    }

    private func running(_ game: Game) -> Set<String> {
        gamePrograms.isEmpty ? [] : gamePrograms[StoreLaunchers.programOwner(of: game)] ?? []
    }

    /// A program of the game's own runs that is not its launcher's starter (the profile's `starterPattern`).
    func runsBeyondStarter(_ game: Game) -> Bool {
        guard let launcher = game.startsThrough, open[launcher] != nil else { return false }
        let starter = GameLibrary.shared.game(launcher).flatMap { StoreLaunchers.spec(for: $0)?.starterPattern?.lowercased() }
        return running(game).contains { file in starter.map { fnmatch($0, file, 0) != 0 } ?? true }
    }

    /// Asked to start and not seen yet: a launcher whose first program has not shown, a game handed to its launcher.
    func isStarting(_ game: Game) -> Bool {
        if let session = open[game.id] { return (programs[game.id] ?? []).isEmpty && Date().timeIntervalSince(session.began) < 120 }
        guard let since = handed[game.id] else { return false }
        // Waiting for its launcher to come up counts as starting for as long as the launcher takes.
        if let launcher = game.startsThrough, waiting[launcher]?.contains(game.id) == true { return true }
        return !isRunning(game) && Date().timeIntervalSince(since) < 180
    }

    /// Every program (file name) of every open launcher: what Stop's "is anything still running" must not count.
    var allPrograms: Set<String> {
        programs.values.reduce(into: Set<String>()) { all, set in all.formUnion(set.map { String($0.split(separator: "\\").last ?? "") }) }
    }

    // MARK: Play

    /// Start on a launcher's tile, or Play on one of its games. A game with its launcher closed starts the launcher's
    /// session with the game's own program (which hands over to the launcher); with the launcher open the game's
    /// program is started inside the open session.
    @discardableResult
    func play(_ game: Game, once: StoreLaunchers.OneStart? = nil) -> Bool {
        let engine = Engine.shared
        guard let launcher = StoreLaunchers.isLauncher(game) ? game : StoreLaunchers.launcher(of: game) else { return false }
        let isGame = game.id != launcher.id
        let name = game.name.isEmpty ? "The game" : game.name
        if StoreLaunchers.shared.changingDrive {
            engine.status = "\(name) can start when the games drive has its new letter."
            return false
        }
        if let task = engine.taskTitle {
            Alerts.show("\(task)…", "\(name) can start when that has finished. The status bar shows the progress.")
            return false
        }
        if isRunning(game) || isStarting(game) {
            engine.status = isGame ? "\(name) is already running." : "\(name) is already open."
            return true
        }
        // A launcher's setup record follows its profile before a start (StoreLaunchers.setupChange): off a store Wine
        // this app no longer makes, onto the one Wine, and with the profile's setup variables (Battle.net's). When that
        // can't be done now (a program runs in the setup), it starts as it is and the next start tries again.
        if open[launcher.id] == nil, !checkedWine.contains(launcher.id), StoreLaunchers.setupChange(for: launcher) != nil {
            guard checkingWine.insert(launcher.id).inserted else { return true }
            engine.status = "Starting \(launcher.name)…"
            Task { @MainActor [weak self] in
                let problem = await StoreLaunchers.followProfile(for: launcher)
                guard let self else { return }
                self.checkingWine.remove(launcher.id)
                if let problem { engine.report("\(launcher.name): its Wine setup was not brought up to date: \(problem)") }
                self.checkedWine.insert(launcher.id)
                self.play(GameLibrary.shared.game(game.id) ?? game, once: once)
                self.checkedWine.remove(launcher.id)
            }
            return true
        }
        // A launcher on a Wine this app makes (ProgramWine): made, or brought up to the one Wine, before its start. A
        // setup from before its profile named one gets it here; when that fails, it starts on the app's Wine as before.
        let adopted = StoreLaunchers.wineToAdopt(for: launcher)
        if open[launcher.id] == nil, let wine = launcher.wineSetup?.wine ?? adopted, WineRuntimes.pack(wine) != nil,
           !checkedWine.contains(launcher.id) {
            guard checkingWine.insert(launcher.id).inserted else { return true }
            engine.status = "Starting \(launcher.name)…"
            WineRuntimes.prepareOwnWine(wine) { [weak self] made in
                Task { @MainActor in
                    var problem = made
                    if problem == nil, adopted != nil { problem = await StoreLaunchers.adopt(wine, for: launcher) }
                    guard let self else { return }
                    self.checkingWine.remove(launcher.id)
                    if let problem {
                        guard adopted != nil || WineRuntimes.root(wine) != nil else {
                            engine.status = "\(launcher.name) cannot start."
                            Alerts.show("\(launcher.name) cannot start", problem)
                            return
                        }
                        engine.report(adopted == nil ? "\(launcher.name): its Wine was not updated: \(problem)"
                                      : "\(launcher.name): starts on the app's Wine, not on “\(wine)”: \(problem)")
                    }
                    let moved = await StoreLaunchers.followProgram(of: launcher)
                    self.checkedWine.insert(launcher.id)
                    self.play(moved ? GameLibrary.shared.game(game.id) ?? game : game, once: once)
                    self.checkedWine.remove(launcher.id)
                }
            }
            return true
        }
        if open[launcher.id] == nil {
            let away = StoreLaunchers.missingFolders(for: game)
            if !away.isEmpty {
                let answer = Alerts.show(away.count == 1 ? "A games folder is not connected" : "\(away.count) games folders are not connected",
                                         away.joined(separator: "\n") + "\n\nThe launcher may mark the games in it as not installed. Connect the disk first, or start anyway.",
                                         buttons: ["Cancel", "Start Anyway"])
                if answer == 0 { return false }
            }
            // The launcher is always started by itself, with its own program: started for a game it closes when the
            // game ends (Rockstar's "min mode"); here it stays open when the game closes.
            guard start(launcher) else { return false }
            if isGame { startedForGame.insert(launcher.id) }
        }
        guard isGame else { return true }
        // A Test Run changes nothing about the game, its last-played date included.
        if once?.run == nil { GameLibrary.shared.markPlayed(game.id) }
        if let once { oneStart[game.id] = once } else { oneStart.removeValue(forKey: game.id) }
        handed[game.id] = Date()
        if ready.contains(launcher.id) {
            hand(game, to: launcher)
        } else {
            // The game follows when the launcher is up (look()).
            waiting[launcher.id, default: []].append(game.id)
            engine.status = "Starting \(launcher.name); \(name) follows…"
        }
        return true
    }

    /// An app's session never runs with more than Normal log detail: Verbose breaks the Rockstar launcher's start.
    private var logLevel: String { LogDetail.current.engineLevel == "verbose" ? "normal" : LogDetail.current.engineLevel }

    /// Starts the launcher's own session (its own program and settings).
    private func start(_ launcher: Game) -> Bool {
        let engine = Engine.shared
        let request: LaunchRequest, gameDisplay = GameDisplay.value(for: launcher)
        switch LaunchPlanner.plan(launcher, driverLog: false) {
        case .problem(let message):
            Alerts.show("\(launcher.name) cannot start", message)
            return false
        case .ready(var planned):
            StoreLaunchers.adjust(&planned, for: launcher)
            planned.arguments += StoreLaunchers.keepMinimizedArguments(for: launcher)
            StoreLaunchers.writeKeepMinimizedMarker(for: launcher)
            request = planned
        }
        let root = WineRuntimes.root(for: launcher)
        var environment = request.environment
        environment["MGT_WINE_ROOT"] = root.path
        let starterFile = StarterReport.newFile(title: launcher.name)
        environment["MGT_STARTER_REPORT"] = starterFile.path
        GameLibrary.shared.markPlayed(launcher.id)
        engine.status = "Starting \(launcher.name)…"
        LauncherPanels.closeAll()
        engine.report("\(launcher.name): session started on \(WineRuntimes.title(root))")
        let launcherID = launcher.id, launcherName = launcher.name
        guard let process = engine.runTask(request.arguments + ["--log-level", logLevel], environment: environment, onLine: { line in
            // launch.py's own steps and problems go to the app's log; the programs' own output is not kept.
            if line.hasPrefix("log ") || line.hasPrefix("Cannot") { engine.report("\(launcherName): \(line.hasPrefix("log ") ? String(line.dropFirst(4)) : line)") }
        }, onExit: { [weak self] code in
            self?.ended(launcherID, name: launcherName, code: code)
        }) else { return false }
        // The real folder: a running program's path is told without links.
        open[launcherID] = Session(launcherID: launcherID, process: process, wineRoot: root.resolvingSymlinksInPath().path,
                                   prefix: request.prefixPath, starterFile: starterFile, gameDisplay: gameDisplay)
        reports[launcherID] = LauncherReport()
        startLooking()
        watch(launcher)
        return true
    }

    /// A game installed or removed while the launcher is open shows at once, not only when it closes. The launcher's Wine
    /// reports each change under the launcher's keys (`<setup>/mgt-alerts`, runtime/wines/rockstar patch 0005; the
    /// engine writes which keys at the start) and saves the registry file within seconds after a change to a game's
    /// entries (patch 0007); the games are read once that file is saved after an alert. Its own writes at every start
    /// (its version) report but save nothing early, so they cost one read when Wine next saves. Without a save 35 s
    /// after an alert (a Wine without 0007), they are read anyway. Only the setup folder is watched, with folder-level
    /// events (FileWatcher): nothing happens while a game downloads or plays. The read at the close stays.
    private func watch(_ launcher: Game) {
        watchers.removeValue(forKey: launcher.id)?.stop()
        guard let spec = StoreLaunchers.spec(for: launcher), spec.watch != nil, let setup = launcher.wineSetup,
              !setup.isMissing else { return }
        let alerts = setup.url.appendingPathComponent("mgt-alerts").path
        let registry = setup.url.appendingPathComponent("system.reg").path
        // The launcher's own list of games (`located`): a game it was only shown changes nothing in the registry.
        let list = spec.located.map { setup.url.appendingPathComponent("drive_c/" + $0.file.replacingOccurrences(of: "\\", with: "/")).path }
        let id = launcher.id, alertKey = FileWatcher.key(alerts), registryKey = FileWatcher.key(registry)
        let listKey = list.map(FileWatcher.key)
        func read() {
            guard open[id] != nil, let launcher = GameLibrary.shared.game(id) else { return }
            StoreLaunchers.shared.refresh(launcher)
        }
        watchers[id] = FileWatcher(files: [alerts, registry] + (list.map { [$0] } ?? [])) { [weak self] changed in
            guard let self, self.open[id] != nil else { return }
            // Written often while a game downloads: read at most every 20 s, and once more after the last change.
            if let listKey, changed.contains(listKey), self.listReads.insert(id).inserted {
                read()
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                    self?.listReads.remove(id)
                    read()
                }
            }
            if changed.contains(alertKey), !self.unsaved.contains(id) {
                // Reported, not saved yet: read when Wine has saved it (or after 35 s).
                self.unsaved.insert(id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 35) { [weak self] in
                    guard let self, self.unsaved.remove(id) != nil else { return }
                    read()
                }
            }
            // Wine saves its registry file for every change of the session: read only when it brings one of ours.
            guard changed.contains(registryKey), self.unsaved.contains(id) else { return }
            // Alerts together with the save may be from after it (Wine saves early at most every 10 s): read now and
            // once more at the next save.
            if !changed.contains(alertKey) { self.unsaved.remove(id) }
            read()
        }
    }

    /// Hands a game to its open launcher: the game's own program is started inside the launcher's session, with the
    /// launcher's settings (the game's own reach its programs through the setup's settings file).
    private func hand(_ game: Game, to launcher: Game) {
        let engine = Engine.shared
        let name = game.name.isEmpty ? "The game" : game.name
        guard var planned = StoreLaunchers.sessionGame(for: game) else { return }
        // A launcher that starts its games by a code (Battle.net): its own program with the game's code is handed to
        // the session, and the launcher starts the game with its sign-in. The game's settings reach it through the
        // setup's per-program settings file, as for a game started inside the launcher.
        if let form = StoreLaunchers.spec(for: launcher)?.launchCodes?.arguments {
            guard let code = game.launcherLaunchCode, !code.isEmpty else {
                handed.removeValue(forKey: game.id)
                oneStart.removeValue(forKey: game.id)
                engine.status = "\(launcher.name) has no start code for \(name). Press Play in \(launcher.name)."
                engine.report("\(name): no start code in \(launcher.name)'s records; not started (press Play in \(launcher.name))")
                return
            }
            planned.exePath = launcher.exePath
            planned.launchArguments = form.replacingOccurrences(of: "{code}", with: code)
            byCode[game.id] = Date()
        }
        programsBefore[game.id] = reports[launcher.id]?.report.programs.count ?? 0
        engine.failureNote.removeValue(forKey: game.id)
        let once = oneStart.removeValue(forKey: game.id)
        // A Test Run's detailed log and driver log: the engine writes the game's output to Logs/wine-full.log.
        let run = once?.run.map { LaunchPlanner.RunOptions(display: nil, metalHUD: false, detailedLog: $0.detailedLog) }
        guard case .ready(var request) = LaunchPlanner.plan(planned, driverLog: run != nil, run: run) else {
            handed.removeValue(forKey: game.id)
            engine.status = "\(name) could not be planned."
            return
        }
        StoreLaunchers.adjust(&request, for: game, once: once)
        var environment = request.environment
        environment["MGT_WINE_ROOT"] = WineRuntimes.root(for: launcher).path
        engine.status = "Starting \(name) in \(launcher.name)…"
        engine.report("\(name): started inside the open \(launcher.name)" + (once?.run != nil ? " (Test Run)" : once != nil ? " (with \(DriverStore.shared.title(for: once!.game.driver)))" : ""))
        engine.runTask(request.arguments + ["--join-session", "--log-level", logLevel], environment: environment, onLine: { line in
            if line.hasPrefix("log launch: join") || line.hasPrefix("Cannot") { engine.report(line) }
        }, onExit: { [weak self] code in
            guard code != 0 else { return }
            self?.handed.removeValue(forKey: game.id)
            engine.status = "\(name) could not be started in \(launcher.name) (exit \(code))."
        })
        // The launcher out of the way (its tab's switch): started by this game's Play, its
        // main window is minimized once, when it first shows (the helper waits for it, up to five minutes, so a
        // sign-in can come first). A launcher that was already open is not touched at all; nothing happens when the
        // game ends.
        let startedByPlay = startedForGame.remove(launcher.id) != nil
        guard startedByPlay, Self.minimizesForGames(launcher) else { return }
        minimizeMainWindow(of: launcher.id)
    }

    /// The launcher's profile names its main window and offers the switch.
    static func offersMinimize(_ launcher: Game) -> Bool {
        guard let spec = StoreLaunchers.spec(for: launcher), spec.minimizeForGames == true,
              !(spec.windowPrograms ?? []).isEmpty, let main = spec.mainWindow else { return false }
        return !(main.title ?? "").isEmpty || !(main.windowClass ?? "").isEmpty
    }

    /// The user's switch on a launcher's tab: minimize the launcher when a game is played. On unless switched off;
    /// only for launchers whose profile offers it.
    static func minimizesForGames(_ launcher: Game) -> Bool {
        guard offersMinimize(launcher) else { return false }
        return UserDefaults.standard.object(forKey: "launcherMinimizeForGames.\(launcher.id)") as? Bool ?? true
    }

    static func setMinimizesForGames(_ on: Bool, for launcher: Game) {
        UserDefaults.standard.set(on, forKey: "launcherMinimizeForGames.\(launcher.id)")
        StoreLaunchers.writeKeepMinimizedMarker(for: launcher)
    }

    /// Minimizes the launcher's main window inside its open session once it shows (launch.py --session-windows
    /// minimize-main: a small Windows helper, because a Mac app cannot minimize another app's windows). One run; the
    /// helper ends when it has minimized the window, after five minutes, or when the launcher's programs are gone.
    private func minimizeMainWindow(of launcherID: String) {
        guard let session = open[launcherID], let launcher = GameLibrary.shared.game(launcherID),
              let spec = StoreLaunchers.spec(for: launcher), let main = spec.mainWindow,
              let parts = spec.windowPrograms, !parts.isEmpty else { return }
        var arguments = ["--session-windows", "minimize-main", "--prefix", session.prefix, "--main-wait", "300"]
        arguments += parts.flatMap { ["--window-program", $0] }
        if let title = main.title, !title.isEmpty { arguments += ["--main-title", title] }
        if let windowClass = main.windowClass, !windowClass.isEmpty { arguments += ["--main-class", windowClass] }
        var answer = ""
        Engine.shared.runTask(arguments, environment: ["MGT_WINE_ROOT": session.wineRoot], onLine: { line in
            if line.hasPrefix("windows ") { answer = String(line.dropFirst(8)) }
        }, onExit: { _ in
            Engine.shared.report("\(launcher.name): minimize main window: \(answer.isEmpty ? "no answer" : answer)")
        })
    }

    private func ended(_ launcherID: String, name: String, code: Int32) {
        guard open.removeValue(forKey: launcherID) != nil else { return }
        watchers.removeValue(forKey: launcherID)?.stop()
        unsaved.remove(launcherID)
        programs.removeValue(forKey: launcherID)
        reports.removeValue(forKey: launcherID)
        waiting.removeValue(forKey: launcherID)
        seenSince.removeValue(forKey: launcherID)
        ready.remove(launcherID)
        startedForGame.remove(launcherID)
        for game in GameLibrary.shared.customProfiles where game.startsThrough == launcherID { handed.removeValue(forKey: game.id) }
        let engine = Engine.shared
        engine.status = "\(name) closed."
        engine.report("\(name): session ended (exit \(code))")
        engine.refreshWineProcessCount()
        if open.isEmpty {
            timer?.invalidate()
            timer = nil
            gamePrograms = [:]
            stopping = []
            programsBefore = [:]
        }
        if let launcher = GameLibrary.shared.game(launcherID) { StoreLaunchers.shared.refresh(launcher) }
    }

    // MARK: Stop

    /// Stop on a launcher's tile ends its whole session; on one of its games only the game's own programs.
    func stop(_ game: Game) {
        let engine = Engine.shared
        if let session = open[game.id] {
            engine.status = "Closing \(game.name)…"
            engine.report("\(game.name): Stop")
            // launch.py ends the setup's Wine session when it is told to stop.
            session.process.terminate()
            let prefix = session.prefix, root = session.wineRoot
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, self.open[game.id]?.process === session.process else { return }
                engine.report("\(game.name): still open after 8 s, ending its Wine session")
                DispatchQueue.global(qos: .userInitiated).async {
                    let server = Process()
                    server.executableURL = URL(fileURLWithPath: root + "/bin/wineserver")
                    server.arguments = ["-k"]
                    var environment = ProcessInfo.processInfo.environment
                    environment["WINEPREFIX"] = prefix
                    server.environment = environment
                    server.standardOutput = FileHandle.nullDevice
                    server.standardError = FileHandle.nullDevice
                    try? server.run()
                    server.waitUntilExit()
                }
            }
            return
        }
        guard let launcher = game.startsThrough, open[launcher] != nil else { return }
        // Cancelled before it ran: nothing waits for it any more, and nothing is said when it does not come. A game its
        // launcher starts all the same shows as running, with Stop.
        handed.removeValue(forKey: game.id)
        byCode.removeValue(forKey: game.id)
        oneStart.removeValue(forKey: game.id)
        waiting[launcher]?.removeAll { $0 == game.id }
        if waiting[launcher]?.isEmpty != false { startedForGame.remove(launcher) }
        let owner = StoreLaunchers.programOwner(of: game), request = StoreLaunchers.programRequest()
        stopping.insert(owner)
        engine.status = "Stopping \(game.name)…"
        engine.report("\(game.name): Stop (its own programs only; \(GameLibrary.shared.game(launcher)?.name ?? "the launcher") stays open)")
        DispatchQueue.global(qos: .userInitiated).async {
            // Each process is checked again right before its signal: its number could be another one's by then.
            for program in request.look().games[owner] ?? [] where ProgramSorter.isSame(program.key) { kill(program.key.pid, SIGTERM) }
            Thread.sleep(forTimeInterval: 3)
            for program in request.look().games[owner] ?? [] where ProgramSorter.isSame(program.key) { kill(program.key.pid, SIGKILL) }
            Task { @MainActor in
                engine.status = "\(game.name) stopped."
                LauncherSessions.shared.look()
            }
        }
    }

    /// "Stop Rockstar" in a launcher's bar: ends the launcher and everything else in its Wine setup, also what this
    /// app has no session for (a hung program, or one left from before the app was started again). Other setups are
    /// left alone.
    func stopAll(of launcher: Game) {
        guard let setup = launcher.wineSetup else { return }
        let engine = Engine.shared, name = StoreLaunchers.shortName(launcher)
        let games = StoreLaunchers.games(of: launcher, in: GameLibrary.shared.games)
            .filter { engine.sortedPrograms.games[$0.id] != nil }.map(\.name)
        if !games.isEmpty, !NSEvent.modifierFlags.contains(.option) {
            let answer = Alerts.show(games.count == 1 ? "\(games[0]) is still running" : "\(games.count) games of \(launcher.name) are still running",
                                     "Stop \(name) closes \(games.count == 1 ? "it" : "them") too. Unsaved progress is lost.",
                                     buttons: ["Stop \(name)", "Cancel"])
            guard answer == 0 else { return }
        }
        // A run of the launcher or its game in the game slot (a Test Run) ends as with Stop.
        if let id = engine.runningGameID, let game = GameLibrary.shared.game(id),
           game.id == launcher.id || game.startsThrough == launcher.id { engine.stop() }
        let session = open[launcher.id]
        let prefix = session?.prefix ?? setup.url.path
        let root = session?.wineRoot ?? WineRuntimes.root(for: launcher).resolvingSymlinksInPath().path
        // Left-over processes are ended by their Wine only when that Wine is this setup's alone: the app's Wine, or one
        // another setup or game uses, runs other games too.
        let own = WineRuntimes.pack(setup.wine) != nil && WineRuntimes.root(setup.wine)?.resolvingSymlinksInPath().path == root
            && !WineSetupStore.allSetups().contains { $0.id != setup.id && $0.wine == setup.wine }
            && !GameLibrary.shared.profiles.contains { $0.debugWine == setup.wine && $0.wineSetupID != setup.id }
        engine.status = "Stopping \(launcher.name)…"
        engine.report("\(launcher.name): Stop \(name) (its Wine setup only\(own ? ", and its Wine" : ""))")
        session?.process.terminate()
        DispatchQueue.global(qos: .userInitiated).async {
            // The session ends its setup itself; then the setup's Wine server ends what is left.
            if let process = session?.process {
                for _ in 0..<25 where process.isRunning { Thread.sleep(forTimeInterval: 0.2) }
            }
            let server = Process()
            server.executableURL = URL(fileURLWithPath: root + "/bin/wineserver")
            server.arguments = ["-k"]
            var environment = ProcessInfo.processInfo.environment
            environment["WINEPREFIX"] = prefix
            environment["WINEDEBUG"] = "-all"
            server.environment = environment
            server.standardOutput = FileHandle.nullDevice
            server.standardError = FileHandle.nullDevice
            if (try? server.run()) != nil {
                for _ in 0..<25 where server.isRunning { Thread.sleep(forTimeInterval: 0.2) }
                if server.isRunning { server.terminate() }
            }
            var left: [ProgramKey] = []
            if own {
                for _ in 0..<15 {
                    left = ProgramSorter.processes(inside: root)
                    if left.isEmpty { break }
                    Thread.sleep(forTimeInterval: 0.2)
                }
                for key in left where ProgramSorter.isSame(key) { kill(key.pid, SIGKILL) }
            }
            let forced = left.count
            Task { @MainActor in
                engine.status = "\(launcher.name) stopped."
                engine.report("\(launcher.name): Stop \(name) done\(forced == 0 ? "" : ", \(forced) force-quit")")
                engine.refreshWineProcessCount()
            }
        }
    }

    // MARK: The programs of an open session

    /// The Windows programs running on the Wine in `root`, each as "<its folder>\<file>.exe" (lowercased), with their
    /// process ids. Wine shows a program's Windows path as its command; Wine's own helpers (C:\windows) are left out.
    nonisolated static func running(onWine root: String, inSetup prefix: String? = nil) -> [(pid: Int32, name: String)] {
        // Store launchers share the one Wine with every other setup: a program whose environment names another setup
        // (WINEPREFIX) is left out. Wine often shows no environment for a Windows program; such a program counts.
        var elsewhere: Set<Int32> = []
        if let prefix {
            let mine = Set([prefix, URL(fileURLWithPath: prefix).standardizedFileURL.path,
                            URL(fileURLWithPath: prefix).resolvingSymlinksInPath().path].map { "WINEPREFIX=\($0) " })
            for line in Shell.run("/bin/ps", ["-axEww", "-o", "pid=,command="]).output.split(separator: "\n") {
                let trimmed = line.drop { $0 == " " }
                guard let space = trimmed.firstIndex(of: " "), let pid = Int32(trimmed[..<space]) else { continue }
                let rest = String(trimmed[space...]) + " "
                if rest.contains(" WINEPREFIX="), !mine.contains(where: { rest.contains($0) }) { elsewhere.insert(pid) }
            }
        }
        var found: [(pid: Int32, name: String)] = []
        for line in Shell.run("/bin/ps", ["-axww", "-o", "pid=,command="]).output.split(separator: "\n") {
            let trimmed = line.drop { $0 == " " }
            guard let space = trimmed.firstIndex(of: " "), let pid = Int32(trimmed[..<space]) else { continue }
            let command = String(trimmed[space...]).drop { $0 == " " || $0 == "\"" }
            guard !elsewhere.contains(pid), Engine.programName(String(command)) != nil,
                  let exe = command.range(of: ".exe", options: .caseInsensitive),
                  Engine.executablePath(pid).hasPrefix(root + "/") else { continue }
            let parts = command[..<exe.upperBound].split(whereSeparator: { $0 == "\\" || $0 == "/" }).map { $0.lowercased() }
            guard let file = parts.last else { continue }
            found.append((pid, parts.count > 1 ? parts[parts.count - 2] + "\\" + file : file))
        }
        return found
    }

    /// A game handed over by its code that runs is done; one not seen within `codeWait` seconds is reported once
    /// (the launcher did not start it: an unknown code, a game it wants to update or repair first).
    fileprivate func checkCodeStarts() {
        for (id, since) in byCode {
            guard let game = GameLibrary.shared.game(id), let launcher = game.startsThrough, open[launcher] != nil else {
                byCode.removeValue(forKey: id)
                continue
            }
            // The starter also knows a game that came and went between two looks, or whose folder is not on record.
            if !running(game).isEmpty || reports[launcher]?.started(StoreLaunchers.programOwner(of: game), since: programsBefore[id] ?? 0) == true {
                byCode.removeValue(forKey: id)
            } else if Date().timeIntervalSince(since) > codeWait {
                byCode.removeValue(forKey: id)
                handed.removeValue(forKey: id)
                let name = game.name.isEmpty ? "The game" : game.name
                let launcherName = GameLibrary.shared.game(launcher)?.name ?? "The launcher"
                Engine.shared.status = "\(launcherName) did not start \(name). Press Play in \(launcherName)."
                Engine.shared.report("\(name): \(launcherName) did not start it within \(Int(codeWait)) s of its start code \(game.launcherLaunchCode ?? "")")
            }
        }
    }

    /// A launcher is up when its own main program (the profile's `mainProgram`; any program of it when none is named)
    /// has been running for `readySeconds`. Games that waited for it are handed over then, one per look.
    private func handWaitingGames() {
        for (id, session) in open {
            guard let launcher = GameLibrary.shared.game(id) else { continue }
            let spec = StoreLaunchers.spec(for: launcher)
            let running = programs[id] ?? []
            let main = spec?.mainProgram.map { "\\" + $0.lowercased() }
            let up = main.map { wanted in running.contains { $0.hasSuffix(wanted) } } ?? !running.isEmpty
            if !up {
                seenSince.removeValue(forKey: id)
                // The launcher's programs are gone but its session is not over yet: nothing can be handed to it.
                if ready.contains(id), Date().timeIntervalSince(session.began) > 30 { ready.remove(id) }
                continue
            }
            let since = seenSince[id] ?? Date()
            seenSince[id] = since
            guard Date().timeIntervalSince(since) >= (spec?.readySeconds ?? 10) else { continue }
            ready.insert(id)
            if let next = waiting[id]?.first {
                waiting[id]?.removeFirst()
                if let game = GameLibrary.shared.game(next) { hand(game, to: launcher) }
            }
        }
    }

    /// What the starters have said since the last look: a game that has ended, and how. A game the user stopped, and one
    /// that ended normally, only go into the log.
    private func take(_ newer: [String: StarterReport], owners: [String: ProgramPlace]) {
        let engine = Engine.shared
        for (id, report) in newer where open[id] != nil {
            var kept = reports[id] ?? LauncherReport()
            let earlier = Set(kept.running.keys)
            let ends = kept.take(report, owner: { owners[$0] })
            reports[id] = kept
            let launcherName = GameLibrary.shared.game(id)?.name ?? "The launcher"
            for game in kept.running.keys where !earlier.contains(game) {
                stopping.remove(game)
                engine.report("\(GameLibrary.shared.game(game)?.name ?? "A game"): started by \(launcherName)")
            }
            let starter = GameLibrary.shared.game(id).flatMap { StoreLaunchers.spec(for: $0)?.starterPattern?.lowercased() }
            for end in ends {
                // Only the small program that hands the game to its launcher (Play*.exe): the game itself comes next.
                if let starter, end.names.allSatisfy({ fnmatch(starter, $0, 0) == 0 }) { continue }
                let name = GameLibrary.shared.game(end.game)?.name ?? "A game", code = StarterReport.text(end.code)
                let seconds = Date().timeIntervalSince(end.began), stopped = stopping.remove(end.game) != nil
                handed.removeValue(forKey: end.game)
                engine.report("\(name): ended after \(Engine.duration(seconds))" + (stopped ? " (Stop)" : ", exit \(code)" + (end.hadWindow ? "" : ", no window was seen")))
                guard !stopped, end.crashed else { continue }
                engine.status = "\(name) ended with an error (\(code))."
                if !end.hadWindow || seconds < 30 { engine.failureNote[end.game] = "Ended with an error (\(code)) after \(Engine.duration(seconds))." }
            }
        }
    }

    private func startLooking() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in LauncherSessions.shared.look() }
        }
    }

    /// Every 3 s while a launcher is open, off the main thread: which programs run in each session.
    func look() {
        guard !looking, !open.isEmpty else { return }
        looking = true
        let roots = open.mapValues { ($0.wineRoot, $0.prefix) }, request = StoreLaunchers.programRequest()
        let starterFiles = open.mapValues(\.starterFile)
        DispatchQueue.global(qos: .utility).async {
            var found: [String: Set<String>] = [:]
            for (id, (root, prefix)) in roots { found[id] = Set(Self.running(onWine: root, inSetup: prefix).map(\.name)) }
            let games = request.look().games.mapValues { Set($0.map(\.file)) }
            let said = starterFiles.compactMapValues(StarterReport.read).filter { $0.value.follows }
            let owners = request.owners(of: Set(said.values.flatMap { $0.programs.compactMap(\.file) }))
            Task { @MainActor in
                let sessions = LauncherSessions.shared
                sessions.looking = false
                sessions.take(said, owners: owners)
                // The starter's word first; the looks add what is not under it.
                var current = found.filter { sessions.open[$0.key] != nil }
                for (id, report) in sessions.reports where current[id] != nil { current[id]?.formUnion(report.allRunning) }
                if sessions.programs != current { sessions.programs = current }
                var running = sessions.open.isEmpty ? [:] : games
                for report in sessions.reports.values {
                    for game in Set(running.keys).union(report.running.keys) { running[game] = report.corrected(running[game] ?? [], of: game) }
                }
                running = running.filter { !$0.value.isEmpty }
                if sessions.gamePrograms != running { sessions.gamePrograms = running }
                StoreLaunchers.shared.checkInstalls()
                sessions.handWaitingGames()
                // A handed game that now runs, or never showed, is no longer "starting". The launcher's starter
                // (Play*.exe) hands the game to the launcher and ends before the game's own program shows: it does not
                // count, so the tile does not fall back to Play in between.
                for (id, since) in sessions.handed {
                    let game = GameLibrary.shared.game(id)
                    if game.map(sessions.runsBeyondStarter) == true || Date().timeIntervalSince(since) > 180 { sessions.handed.removeValue(forKey: id) }
                }
                sessions.checkCodeStarts()
            }
        }
    }
}
