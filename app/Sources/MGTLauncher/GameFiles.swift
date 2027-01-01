import Foundation

/// What the app last knew about each game's exe: whether it was there, and its details (32/64-bit, imports). Saved in
/// Application Support/MGT Launcher/Library/Library state.json and restored at start, so the library draws at once without
/// touching game folders (external drives can block for seconds). Updated only by events: a new exe, an install,
/// the check at Play, and Check Games.
final class GameFiles: @unchecked Sendable {
    static let shared = GameFiles()

    private struct Saved: Codable {
        var found: [String: Bool] = [:]
        var exes: [String: ExeInfo] = [:]
    }

    private let lock = NSLock()
    private var state = Saved()
    private var saveScheduled = false
    private let file = Paths.libraryFile("Library state.json")

    private init() {
        // Keyed by the exe's path, saved relative to the data folder when inside it (the data folder is movable).
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            state = Saved(found: DataFolderPath.resolvedKeys(saved.found), exes: DataFolderPath.resolvedKeys(saved.exes))
            // Keys saved before paths were relative: written once in the new form.
            if DataFolderPath.storedKeys(state.found).keys.sorted() != saved.found.keys.sorted() { scheduleSave() }
        }
    }

    /// Last known; a path never seen before is checked once (that happens when the user adds or changes a game).
    func isFound(_ path: String) -> Bool {
        lock.lock()
        if let known = state.found[path] { lock.unlock(); return known }
        lock.unlock()
        return refresh(path).found
    }

    func exeInfo(_ path: String) -> ExeInfo? {
        lock.lock()
        if let known = state.exes[path] { lock.unlock(); return known }
        let checked = state.found[path] != nil
        lock.unlock()
        return checked ? nil : refresh(path).info
    }

    /// Reads the disk now: existence and exe details. Call off the main thread when the drive may be slow.
    @discardableResult
    func refresh(_ path: String) -> (found: Bool, info: ExeInfo?) {
        var isDirectory = ObjCBool(false)
        let found = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
        let info = found ? ExeInspector.parse(URL(fileURLWithPath: path)) : nil
        lock.lock()
        state.found[path] = found
        if let info { state.exes[path] = info } else if found { state.exes.removeValue(forKey: path) }
        lock.unlock()
        scheduleSave()
        return (found, info)
    }

    /// Last checked and not there (a path never checked is not missing): no disk access.
    func isKnownMissing(_ path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return state.found[path] == false
    }

    /// Check Games: the game's drive isn't mounted, so it is missing without touching any disk.
    func markMissing(_ path: String) {
        lock.lock()
        state.found[path] = false
        lock.unlock()
        scheduleSave()
    }

    /// The check at Play: like refresh, but gives up after `timeout` (a drive that doesn't answer counts as missing,
    /// and the last known details are kept).
    func check(_ path: String, timeout: TimeInterval = 2) async -> Bool {
        await withTaskGroup(of: Bool?.self) { group in
            group.addTask { self.refresh(path).found }
            group.addTask { try? await Task.sleep(for: .seconds(timeout)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? false
        }
    }

    private func scheduleSave() {
        lock.lock()
        defer { lock.unlock() }
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [self] in
            lock.lock()
            let snapshot = state
            saveScheduled = false
            lock.unlock()
            let saved = Saved(found: DataFolderPath.storedKeys(snapshot.found), exes: DataFolderPath.storedKeys(snapshot.exes))
            if let data = try? JSONEncoder().encode(saved) { try? DataFolderPath.write(data, to: file) }
        }
    }
}
