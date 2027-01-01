import CoreServices
import Foundation

/// Watches a few files with macOS file events (FSEvents) and calls `changed` with those that changed (as `key` names
/// them), once things are quiet: `quiet` seconds after the last change, at the latest `longest` seconds after the
/// first one not yet reported. Cheap by design: the events are folder-level (one per changed folder, bundled by
/// macOS over half a second), and only when one names a watched file's own folder are those files looked at (size,
/// date, file id); changes anywhere else cost one comparison of a path. A file may not be there yet; its folder must
/// be. Works on APFS, HFS+ and exFAT disks (a test checks all three). Foundation
/// and CoreServices only: the test builds this file alone. Runs on the main queue.
final class FileWatcher {
    private var stream: FSEventStreamRef?
    /// Each watched file's own folder (resolved, lowercased) and the files in it (key: last seen state).
    private var folders: [String: [String: String]] = [:]
    private var paths: [String: String] = [:]   // key -> path as given, for looking at it
    private let quiet: TimeInterval
    private let longest: TimeInterval
    private let changed: (Set<String>) -> Void
    private var unreported: Set<String> = []
    private var firstUnreported: Date?
    private var pending: DispatchWorkItem?

    /// Nil when none of the files' folders is there, or the stream could not start.
    init?(files: [String], quiet: TimeInterval = 1, longest: TimeInterval = 5, changed: @escaping (Set<String>) -> Void) {
        self.quiet = quiet
        self.longest = longest
        self.changed = changed
        var roots: [String] = []
        for file in files {
            let key = Self.key(file)
            let folder = Self.real((file as NSString).deletingLastPathComponent)
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else { continue }
            folders[folder.lowercased(), default: [:]][key] = Self.state(file)
            paths[key] = file
            roots.append(folder)
        }
        guard !roots.isEmpty else { return nil }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            let names = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let rescan = (0..<count).contains { flags[$0] & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0 }
            watcher.events(names.prefix(count), rescan: rescan)
        }
        // Folder-level events (no kFSEventStreamCreateFlagFileEvents): one per changed folder, not one per file.
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(nil, callback, &context, Array(Set(roots)) as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags) else { return nil }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit { stop() }

    func stop() {
        pending?.cancel()
        pending = nil
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    /// How a watched file is named in `changed`: links resolved, lowercased.
    static func key(_ path: String) -> String { real(path).lowercased() }

    private func events<S: Sequence>(_ names: S, rescan: Bool) where S.Element == String {
        guard stream != nil else { return }
        var hits: Set<String> = []
        for name in names {
            var folder = name.lowercased()
            if folder.count > 1, folder.hasSuffix("/") { folder.removeLast() }
            // A folder event names the folder itself; with "scan below" macOS lost the detail: look at all of them.
            let touched = folders.keys.filter { $0 == folder || (rescan && $0.hasPrefix(folder == "/" ? "/" : folder + "/")) }
            for watched in touched {
                for (key, before) in folders[watched] ?? [:] {
                    let now = Self.state(paths[key] ?? key)
                    if now != before {
                        folders[watched]?[key] = now
                        hits.insert(key)
                    }
                }
            }
        }
        guard !hits.isEmpty else { return }
        unreported.formUnion(hits)
        let now = Date()
        let first = firstUnreported ?? now
        firstUnreported = first
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.stream != nil else { return }
            let hits = self.unreported
            self.unreported = []
            self.firstUnreported = nil
            self.pending = nil
            self.changed(hits)
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, min(quiet, longest - now.timeIntervalSince(first))), execute: item)
    }

    /// A file's size, change date and file id ("" when it is not there): a replaced file (written as a new file and
    /// renamed over the old one, as Wine saves its registry) has another id.
    private static func state(_ path: String) -> String {
        var info = stat()
        guard stat(path, &info) == 0 else { return "" }
        return "\(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) \(info.st_ino)"
    }

    /// The path with its links resolved (the form file events give); for a file not there yet, its folder resolved.
    private static func real(_ path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let folder = (path as NSString).deletingLastPathComponent
        guard folder != path, let resolved = realpath(folder, nil) else { return path }
        defer { free(resolved) }
        return (String(cString: resolved) as NSString).appendingPathComponent((path as NSString).lastPathComponent)
    }
}
