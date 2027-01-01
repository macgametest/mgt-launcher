import Foundation

/// A store launcher's game on its games drive is saved the way the launcher itself records it, in Windows form
/// ("G:\Rockstar Games\GTA V\PlayGTAV.exe"), not as a full Mac path: the drive is a link in the launcher's Wine setup
/// (`dosdevices/g:`) to a Mac folder or disk that can change (Change…, another Mac, a copy of the data). In memory the
/// app keeps full Mac paths: saving goes through `stored`, loading through `resolved`, as with DataFolderPath.
/// Foundation only (a test builds it alone).
enum LauncherDrivePath {
    /// "G:\…" or "G:": a path in Windows form with a drive letter.
    static func isWindowsForm(_ saved: String) -> Bool {
        let characters = Array(saved.prefix(3))
        guard characters.count >= 2, characters[0].isASCII, characters[0].isLetter, characters[1] == ":" else { return false }
        return characters.count == 2 || characters[2] == "\\"
    }

    /// The Mac path of a saved Windows-form path, through the setup's drive link, with links resolved as the
    /// launcher's own records are read (realpath). A drive that is not there (its letter was changed) gives the path
    /// through the link's place in the setup, which is not there either: the game shows as not found, and saving it
    /// again gives the same Windows form.
    static func resolved(_ saved: String, setup: URL) -> String {
        guard isWindowsForm(saved) else { return saved }
        let letter = String(saved.prefix(1)).lowercased()
        let parts = saved.dropFirst(2).split(separator: "\\").map(String.init).filter { !$0.isEmpty && $0 != "." }
        let link = devices(of: setup).appendingPathComponent(letter + ":")
        let base = target(of: link).map(real) ?? link.path
        return parts.isEmpty ? base : base + "/" + parts.joined(separator: "/")
    }

    /// A full Mac path as saved: in Windows form when it is inside drive `letter` of the setup (the folder the link
    /// points to, with or without its links resolved, or the link's own place); else unchanged.
    static func stored(_ path: String, letter: String, setup: URL) -> String {
        guard path.hasPrefix("/"), let letter = letter.uppercased().first, letter.isASCII, letter.isLetter else { return path }
        let link = devices(of: setup).appendingPathComponent(letter.lowercased() + ":")
        var bases = [link.path]
        if let target = target(of: link) { bases += [target, real(target)] }
        for base in bases {
            let base = base.count > 1 && base.hasSuffix("/") ? String(base.dropLast()) : base
            guard let rest = inside(path, base) else { continue }
            let parts = rest.split(separator: "/").map(String.init)
            return "\(letter):\\" + parts.joined(separator: "\\")
        }
        return path
    }

    private static func devices(of setup: URL) -> URL { setup.appendingPathComponent("dosdevices", isDirectory: true) }

    /// Where a drive link points, as an absolute path; nil when it is not a link.
    private static func target(of link: URL) -> String? {
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else { return nil }
        if destination.hasPrefix("/") { return destination }
        return link.deletingLastPathComponent().appendingPathComponent(destination).standardizedFileURL.path
    }

    /// The path with every link resolved (as Python's realpath, which the engine uses); the path itself when it is not
    /// there (a disk that is away).
    private static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The part of `path` below `base` ("" for `base` itself); nil when it is not inside. Case is ignored: the Mac's
    /// disks (APFS and HFS+ as usually made, exFAT) do not tell names apart by case, and Windows never does.
    private static func inside(_ path: String, _ base: String) -> String? {
        let lowerPath = path.lowercased(), lowerBase = base.lowercased()
        if lowerPath == lowerBase { return "" }
        guard lowerPath.hasPrefix(lowerBase + "/") else { return nil }
        return String(path.dropFirst(base.count + 1))
    }
}
