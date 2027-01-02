import Foundation

/// Every on-disk location MGT Launcher uses. Runtime data lives in ~/Library/Application Support/MGT Launcher.
enum Paths {
    static let support: URL = {
        var url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MGT Launcher", isDirectory: true)
        #if DEBUG
        // Debug-only: a build with a data folder of its own (MGTNext: MGTDataFolder in its Info.plist).
        if let own = ownDataFolder { url = own }
        // Debug-only: run against a scratch data folder so tests never touch the real library.
        if let override = ProcessInfo.processInfo.environment["MGT_SUPPORT_DIR"], !override.isEmpty {
            url = URL(fileURLWithPath: override, isDirectory: true)
        }
        #endif
        // A folder on a disk that isn't connected is never made: it would land on the startup disk (dataFolderProblem).
        guard dataFolderProblem == nil else { return url }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // The GOG token lives here, so the folder stays private.
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }()

    /// Debug builds: the data folder the app was built with (build_app.sh MGT_FLAVOR=next writes MGTDataFolder into
    /// Info.plist), or nil for the usual one.
    static var ownDataFolder: URL? {
        #if DEBUG
        guard let path = Bundle.main.object(forInfoDictionaryKey: "MGTDataFolder") as? String, path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
        #else
        return nil
        #endif
    }

