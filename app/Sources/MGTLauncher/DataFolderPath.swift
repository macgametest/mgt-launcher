import Foundation

/// The data folder is movable: a Finder move or copy, an export/import, another Mac or user, and it works
/// unchanged. So a path into it is saved relative to it ("Wine Setups/Ubisoft"; "." for the folder itself), never full.
/// In memory the app keeps full paths: saving goes through `stored(_:)`, loading through `resolved(_:)`. A saved path
/// with a leading "/" is outside the data folder (a game on another disk) and is used as it is.
/// Nothing saved may hold a new full path into the data folder.
enum DataFolderPath {
    /// The data folder as it is now, and the same with links resolved (a folder reached through a link).
    nonisolated private static let roots: [String] = {
        let plain = Paths.support.standardizedFileURL.path
        let real = Paths.support.resolvingSymlinksInPath().path
        return plain == real ? [plain] : [plain, real]
    }()

    /// Top-level folders of the data folder that saved paths point into. Only used to read data saved before paths
    /// were relative (a full path into another data folder: a copy, an import, MGTNext's folder).
    nonisolated private static let topLevel: Set<String> = Set([
        "Wine Setups", "Separate Prefixes", "Prefixes", "prefix", "prefix-older", "Drivers", "Logs", "Backups",
        "Settings", "Library", "Cache", "Stores",
        ShaderCaches.rootName, "MGT-Proton Cache", "DXVK Cache", "Zink Cache", "Driver Caches",
    ]).union(moved.keys)

    /// Top-level folders of layout 1 and their place in layout 2 (DataFolderLayout): a path saved before the move
    /// ("Covers/x.jpg", "Installers/…") is read at its new place and saved again in the new form.
    nonisolated static let moved: [String: String] = [
        "Covers": "Library/Covers", "Mods": "Library/Mods", "Profiles": "Library/Profiles", "Groups": "Library/Groups",
        "Profile Drafts": "Library/Profiles/Drafts", "Windows PCs": "Settings/Windows PCs",
        "Installers": "Stores/Launchers", "Xbox": "Stores/Xbox", "legendary": "Stores/Epic", "nile": "Stores/Amazon",
        "cache": "Cache/Stores", "Tools": "Cache/Tools", "bin": "Cache/Tools", "redist": "Cache/Tools/redist",
        "Program Names.noindex": "Cache/Program Names.noindex",
    ]

    /// A relative path of layout 1 in layout 2 ("Covers/x.jpg" -> "Library/Covers/x.jpg"), or nil. Case matters: the old
    /// "cache" is not the new "Cache".
    nonisolated static func movedPath(_ relative: String) -> String? {
        let first = relative.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let head = first.first, let new = moved[String(head)] else { return nil }
        return first.count > 1 ? new + "/" + first[1] : new
    }

    /// A full path as saved: relative when it is inside the data folder, else unchanged.
    nonisolated static func stored(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        for root in roots {
            if path == root { return "." }
            if path.hasPrefix(root + "/") { return String(path.dropFirst(root.count + 1)) }
        }
        return path
    }

    /// A saved path as used: a relative one is inside the data folder as it is now. A full one is used as it is, but
    /// for one saved before paths were relative that points into a data folder elsewhere and whose part from a known
    /// top-level folder on is here: that one is taken as inside this folder (`older` says so, so it is saved again).
    nonisolated static func resolved(_ saved: String, older: UnsafeMutablePointer<Bool>? = nil) -> String {
        if saved.isEmpty { return saved }
        if saved == "." { return roots[0] }
        guard saved.hasPrefix("/") else {
            // Saved before the data folder's layout 2: its new place, when the old one is gone (moved).
            if let new = movedPath(saved), !FileManager.default.fileExists(atPath: roots[0] + "/" + saved) {
                older?.pointee = true
                return roots[0] + "/" + new
            }
            return roots[0] + "/" + saved
        }
        if roots.contains(where: { saved == $0 || saved.hasPrefix($0 + "/") }) { return saved }
        let parts = saved.split(separator: "/", omittingEmptySubsequences: true)
        for (index, part) in parts.enumerated() where topLevel.contains(String(part)) {
            let relative = parts[index...].joined(separator: "/")
            let local = roots[0] + "/" + (movedPath(relative) ?? relative)
            if FileManager.default.fileExists(atPath: local) {
                older?.pointee = true
                return local
            }
        }
        return saved
    }

    /// A dictionary keyed by paths (sizes, found flags), as saved and as used.
    nonisolated static func storedKeys<Value>(_ dictionary: [String: Value]) -> [String: Value] {
        Dictionary(dictionary.map { (stored($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    nonisolated static func resolvedKeys<Value>(_ dictionary: [String: Value]) -> [String: Value] {
        Dictionary(dictionary.map { (resolved($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    /// Debug builds: says in the app's log when a file saved into the data folder still holds the data folder's full
    /// path (a path field that does not go through `stored`). A test fails on the same.
    nonisolated static func check(_ data: Data, savedTo file: URL) {
        #if DEBUG
        guard roots.contains(where: { file.standardizedFileURL.path.hasPrefix($0 + "/") }) else { return }
        for root in roots {
            for form in [root, root.replacingOccurrences(of: "/", with: "\\/")] where data.range(of: Data(form.utf8)) != nil {
                NSLog("MGT data folder: a full path into the data folder was saved in %@", file.path)
                return
            }
        }
        #endif
    }

    /// Writes a file of the app's own into the data folder (atomically), with the check above.
    nonisolated static func write(_ data: Data, to file: URL) throws {
        check(data, savedTo: file)
        // Folders made only when something is saved into them (Windows PCs, Backups) may not be there yet.
        let folder = file.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try data.write(to: file, options: .atomic)
    }
}
