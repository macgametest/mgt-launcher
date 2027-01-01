import Foundation

/// What MGT Launcher's own data uses on disk, for the bar at the top of Settings › Wine and Storage: Wine setups,
/// shader caches, logs and the rest of its data folder (game folders outside the setups aren't in it).
///
/// Speed first: the last measurement is saved (storage-sizes.json) and shown at once. Nothing is measured at app
/// start or when the tab opens; Refresh measures in the background at the lowest priority, part by part, waits while
/// a game runs and stops when pressed again. Known changes update a part on their own (an install measures its setup
/// again, Trim and Clean the logs, deleting caches the caches). Measured 2026-12-02 on an internal disk: about half a
/// second for 43,000 files; a USB flash drive or a hard disk takes longer, and nothing waits for it.
@MainActor
final class StorageUsage: ObservableObject {
    static let shared = StorageUsage()

    enum Part: String, Codable, CaseIterable, Identifiable {
        case wineSetups, shaderCache, logs, other
        var id: String { rawValue }
        var title: String {
            switch self {
            case .wineSetups: return "Wine Setups"
            case .shaderCache: return "Shader Cache"
            case .logs: return "Logs"
            case .other: return "Other"
            }
        }
    }

    private struct Saved: Codable {
        var parts: [Part: Int64] = [:]
        var setups: [String: Int64] = [:]
        var measured: Date?
    }

    @Published private(set) var parts: [Part: Int64] = [:]
    /// Each Wine setup's size by its folder's path (the setup rows show them).
    @Published private(set) var setups: [String: Int64] = [:]
    @Published private(set) var measured: Date?
    /// The parts being measured now; empty when no Refresh runs.
    @Published private(set) var measuring: Set<Part> = []
    @Published private(set) var waitingForGame = false
    /// Parts whose folder's disk isn't connected: they show their last size.
    @Published private(set) var away: Set<Part> = []

    private var task: Task<Void, Never>?
    private static var file: URL { Paths.sizesFile("storage-sizes.json") }

