import Foundation

/// Per-driver copies of a game's own shader cache folder (profile field "gameShaderCache", e.g. Detroit's
/// "ShaderCache"), so running a game with another Vulkan driver never destroys the first driver's cache.
///
/// Layout inside the game folder:
///   ShaderCache/                      the cache of the driver that ran last (the game only sees this one)
///   ShaderCache/.mgt-cache.json     marker: which driver made it, how complete it is
///   ShaderCache.<driver-id>/          parked caches of other drivers ("kiln", "kosmickrisp" …)
///   ShaderCache.unknown/              a cache from before MGT Launcher tracked drivers, kept the first time it was swapped
///
/// Folders are renamed, not symlinked: the game clears and recreates its cache folder itself (e.g. after
/// "CorruptedCache"), which would silently replace a symlink with a real folder. Renames on one volume are
/// atomic. MGT Launcher never deletes a cache on its own; an interrupted swap is repaired by renaming.
@MainActor
enum DriverCaches {
    static let markerName = ".mgt-cache.json"

    enum Completeness: String, Codable {
        case complete, possiblyIncomplete, unknown

        var title: String {
            switch self {
            case .complete: return "Complete"
            case .possiblyIncomplete: return "Possibly incomplete"
            case .unknown: return "Unknown"
            }
        }
    }

    enum SessionEnd: String, Codable {
        case normal, crash, forceQuit, short, stopped, unknown
    }

    struct Marker: Codable {
        var driver: String              // DriverChoice.rawValue, or "unknown"
        var driverName: String
        var driverVersion: String
        var date: Date
        var files: Int
        var bytes: Int64
        var sessionEnd: SessionEnd
        var state: Completeness
    }

    /// One cache folder as shown in the game window.
    struct Entry: Identifiable {
        var url: URL
        var marker: Marker?
        var active: Bool
        var id: String { url.path }
        var driverID: String { marker?.driver ?? (active ? "unknown" : DriverCaches.driverID(fromFolder: url)) }
    }

    // MARK: Paths and names

    static func applies(_ game: Game) -> Bool {
        GameLibrary.shared.profile(for: game)?.gameShaderCache != nil && game.exeURL != nil
    }

    static func activeURL(_ game: Game) -> URL? {
        guard let name = GameLibrary.shared.profile(for: game)?.gameShaderCache,
              let folder = game.exeURL?.deletingLastPathComponent() else { return nil }
        return folder.appendingPathComponent(name, isDirectory: true)
    }

