import Foundation

/// Why a store launcher's game is not (fully) installed, told from its folder: its launcher makes the game's record
/// before the download is done, and a tile that starts the launcher's own program says nothing about the game.
enum LauncherInstall: String, Codable, Sendable {
    case downloading, missing

    /// Nil: nothing speaks against it. `downloadFolder`: the profile's name of the folder inside the game's where the
    /// launcher keeps an unfinished download. Only a file in it counts: the empty folder stays after the download.
    /// File sizes say nothing, a launcher can give a file its full size first. Reads the disk: off the main thread.
    static func state(folder: String, downloadFolder: String?) -> LauncherInstall? {
        var isFolder = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else { return .missing }
        guard let name = downloadFolder, !name.isEmpty else { return nil }
        let work = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(name, isDirectory: true)
        let walker = FileManager.default.enumerator(at: work, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        while let item = walker?.nextObject() as? URL {
            if (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { return .downloading }
        }
        return nil
    }
}