    private init() {
        if let data = try? Data(contentsOf: Self.file), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            parts = saved.parts
            setups = DataFolderPath.resolvedKeys(saved.setups)   // relative to the data folder when inside it
            measured = saved.measured
            // Keys saved before paths were relative: written once in the new form.
            if DataFolderPath.storedKeys(setups).keys.sorted() != saved.setups.keys.sorted() { save() }
        }
    }

    var isRefreshing: Bool { task != nil }
    var total: Int64? { parts.isEmpty ? nil : parts.values.reduce(0, +) }

    /// Refresh, or stop the one running.
    func refresh() {
        if let task {
            task.cancel()
            self.task = nil
            measuring = []
            waitingForGame = false
            return
        }
        let places = Places.now()
        measuring = Set(Part.allCases)
        task = Task { [weak self] in
            // Never while a game runs: it waits until the game has ended.
            while Engine.shared.runningGameID != nil, !Task.isCancelled {
                self?.waitingForGame = true
                try? await Task.sleep(for: .seconds(5))
            }
            self?.waitingForGame = false
            for part in Part.allCases {
                if Task.isCancelled { break }
                let result = await Task.detached(priority: .background) { places.measure(part) }.value
                if Task.isCancelled { break }
                guard let self else { return }
                if result.bytes >= 0 { self.parts[part] = result.bytes; self.away.remove(part) } else { self.away.insert(part) }
                if part == .wineSetups { self.setups.merge(result.setups) { $1 } }
                self.measuring.remove(part)
            }
            guard let self, !Task.isCancelled else { return }
            self.measured = Date()
            self.task = nil
            self.save()
        }
    }

    /// A part whose size is known without measuring (the logs after Trim or Clean).
    func update(_ part: Part, bytes: Int64) {
        guard parts[part] != nil || part == .logs else { return }
        parts[part] = bytes
        save()
    }

    /// Measures one part again in the background (after deleting caches).
    func remeasure(_ part: Part) {
        guard !parts.isEmpty, task == nil else { return }
        let places = Places.now()
        Task {
            let result = await Task.detached(priority: .background) { places.measure(part) }.value
            if result.bytes >= 0 { parts[part] = result.bytes; away.remove(part) } else { away.insert(part) }
            if part == .wineSetups { setups.merge(result.setups) { $1 } }
            save()
        }
    }

    /// Measures one setup again (after an install into it), or the setups that have no size yet (new ones).
    func measureSetups(_ urls: [URL]) {
        let wanted = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !wanted.isEmpty else { return }
        Task {
            let found = await Task.detached(priority: .background) {
                Dictionary(uniqueKeysWithValues: wanted.map { ($0.path, Places.size($0)) })
            }.value
            setups.merge(found) { $1 }
            if parts[.wineSetups] != nil { parts[.wineSetups] = setups.values.reduce(0, +) }
            save()
        }
    }

    private func save() {
        let saved = Saved(parts: parts, setups: DataFolderPath.storedKeys(setups), measured: measured)
        let file = Self.file
        DispatchQueue.global(qos: .background).async {
            if let data = try? JSONEncoder().encode(saved) { try? DataFolderPath.write(data, to: file) }
        }
    }

    /// The folders of each part, taken on the main actor before measuring starts.
    struct Places: Sendable {
        var setups: [URL]
        var caches: [URL]
        var logs: URL
        var support: URL
        /// Top-level names in the data folder that belong to another part.
        var counted: Set<String>

        @MainActor static func now() -> Places {
            let support = Paths.support
            let setups = [Paths.prefix, Paths.olderPrefix] + WineSetupStore.shared.setups.filter { !$0.isMissing }.map(\.url)
            let cacheNames = LauncherData.shaderCacheFolders.filter { $0 != ShaderCaches.rootName }
            let caches = [ShaderCaches.root] + cacheNames.map { support.appendingPathComponent($0, isDirectory: true) }
            let counted = Set(["Wine Setups", "Separate Prefixes", "Prefixes", "prefix", "prefix-older", "Logs",
                               "storage-sizes.json"]).union(LauncherData.shaderCacheFolders)
            return Places(setups: setups, caches: caches, logs: LogFolder.current, support: support, counted: counted)
        }

        func measure(_ part: Part) -> (bytes: Int64, setups: [String: Int64]) {
            switch part {
            case .wineSetups:
                var found: [String: Int64] = [:]
                for url in setups where FileManager.default.fileExists(atPath: url.path) { found[url.path] = Self.size(url) }
                // A game's own setup (Separate Prefixes) and the old per-game ones (Prefixes) are Wine setups too.
                let more = ["Separate Prefixes", "Prefixes"].reduce(Int64(0)) { $0 + Self.size(support.appendingPathComponent($1)) }
                return (found.values.reduce(0, +) + more, found)
            case .shaderCache:
                // MGT Cache on a disk that isn't connected: its last size stays (nil).
                guard FileManager.default.fileExists(atPath: caches[0].path) else { return (-1, [:]) }
                return (caches.reduce(0) { $0 + Self.size($1) }, [:])
            case .logs:
                return (Self.size(logs), [:])
            case .other:
                let items = (try? FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)) ?? []
                return (items.filter { !counted.contains($0.lastPathComponent) }.reduce(0) { $0 + Self.size($1) }, [:])
            }
        }

        /// Everything in a folder (or one file), by the space it takes; links aren't followed.
        nonisolated static func size(_ url: URL) -> Int64 {
            let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isDirectoryKey]
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isDirectory == true else { return Int64(values?.totalFileAllocatedSize ?? 0) }
            guard let items = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: nil)
            else { return 0 }
            var total: Int64 = 0
            for case let item as URL in items {
                total += Int64((try? item.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
            }
            return total
        }
    }
}
