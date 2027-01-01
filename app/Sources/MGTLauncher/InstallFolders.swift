import Foundation

/// Per-store install folders. None is set at first: the first install from a store offers to
/// remember its folder ("Always install GOG games here"); Settings › Accounts shows it under the store, with Change
/// and Forget. Kept in UserDefaults ("installFolder.<store>"); forgetting one changes nothing on disk. A store
/// without one falls back to the last folder used for any install, then to the drive of an existing game.
@MainActor
final class InstallFolders: ObservableObject {
    static let shared = InstallFolders()
    @Published private(set) var folders: [Store: URL] = [:]

    private init() {
        for store in Store.allCases {
            if let path = UserDefaults.standard.string(forKey: Self.key(store)) {
                folders[store] = URL(fileURLWithPath: path, isDirectory: true)
            }
        }
    }

    private static func key(_ store: Store) -> String { "installFolder.\(store.rawValue)" }

    func folder(for store: Store) -> URL? { folders[store] }

    func set(_ url: URL, for store: Store) {
        folders[store] = url
        UserDefaults.standard.set(url.path, forKey: Self.key(store))
    }

    func forget(_ store: Store) {
        folders[store] = nil
        UserDefaults.standard.removeObject(forKey: Self.key(store))
    }

    /// True when `url` is this store's folder.
    func isDefault(_ url: URL?, for store: Store) -> Bool {
        guard let url, let saved = folders[store] else { return false }
        return url.standardizedFileURL.path == saved.standardizedFileURL.path
    }

    /// The name of the external drive `url` is on when that drive is not connected (/Volumes/<name> missing), else nil.
    nonisolated static func missingDrive(_ url: URL?) -> String? {
        guard let url else { return nil }
        let parts = url.standardizedFileURL.pathComponents
        guard parts.count >= 3, parts[1] == "Volumes" else { return nil }
        return FileManager.default.fileExists(atPath: "/Volumes/\(parts[2])") ? nil : parts[2]
    }

    /// "Games › MGT › GOG Games": the drive and the last folders, for a settings line.
    nonisolated static func shortPath(_ url: URL) -> String {
        let parts = url.standardizedFileURL.pathComponents
        if parts.count >= 3, parts[1] == "Volumes" {
            return parts.dropFirst(2).joined(separator: " › ")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path.hasPrefix(home + "/") {
            return (["Home"] + path.dropFirst(home.count + 1).split(separator: "/").map(String.init)).joined(separator: " › ")
        }
        return parts.dropFirst().joined(separator: " › ")
    }
}
