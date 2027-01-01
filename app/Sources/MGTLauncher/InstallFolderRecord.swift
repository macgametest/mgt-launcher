import Foundation

/// A game's saved install folder against its .exe. A game that was moved keeps its old folder when only the .exe was
/// chosen again; Play goes by the .exe, but the record is then wrong. Names and marker files only, nothing is changed here.
enum InstallFolderRecord {
    /// `exe` is inside `folder` (by name, no disk access).
    static func holds(_ folder: String, exe: String) -> Bool {
        exe.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }

    /// The saved folder when it is another one than the .exe's; nil when it fits, or when either is not known.
    static func old(folder: String?, exe: String) -> String? {
        guard let folder, !folder.isEmpty, !exe.isEmpty, !holds(folder, exe: exe) else { return nil }
        return folder
    }

    /// The game's top folder: the nearest one above the .exe with the store's own file for this game (`marker`), at most
    /// three folders up; else, by the .exe's place inside the game in the store's record (`inside`: "Bin/Game.exe").
    /// nil when neither says it: then nothing is guessed. Never a drive or a folder right under "/".
    static func root(of exe: String, marker: String?, inside: String?) -> String? {
        func safe(_ folder: URL) -> Bool { folder.pathComponents.count >= 4 }
        let file = URL(fileURLWithPath: exe).standardizedFileURL
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        if let marker {
            var folder = file.deletingLastPathComponent()
            for _ in 0...3 where safe(folder) {
                if FileManager.default.fileExists(atPath: folder.appendingPathComponent(marker).path) { return folder.path }
                folder.deleteLastPathComponent()
            }
        }
        if let inside = inside?.replacingOccurrences(of: "\\", with: "/"), !inside.isEmpty,
           file.path.lowercased().hasSuffix("/" + inside.lowercased()) {
            let folder = URL(fileURLWithPath: String(file.path.dropLast(inside.count + 1)), isDirectory: true)
            if safe(folder) { return folder.path }
        }
        return nil
    }
}
