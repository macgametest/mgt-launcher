import Foundation

/// Windows links (symbolic links and junctions) as Wine keeps them on the Mac: an entry named "<name>?" with the
/// link's Windows reparse data in its `user.WINEREPARSE` attribute. The Mac does not follow them, so a path through one
/// is read here. Only reading; nothing is changed.
enum WineLinks {
    private static let attribute = "user.WINEREPARSE"
    private static let symbolicLink: UInt32 = 0xA000_000C
    private static let junction: UInt32 = 0xA000_0003

    /// `relative` ("EA Desktop/EADesktop.exe") under `folder`, with every Windows link on the way followed. Nil when a
    /// part is missing or a link can't be read. The file at the end is not checked.
    static func resolve(_ relative: String, in folder: URL) -> URL? {
        let fm = FileManager.default
        var current = folder
        let parts = relative.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
        for (index, part) in parts.enumerated() {
            let plain = current.appendingPathComponent(part)
            if fm.fileExists(atPath: plain.path) || index == parts.count - 1 && !isLink(current.appendingPathComponent(part + "?")) {
                current = plain
                continue
            }
            guard let target = target(of: current.appendingPathComponent(part + "?"), from: current) else { return nil }
            current = target
        }
        return current
    }

    private static func isLink(_ url: URL) -> Bool { data(url) != nil }

    private static func data(_ url: URL) -> [UInt8]? {
        let size = getxattr(url.path, attribute, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 20, size <= 65_536 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard getxattr(url.path, attribute, &bytes, size, 0, XATTR_NOFOLLOW) == size else { return nil }
        return bytes
    }

    /// Where the link at `entry` (in the folder `parent`) points, as a Mac path.
    private static func target(of entry: URL, from parent: URL) -> URL? {
        guard let bytes = data(entry) else { return nil }
        func u16(_ at: Int) -> Int { at + 1 < bytes.count ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : 0 }
        let tag = UInt32(u16(0)) | UInt32(u16(2)) << 16
        // Header: tag (4), data length (2), reserved (2); then the names' offsets and lengths (8); a symbolic link
        // has its flags (4) before the names.
        let names: Int, relative: Bool
        switch tag {
        case symbolicLink:
            names = 20
            relative = u16(16) & 1 == 1
        case junction:
            names = 16
            relative = false
        default:
            return nil
        }
        // The print name is the plain path; the substitute name ("\??\C:\...") is the fallback.
        var path = name(bytes, at: names + u16(12), length: u16(14))
        if path.isEmpty { path = name(bytes, at: names + u16(8), length: u16(10)) }
        guard !path.isEmpty else { return nil }
        let parts = { (text: Substring) in text.split(separator: "\\").map(String.init) }
        if relative {
            var url = parent
            for part in parts(Substring(path)) {
                url = part == ".." ? url.deletingLastPathComponent() : part == "." ? url : url.appendingPathComponent(part)
            }
            return url
        }
        // An absolute Windows path: its drive through the setup's dosdevices (the Mac links Wine made for its drives).
        if path.hasPrefix("\\??\\") { path.removeFirst(4) }
        guard path.count >= 2, path.dropFirst().first == ":", let setup = setupFolder(of: parent) else { return nil }
        let drive = setup.appendingPathComponent("dosdevices").appendingPathComponent(path.prefix(2).lowercased())
            .resolvingSymlinksInPath()
        return parts(path.dropFirst(2)).reduce(drive) { $0.appendingPathComponent($1) }
    }

    private static func name(_ bytes: [UInt8], at offset: Int, length: Int) -> String {
        guard length > 0, offset >= 0, offset + length <= bytes.count else { return "" }
        let units = stride(from: offset, to: offset + length - 1, by: 2).map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 }
        return String(decoding: units, as: UTF16.self)
    }

    /// The Wine setup (the folder with drive_c) that `url` is in.
    private static func setupFolder(of url: URL) -> URL? {
        var current = url
        while current.path != "/" {
            if current.lastPathComponent == "drive_c" { return current.deletingLastPathComponent() }
            current = current.deletingLastPathComponent()
        }
        return nil
    }
}
