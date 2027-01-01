import CoreGraphics
import Foundation

/// Which programs and windows belong to the game that runs now, when neither their parent nor `ps` says so.
///
/// A game's .exe is often a small starter that opens the real program deeper in the game's folder. Wine hands that program
/// to launchd (parent 1) and writes its Windows path over its command line and environment, so it is no child of the run
/// and `ps` shows no WINEPREFIX. High On Life 2 (Xbox) ran like that without its window ever being seen: a clean quit was
/// reported as a failed start (2026-12-14). Two signs are left, and either is enough:
/// - Wine's own word: before a program comes to the front the first time, it announces its process id and its setup
///   (WineActivation, `announced`). Exact, whatever folder the program is in.
/// - Its Windows path lies in the game's folder (`folders`): a program that was already in front announces nothing.
/// Wine's own programs (under C:\windows\, a crash window too) never count here.
enum RunWindows {
    /// What runs now: process id → command line. Ended programs their parent has not collected yet are left out.
    static func running() -> [Int32: String] {
        programs(in: Shell.run("/bin/ps", ["-axww", "-o", "pid=,stat=,command="]).output)
    }

    static func programs(in list: String) -> [Int32: String] {
        var found: [Int32: String] = [:]
        for line in list.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = Int32(fields[0]), !fields[1].hasPrefix("Z") else { continue }
            found[pid] = fields[2].trimmingCharacters(in: .whitespaces)
        }
        return found
    }

    /// The game's folder as Wine shows it: "\volumes\games\high on life 2\" for a path on Z: (the drive left out), and
    /// "c:\games\x\" for a game inside its setup. The install folder when the program is in it, and the program's own.
    static func folders(exe: URL, installFolder: String?, prefix: String) -> [String] {
        var paths = [exe.deletingLastPathComponent().path]
        if let installFolder, !installFolder.isEmpty, (exe.path + "/").hasPrefix(installFolder + (installFolder.hasSuffix("/") ? "" : "/")) {
            paths.append(installFolder)
        }
        for path in paths { paths.append(URL(fileURLWithPath: path).resolvingSymlinksInPath().path) }
        let drives = [prefix, URL(fileURLWithPath: prefix).resolvingSymlinksInPath().path].map { $0 + "/drive_c/" }
        var result: [String] = []
        func add(_ folder: String) {
            let windows = folder.replacingOccurrences(of: "/", with: "\\").lowercased()
            let closed = windows.hasSuffix("\\") ? windows : windows + "\\"
            if !result.contains(closed) { result.append(closed) }
        }
        for path in paths {
            // A disk, a home folder or the setup's C: itself is no game's folder: everything would be in it.
            if path.split(separator: "/").count >= 3 { add(path) }
            for drive in drives where !prefix.isEmpty && path.hasPrefix(drive) && path.count > drive.count {
                add("c:/" + path.dropFirst(drive.count))
            }
        }
        return result
    }

    /// A Windows program (not one of Wine's own) that runs from one of `folders`.
    static func isInside(_ command: String, _ folders: [String]) -> Bool {
        guard let exe = command.range(of: ".exe", options: .caseInsensitive), isProgram(command) else { return false }
        // The first program of a run shows its path on the Mac (with "/"), every other one its Windows path.
        var path = command[..<exe.upperBound].lowercased().replacingOccurrences(of: "/", with: "\\")
        if path.hasPrefix("\\\\?\\") { path.removeFirst(4) }
        let withoutDrive = path.dropFirst(1).hasPrefix(":\\") ? String(path.dropFirst(2)) : path
        return folders.contains { path.hasPrefix($0) || withoutDrive.hasPrefix($0) }
    }

    /// Runs an .exe that is not one of Wine's own.
    static func isProgram(_ command: String) -> Bool {
        guard let exe = command.range(of: ".exe", options: .caseInsensitive) else { return false }
        let path = command[..<exe.upperBound].lowercased()
        return !path.contains(":\\windows\\") && !path.contains("/drive_c/windows/")
    }

    /// The processes with a window on the screen now. Bounds and owner only (no window contents), which needs no Screen
    /// Recording permission.
    static func owners() -> Set<Int32> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var found: Set<Int32> = []
        for window in list {
            guard let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue,
                  width > 100, height > 100 else { continue }
            found.insert(pid)
        }
        return found
    }

    /// One look at a run.
    struct Look {
        var visible: Bool
        /// The game's programs that have shown a window and still run. While there is one, the game is open even when no
        /// window is on the screen (another Space, minimised, between two windows).
        var open: Set<Int32>
    }

    /// `known`: the processes the run is known to own (its children, its setup's as `ps` shows them). `before`: `open`
    /// of the look before. A program `known` already covers counts as `open` only from the game's folder: a store
    /// launcher that stays in the menu bar after its game must not keep the run open.
    static func look(known: Set<Int32>, announced: Set<Int32>, folders: [String], before: Set<Int32>,
                     owners: Set<Int32>, running: [Int32: String]) -> Look {
        var open = before.filter { running[$0].map(isProgram) == true }
        var visible = !owners.isDisjoint(with: known)
        for pid in owners {
            guard let command = running[pid], isProgram(command) else { continue }
            let inside = isInside(command, folders)
            guard inside || announced.contains(pid) else { continue }
            visible = true
            if inside || !known.contains(pid) { open.insert(pid) }
        }
        return Look(visible: visible, open: open)
    }

    /// The same Wine setup, however its path is written.
    static func sameSetup(_ one: String, _ other: String) -> Bool {
        guard !one.isEmpty, !other.isEmpty else { return false }
        func real(_ path: String) -> String { URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path }
        return one == other || real(one) == real(other)
    }
}