    /// "custom:My Driver" → "custom-My-Driver" (safe as a folder suffix).
    static func folderSuffix(_ driverID: String) -> String {
        driverID.replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "-")
    }

    static func parkedURL(_ active: URL, driverID: String) -> URL {
        active.deletingLastPathComponent().appendingPathComponent("\(active.lastPathComponent).\(folderSuffix(driverID))", isDirectory: true)
    }

    nonisolated static func driverID(fromFolder url: URL) -> String {
        let name = url.lastPathComponent
        guard let dot = name.firstIndex(of: ".") else { return "unknown" }
        return String(name[name.index(after: dot)...])
    }

    static func title(for driverID: String) -> String {
        if driverID == "unknown" { return "Unknown driver" }
        if driverID.hasPrefix("custom-") { return String(driverID.dropFirst(7)) }
        return DriverStore.shared.title(for: DriverChoice(rawValue: driverID))
    }

    static func version(of driver: DriverChoice) -> String {
        switch driver {
        case .d3dMetal: return GraphicsRuntime.d3dMetalVersion
        case .automatic, .mgtDXMT, .mullion, .dxmt, .wineD3D: return ""
        case .kosmicKrispDetroit: return GraphicsRuntime.kosmicKrispDetroitVersion
        case .mgtOrbit: return GraphicsRuntime.mgtOrbitVersion
        case .kosmicKrisp: return DriverStore.kosmicKrispBuild
        case .custom(let name): return DriverStore.shared.customDriver(named: name).map { "\($0.version) \(String(($0.sourceSHA256 ?? "").prefix(12)))" } ?? ""
        default: return (try? DriverStore.shared.resolve(driver).version) ?? ""
        }
    }

    // MARK: Marker I/O

    static func readMarker(_ folder: URL) -> Marker? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(markerName)) else { return nil }
        return try? JSONDecoder.iso.decode(Marker.self, from: data)
    }

    static func writeMarker(_ marker: Marker, in folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder.pretty.encode(marker) {
            try? DataFolderPath.write(data, to: folder.appendingPathComponent(markerName))
        }
    }

    /// File count and total size, without the marker.
    nonisolated static func measure(_ folder: URL) -> (files: Int, bytes: Int64) {
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return (0, 0) }
        var files = 0
        var bytes: Int64 = 0
        for case let url as URL in enumerator where url.lastPathComponent != markerName {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            files += 1
            bytes += Int64(values?.fileSize ?? 0)
        }
        return (files, bytes)
    }

    // MARK: Listing

    static func entries(_ game: Game) -> [Entry] {
        guard let active = activeURL(game) else { return [] }
        let parent = active.deletingLastPathComponent()
        let prefix = active.lastPathComponent + "."
        var list: [Entry] = []
        if FileManager.default.fileExists(atPath: active.path) {
            list.append(Entry(url: active, marker: readMarker(active), active: true))
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names.sorted() where name.hasPrefix(prefix) {
            let url = parent.appendingPathComponent(name, isDirectory: true)
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            list.append(Entry(url: url, marker: readMarker(url), active: false))
        }
        return list
    }

    // MARK: Before launch

    /// Pre-launch measurements of the active cache, to tell whether the session added files.
    private static var before: [String: (files: Int, bytes: Int64)] = [:]

    /// Repairs an interrupted swap, then puts the cache of `driver` in place. Returns false when a
    /// rename failed (the game is not started then, so nothing gets mixed).
    static func prepare(_ game: Game, driver: DriverChoice) -> Bool {
        guard applies(game), let active = activeURL(game) else { return true }
        let fm = FileManager.default
        guard fm.fileExists(atPath: active.deletingLastPathComponent().path) else { return true }
        let engine = Engine.shared
        repair(game, active: active)

        // Adopt a cache from before MGT Launcher tracked drivers.
        if fm.fileExists(atPath: active.path), readMarker(active) == nil {
            let size = measure(active)
            if size.files > 0 {
                let marker = Marker(driver: "unknown", driverName: "Unknown driver", driverVersion: "",
                                    date: Date(), files: size.files, bytes: size.bytes, sessionEnd: .unknown, state: .unknown)
                writeMarker(marker, in: active)
                engine.report("Shader caches: \(game.name)'s existing \(active.lastPathComponent) recorded as \(marker.driverName) (\(marker.state.title)).")
            }
        }

        let wanted = driver.rawValue
        let current = fm.fileExists(atPath: active.path) ? (readMarker(active)?.driver ?? "unknown") : nil
        if current == wanted || (current == nil && !fm.fileExists(atPath: parkedURL(active, driverID: wanted).path)) {
            if current == nil { try? fm.createDirectory(at: active, withIntermediateDirectories: true) }
            before[game.id] = measure(active)
            return true
        }
        // Park the current cache under its driver's name.
        var keptText = ""
        if let current {
            var target = parkedURL(active, driverID: current)
            if fm.fileExists(atPath: target.path) {
                // Never overwrite: a second copy for the same driver gets a dated name.
                target = target.deletingLastPathComponent().appendingPathComponent("\(target.lastPathComponent).\(Self.stamp())")
            }
            do {
                try fm.moveItem(at: active, to: target)
            } catch {
                engine.report("Shader caches: could not move \(active.lastPathComponent) aside (\(error.localizedDescription)); \(game.name) was not started.")
                Alerts.show("\(game.name) was not started", "MGT Launcher could not keep the current shader cache apart: \(error.localizedDescription)")
                return false
            }
            keptText = " (\(title(for: current)) cache kept)"
            if current == "unknown" {
                Alerts.show("An older shader cache was kept",
                            "\(game.name)'s \(active.lastPathComponent) had no driver record, so MGT Launcher kept it as \(target.lastPathComponent) next to the game. Nothing was deleted.",
                            style: .informational)
            }
        }
        // Bring back this driver's cache, or start an empty one.
        let parked = parkedURL(active, driverID: wanted)
        let name = DriverStore.shared.title(for: driver)
        if fm.fileExists(atPath: parked.path) {
            do {
                try fm.moveItem(at: parked, to: active)
            } catch {
                engine.report("Shader caches: could not restore \(parked.lastPathComponent): \(error.localizedDescription)")
                return false
            }
            engine.status = "Using the \(name) shader cache\(keptText)."
        } else {
            try? fm.createDirectory(at: active, withIntermediateDirectories: true)
            engine.status = "Using a new \(name) shader cache\(keptText)."
        }
        engine.report("Shader caches: \(engine.status)")
        before[game.id] = measure(active)
        return true
    }

    /// Fixes layouts an interrupted swap can leave. Only renames; never deletes.
    static func repair(_ game: Game, active: URL) {
        let fm = FileManager.default
        let engine = Engine.shared
        var parked = entries(game).filter { !$0.active }
        // A parked folder whose marker names another driver than its suffix: give it the right name.
        for entry in parked {
            guard let marker = entry.marker else { continue }
            let suffix = driverID(fromFolder: entry.url)
            guard suffix != folderSuffix(marker.driver), !suffix.contains(".") else { continue }
            let target = parkedURL(active, driverID: marker.driver)
            let destination = fm.fileExists(atPath: target.path)
                ? target.deletingLastPathComponent().appendingPathComponent("\(target.lastPathComponent).\(stamp())") : target
            if (try? fm.moveItem(at: entry.url, to: destination)) != nil {
                engine.report("Shader caches: repaired — \(entry.url.lastPathComponent) holds the \(title(for: marker.driver)) cache; renamed to \(destination.lastPathComponent).")
            }
        }
        parked = entries(game).filter { !$0.active }
        let activeMarker = fm.fileExists(atPath: active.path) ? readMarker(active) : nil
        // Two folders claim the active driver: the parked one is the older copy; keep it under a dated name.
        if let activeMarker {
            for entry in parked where entry.url.lastPathComponent == parkedURL(active, driverID: activeMarker.driver).lastPathComponent {
                let destination = entry.url.deletingLastPathComponent().appendingPathComponent("\(entry.url.lastPathComponent).\(stamp())")
                if (try? fm.moveItem(at: entry.url, to: destination)) != nil {
                    engine.report("Shader caches: repaired — two folders were \(title(for: activeMarker.driver)) caches; the parked one is kept as \(destination.lastPathComponent).")
                }
            }
        }
        // No active folder (a swap stopped halfway): nothing to do here — prepare() restores or creates
        // the folder for the driver that runs next, and every parked cache stays where it is.
        if !fm.fileExists(atPath: active.path), !parked.isEmpty {
            engine.report("Shader caches: repaired — \(active.lastPathComponent) was missing (an earlier swap was interrupted); parked caches: \(parked.map(\.url.lastPathComponent).joined(separator: ", ")).")
        }
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    // MARK: After the session

    /// Writes the marker for the driver that just ran.
    static func finish(_ game: Game, driver: DriverChoice, outcome: LaunchOutcome) {
        guard applies(game), let active = activeURL(game), FileManager.default.fileExists(atPath: active.path) else { return }
        let start = before.removeValue(forKey: game.id)
        let previous = readMarker(active)
        let size = measure(active)
        let end: SessionEnd
        if outcome.forceQuit { end = .forceQuit }
        else if outcome.stoppedByUser { end = .stopped }
        else if outcome.exitCode != 0 { end = .crash }
        else if outcome.runSeconds < 60 { end = .short }
        else { end = .normal }
        let grew = start.map { size.files > $0.files || size.bytes > $0.bytes + 1_048_576 } ?? true
        let sameDriver = previous?.driver == driver.rawValue
        var state: Completeness
        if [.crash, .forceQuit, .short].contains(end) {
            // A cache that was complete before a short or crashed session stays complete unless it changed.
            state = sameDriver && previous?.state == .complete && !grew ? .complete : .possiblyIncomplete
        } else if grew {
            state = .possiblyIncomplete
        } else if sameDriver && start != nil {
            // A normal session with the same driver that added nothing: the cache stopped growing.
            state = .complete
        } else {
            state = previous?.state ?? .unknown
        }
        let marker = Marker(driver: driver.rawValue, driverName: DriverStore.shared.title(for: driver),
                            driverVersion: version(of: driver), date: Date(), files: size.files, bytes: size.bytes,
                            sessionEnd: end, state: state)
        writeMarker(marker, in: active)
        Engine.shared.report("Shader caches: \(marker.driverName) cache \(state.title.lowercased()) (\(size.files) files, \(ByteCountFormatter.string(fromByteCount: size.bytes, countStyle: .file)), session \(end.rawValue)\(grew ? ", grew" : "")).")
    }

    /// "Yes, build cache": the user confirmed the game finished compiling with this driver.
    static func confirmComplete(_ game: Game, driver: DriverChoice) {
        guard applies(game), let active = activeURL(game), var marker = readMarker(active), marker.driver == driver.rawValue else { return }
        marker.state = .complete
        writeMarker(marker, in: active)
    }

    /// The marker state of `driver`'s game cache (active or parked).
    static func state(_ game: Game, driver: DriverChoice) -> Completeness? {
        guard applies(game) else { return nil }
        return entries(game).first { $0.driverID == driver.rawValue || driverID(fromFolder: $0.url) == folderSuffix(driver.rawValue) }?.marker?.state
    }
}