    /// What to say when the app's own data folder (ownDataFolder) is on a disk that isn't connected, else nil. The app
    /// then says so and quits at start (MGTLauncherApp), before anything reads or writes data.
    static let dataFolderProblem: String? = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MGT_SUPPORT_DIR"]?.isEmpty == false { return nil }
        guard let folder = ownDataFolder else { return nil }
        let parts = folder.standardizedFileURL.pathComponents   // "/", "Volumes", <disk>, ...
        guard parts.count >= 3, parts[1] == "Volumes" else { return nil }
        let disk = URL(fileURLWithPath: "/Volumes/\(parts[2])", isDirectory: true)
        if (try? disk.resourceValues(forKeys: [.isVolumeKey]))?.isVolume == true { return nil }
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "MGT Launcher"
        return "\(name) keeps its data on the disk “\(parts[2])”, which isn't connected (\(folder.path)). "
            + "Connect the disk, then open \(name) again."
        #else
        return nil
        #endif
    }()

    // MARK: The data folder's layout (layout 2, 2026-12-16; DataFolderLayout moves a folder of layout 1 once)
    // Settings/   the user's choices          Library/  the games and how each is set up
    // Cache/      rebuilt by the app          Stores/   sign-ins and the store tools' own records (0700)
    // Wine Setups/, Logs/, MGT Cache.noindex/ (shader caches), and when used Drivers/, Backups/, Separate Prefixes/.
    // No loose file at the top. A file's folder is made when its path is asked for, except the folders that may stay
    // unused (Backups, Drivers, Windows PCs, Separate Prefixes): their writers make them.

    static var settingsFolder: URL { folder("Settings") }
    static var libraryFolder: URL { folder("Library") }
    static var cacheFolder: URL { folder("Cache") }
    static var storesFolder: URL { privateFolder("Stores") }

    /// Settings/: Settings.json, Log Presets.json, Trace Presets.json.
    static func settingsFile(_ name: String) -> URL { settingsFolder.appendingPathComponent(name) }
    /// Library/: Library.json, Library state.json, Order.json, Lists.json, Notes.json, Wine Setups.json, Machine.json.
    static func libraryFile(_ name: String) -> URL { libraryFolder.appendingPathComponent(name) }
    /// Cache/Sizes/: Game sizes.json, storage-sizes.json, shader-cache-sizes.json.
    static func sizesFile(_ name: String) -> URL { folder("Cache/Sizes").appendingPathComponent(name) }
    /// Cache/Stores/: the stores' game lists (<store>-library.json), store-images/, areweanticheatyet.json.
    static var storeCache: URL { folder("Cache/Stores") }
    /// Cache/Tools/: gogdl, winetricks, GOG's redistributables.
    static var tools: URL { folder("Cache/Tools") }
    /// Stores/GOG/: auth.json (600), scripts-applied.json, save-sync.ts.
    static var gog: URL { privateFolder("Stores/GOG") }
    /// Stores/Launchers/: the store launchers' installers (.exe, .mgt.json) and launcher-installs.json.
    static var launcherInstallers: URL { folder("Stores/Launchers") }
    static var steamGridDBKey: URL { storesFolder.appendingPathComponent("steamgriddb-key") }
    /// Stores/Xbox/: Xodus (its HOME, Xodus/) and what MGT Launcher keeps for Xbox games.
    nonisolated static var xbox: URL { privateFolder("Stores/Xbox") }

    static var profiles: URL { folder("Library/Profiles") }
    static var customProfiles: URL { folder("Library/Profiles/Custom") }
    static var profileOverrides: URL { folder("Library/Profiles/Overrides") }
    /// The signed pack of game profiles in use, newer than the app's own (ProfilePack, ProfileStore), and beside it the one that
    /// is recommended and what the last update did (ProfileUpdates).
    static var onlineProfiles: URL { profiles.appendingPathComponent("Online/profiles.json") }
    static var offeredProfiles: URL { profiles.appendingPathComponent("Online/offered.json") }
    static var lastProfileUpdate: URL { profiles.appendingPathComponent("Online/last update.json") }
    /// <game id>.json: the profile a played game last ran with, before an update changed it (KeptProfiles).
    static var keptProfiles: URL { profiles.appendingPathComponent("Kept", isDirectory: true) }
    /// Debug builds: the profiles saved on this Mac (Save as Profile); each counts at once. Made by its writer.
    static var localProfiles: URL { profiles.appendingPathComponent("Local", isDirectory: true) }
    static var checkedProfiles: URL { profiles.appendingPathComponent("checked.json") }
    /// Debug builds: profile drafts (was Profile Drafts at the top).
    static var profileDrafts: URL { profiles.appendingPathComponent("Drafts", isDirectory: true) }
    static var groups: URL { folder("Library/Groups") }
    static var mods: URL { libraryFolder.appendingPathComponent("Mods", isDirectory: true) }
    /// Per-game prefixes of run 1, read only (a folder from before 2026-11-30 may still have some). Never made.
    static var prefixes: URL { support.appendingPathComponent("Prefixes", isDirectory: true) }
    /// Not made here: its writers make it (madeFolder).
    static var backups: URL { support.appendingPathComponent("Backups", isDirectory: true) }
    /// Game logs, in the one Logs folder (LogFolder). Not made here: the log writer makes it, off the main thread.
    static var sessions: URL { logs.appendingPathComponent("Sessions", isDirectory: true) }
    /// Legendary keeps its config and Epic tokens here (LEGENDARY_CONFIG_PATH), mode 0700/0600.
    static var legendaryConfig: URL { privateFolder("Stores/Epic") }
    static var legendary: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/legendary")
    }
    /// nile keeps its config and Amazon tokens here (NILE_CONFIG_PATH/nile), mode 0700/0600.
    static var nileConfig: URL { privateFolder("Stores/Amazon") }
    /// nile runs from source on the bundled Python: python3 -I run_nile.py <arguments>.
    static var nileRunner: URL { resources.appendingPathComponent("nile/run_nile.py") }
    /// Custom and trial drivers. Not made here: DriverStore makes it when it adds one.
    static var drivers: URL { support.appendingPathComponent("Drivers", isDirectory: true) }
    /// Every graphics driver of the app, one folder each (Contents/Resources/graphics/<name>).
    static var graphics: URL { resources.appendingPathComponent("graphics", isDirectory: true) }
    /// Debug builds: drivers in the Drivers folder's form (with a driver.json) that come with the app, among the others.
    static var bundledDrivers: URL { graphics }
    /// A custom driver's folder: the one in Drivers, else the app's own of that name.
    static func driverFolder(_ name: String) -> URL {
        let own = drivers.appendingPathComponent(name, isDirectory: true)
        if FileManager.default.fileExists(atPath: own.appendingPathComponent("driver.json").path) { return own }
        let bundled = bundledDrivers.appendingPathComponent(name, isDirectory: true)
        return FileManager.default.fileExists(atPath: bundled.appendingPathComponent("driver.json").path) ? bundled : own
    }
    /// Whether that driver is the app's own: it cannot be removed, and a folder of its name in Drivers takes its place.
    static func isBundledDriver(_ name: String) -> Bool {
        driverFolder(name).path.hasPrefix(bundledDrivers.path + "/")
    }
    static var covers: URL { folder("Library/Covers") }
    /// The user's own Windows PCs (one .json each; the ready-made ones are in the app). Not made here: made at the
    /// first one saved.
    static var windowsPCs: URL { settingsFolder.appendingPathComponent("Windows PCs", isDirectory: true) }
    /// The one Logs folder (central logging): the default or the one the user chose (LogFolder). Not made here.
    static var logs: URL { LogFolder.current }

    /// The ARM Wine + FEX runtime (runtime/), bundled in the app.
    static var wine: URL { resources.appendingPathComponent("wine", isDirectory: true) }
    /// Where custom Wine setups go by default, and also the two shared ones.
    static var wineSetups: URL { support.appendingPathComponent("Wine Setups", isDirectory: true) }
    /// Folder names of the shared setups inside Wine Setups; reserved, so no custom setup takes them.
    static let sharedSetupFolderNames = ["MGTShared64", "MGTShared32"]
    /// The setup 64-bit games share: Wine Setups/MGTShared64.
    static var prefix: URL { wineSetups.appendingPathComponent(sharedSetupFolderNames[0], isDirectory: true) }
    /// The setup 32-bit games share: Wine Setups/MGTShared32.
    static var olderPrefix: URL { wineSetups.appendingPathComponent(sharedSetupFolderNames[1], isDirectory: true) }
    /// A game with a prefix of its own (not Prefixes/, which holds the old per-game prefixes kept on disk).
    static var separatePrefixes: URL { support.appendingPathComponent("Separate Prefixes", isDirectory: true) }
    static func separatePrefix(_ id: String) -> URL {
        support.appendingPathComponent("Separate Prefixes/\(id)", isDirectory: true)
    }
    static var wineVersionFile: URL { wine.appendingPathComponent("VERSION") }
    static var fexVersionFile: URL { wine.appendingPathComponent("FEX-VERSION") }
    static var gogAuth: URL { gog.appendingPathComponent("auth.json") }
    static var appLog: URL { logs.appendingPathComponent("app.log") }


    private static func folder(_ name: String) -> URL {
        let url = support.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A folder readable only by the user (sign-ins), and Stores/ above it.
    private static func privateFolder(_ name: String) -> URL {
        let fm = FileManager.default
        var url = support
        for part in name.split(separator: "/") {
            url.appendPathComponent(String(part), isDirectory: true)
            if !fm.fileExists(atPath: url.path) {
                try? fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    /// A folder that is not made until something is written into it (Backups, Drivers, Windows PCs): call before writing.
    @discardableResult
    static func madeFolder(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // Bundle contents
    static var resources: URL { Bundle.main.resourceURL ?? URL(fileURLWithPath: ".") }
    static var engineScript: URL { resources.appendingPathComponent("engine/launch.py") }
    static var python: URL { resources.appendingPathComponent("python/bin/python3") }
}
