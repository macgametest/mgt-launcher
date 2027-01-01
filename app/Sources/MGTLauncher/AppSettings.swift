import Foundation

/// Settings.json in the MGT Launcher folder: the app's settings (theme, layout, install folders per store, Test Run
/// choices, …), so the folder carries everything when it moves to another Mac. macOS's own settings file
/// (~/Library/Preferences/com.mgt.launcher.plist) stays the working copy the app reads; Settings.json is loaded into
/// it at start and written whenever a setting changes. Window positions and other macOS keys stay out: they belong to
/// the Mac's screens. A first start with this version writes Settings.json from the current settings.
@MainActor
enum AppSettings {
    static var url: URL { Paths.settingsFile("Settings.json") }

    private static var observer: NSObjectProtocol?
    private static var pending: DispatchWorkItem?
    private static var lastWritten: Data?

    /// Keys that belong to this Mac, not to the user's setup.
    static func portable(_ key: String) -> Bool {
        !(key.hasPrefix("NS") || key.hasPrefix("Apple") || key.hasPrefix("com.apple") || key.hasPrefix("_"))
    }

    /// The bundle id before 2026-11-19; its settings file was com.mgt.MGTLauncher.plist.
    static var oldDomain: String {
        #if DEBUG
        // Debug-only: MGT_OLD_SETTINGS_DOMAIN=<name> tests the move on a copy of the app without the real settings.
        if let name = ProcessInfo.processInfo.environment["MGT_OLD_SETTINGS_DOMAIN"], !name.isEmpty { return name }
        #endif
        return "com.mgt.MGTLauncher"
    }

    /// At launch, before anything reads a setting: an app that has no settings of its own yet takes the old bundle
    /// id's settings (window positions included), then the old settings are removed through macOS's settings service,
    /// so no stale copy comes back. Settings.json in the MGT Launcher folder would restore most of them anyway.
    static func moveOldSettings() {
        let defaults = UserDefaults.standard
        guard let current = Bundle.main.bundleIdentifier, current != oldDomain,
              let old = defaults.persistentDomain(forName: oldDomain), !old.isEmpty else { return }
        if (defaults.persistentDomain(forName: current) ?? [:]).isEmpty {
            defaults.setPersistentDomain(old, forName: current)
        }
        defaults.removePersistentDomain(forName: oldDomain)
    }

    /// At launch, before any window reads a setting.
    static func start() {
        // A debug run on scratch data (MGT_SUPPORT_DIR) never loads its Settings.json into the user's real settings.
        let scratch = !(ProcessInfo.processInfo.environment["MGT_SUPPORT_DIR"] ?? "").isEmpty
        if !scratch, let data = try? Data(contentsOf: url),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let defaults = UserDefaults.standard
            for (key, value) in object where portable(key) {
                if let plain = decode(value) { defaults.set(plain, forKey: key) }
            }
            lastWritten = data
        }
        // Folders inside the data folder are kept relative to it (the data folder is movable): a full path saved
        // before, also one into another data folder (a copy, an import), becomes relative once.
        if !scratch {
            for key in [ShaderCaches.rootKey, LogFolder.settingKey] {
                guard let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty else { continue }
                let relative = DataFolderPath.stored(DataFolderPath.resolved(saved))
                if relative != saved { UserDefaults.standard.set(relative, forKey: key) }
            }
        }
        write()
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { scheduleWrite() }
        }
    }

    private static func scheduleWrite() {
        pending?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { write() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Before an export: Settings.json as the settings are now, written at once.
    static func writeNow() {
        pending?.cancel()
        let domain = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "com.mgt.launcher") ?? [:]
        var object: [String: Any] = [:]
        for (key, value) in domain where portable(key) { if let json = encode(value) { object[key] = json } }
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            try? DataFolderPath.write(data, to: url)
            lastWritten = data
        }
    }

    /// Writes Settings.json when the settings differ from what was last written (moving a window changes nothing here).
    static func write() {
        let domain = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "com.mgt.launcher") ?? [:]
        var object: [String: Any] = [:]
        for (key, value) in domain where portable(key) {
            if let json = encode(value) { object[key] = json }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              data != lastWritten else { return }
        lastWritten = data
        let target = url
        DispatchQueue.global(qos: .utility).async { try? DataFolderPath.write(data, to: target) }
    }

    /// Property-list values as JSON: data and dates are wrapped ({"$data": base64}, {"$date": ISO 8601}).
    private static func encode(_ value: Any) -> Any? {
        switch value {
        case let data as Data: return ["$data": data.base64EncodedString()]
        case let date as Date: return ["$date": ISO8601DateFormatter().string(from: date)]
        case let array as [Any]: return array.compactMap(encode)
        case let dictionary as [String: Any]: return dictionary.compactMapValues(encode)
        case is String, is NSNumber: return value
        default: return nil
        }
    }

    private static func decode(_ value: Any) -> Any? {
        if let dictionary = value as? [String: Any] {
            if dictionary.count == 1, let text = dictionary["$data"] as? String { return Data(base64Encoded: text) }
            if dictionary.count == 1, let text = dictionary["$date"] as? String { return ISO8601DateFormatter().date(from: text) }
            return dictionary.compactMapValues(decode)
        }
        if let array = value as? [Any] { return array.compactMap(decode) }
        if value is NSNull { return nil }
        return value
    }
}
