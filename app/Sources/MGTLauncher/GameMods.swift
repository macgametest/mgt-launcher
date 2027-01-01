import CryptoKit
import Foundation

/// An optional mod a bundled profile offers (profile `gameMod`), off until the user turns it on in the game window.
/// MGT Launcher downloads the pinned release once (checked against `sha256`) into Application Support/Mods and, before
/// each start, makes the game folder match the switch: on puts the mod's files in (the game's own files are kept as
/// "<name>.mgt-backup"), off puts the originals back. Only files MGT Launcher placed are ever removed.
struct GameMod: Codable, Equatable {
    /// Folder name under Mods/ and the key of the per-game record ("shatter-1.0.7").
    var id: String
    /// The switch's label and its explanation (profile text, so shared views stay game-neutral).
    var title: String
    var hint: String
    var url: String
    var sha256: String
    /// Files from the download (path inside the zip) copied into the exe's folder (`target`).
    var files: [ModFile]
    /// Files of the game copied under another name in the exe's folder, only when `target` is missing
    /// (GOG Mirror's Edge ships PhysXCore.dll as PhysXCore.bak).
    var copies: [ModFile]?
    var license: String?
}

struct ModFile: Codable, Equatable {
    var source: String
    var target: String
}

@MainActor
enum GameMods {
    /// What MGT Launcher did in one game's folder, so turning the mod off undoes exactly that.
    struct Record: Codable {
        var modID: String
        var folder: String
        /// Targets whose original was kept as "<target>.mgt-backup".
        var backedUp: [String]
        /// Targets MGT Launcher created (no original), with the hash they had.
        var created: [String: String]

        init(modID: String, folder: String, backedUp: [String], created: [String: String]) {
            self.modID = modID; self.folder = folder; self.backedUp = backedUp; self.created = created
        }

        // `folder` is saved relative to the data folder when it is inside it (a game in a Wine setup): movable.
        enum CodingKeys: String, CodingKey { case modID, folder, backedUp, created }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            modID = try c.decode(String.self, forKey: .modID)
            folder = DataFolderPath.resolved(try c.decode(String.self, forKey: .folder))
            backedUp = try c.decode([String].self, forKey: .backedUp)
            created = try c.decode([String: String].self, forKey: .created)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(modID, forKey: .modID)
            try c.encode(DataFolderPath.stored(folder), forKey: .folder)
            try c.encode(backedUp, forKey: .backedUp)
            try c.encode(created, forKey: .created)
        }
    }

    enum ModError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
    }

    static func mod(for game: Game) -> GameMod? { GameLibrary.shared.profile(for: game)?.gameMod }

    static var folder: URL {
        let url = Paths.mods
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func downloadFolder(_ mod: GameMod) -> URL { folder.appendingPathComponent(mod.id, isDirectory: true) }

    private static func recordURL(_ game: Game) -> URL {
        let url = folder.appendingPathComponent("Installed", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.appendingPathComponent("\(game.id).json")
    }

    static func record(_ game: Game) -> Record? {
        guard let data = try? Data(contentsOf: recordURL(game)),
              let record = try? JSONDecoder().decode(Record.self, from: data) else { return nil }
        // A folder saved before paths were relative: written once in the new form.
        if let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let folder = saved["folder"] as? String,
           folder != DataFolderPath.stored(record.folder), let fresh = try? JSONEncoder().encode(record) {
            try? DataFolderPath.write(fresh, to: recordURL(game))
        }
        return record
    }

    /// True when the switch is on and the mod's files are not downloaded yet.
    static func needsDownload(_ game: Game) -> Bool {
        guard game.gameModOn, let mod = mod(for: game) else { return false }
        return !downloaded(mod)
    }

    static func downloaded(_ mod: GameMod) -> Bool {
        mod.files.allSatisfy { FileManager.default.fileExists(atPath: downloadFolder(mod).appendingPathComponent($0.source).path) }
    }

    /// Downloads and unpacks the pinned release; the zip must match `sha256`.
    nonisolated static func download(_ mod: GameMod, into destination: URL) async throws {
        guard let url = URL(string: mod.url), url.scheme == "https" else { throw ModError.message("The mod's address is not https.") }
        let (file, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ModError.message("The download failed (\(url.host ?? "")).") }
        let data = try Data(contentsOf: file)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard hash == mod.sha256.lowercased() else { throw ModError.message("The downloaded file is not the expected release (checksum differs). Nothing was changed.") }
        let fm = FileManager.default
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".\(mod.id)-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", file.path, staging.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { throw ModError.message("The download could not be unpacked.") }
        for item in mod.files where !fm.fileExists(atPath: staging.appendingPathComponent(item.source).path) {
            throw ModError.message("The download has no \(item.source).")
        }
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: staging, to: destination)
    }

    nonisolated static func hash(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Makes the game folder match the switch before a start. Returns a line for the log, or nil when nothing changed.
    @discardableResult
    static func sync(_ game: Game) -> String? {
        guard let mod = mod(for: game) else { return nil }
        do {
            if game.gameModOn { return try install(mod, game) }
            return try remove(game)
        } catch {
            return "\(mod.title): \(error.localizedDescription)"
        }
    }

    static func install(_ mod: GameMod, _ game: Game) throws -> String? {
        guard let exeFolder = game.exeURL?.deletingLastPathComponent() else { throw ModError.message("the game's folder is not known.") }
        guard downloaded(mod) else { throw ModError.message("not downloaded yet; started without it.") }
        let fm = FileManager.default
        var record = record(game) ?? Record(modID: mod.id, folder: exeFolder.path, backedUp: [], created: [:])
        if record.folder != exeFolder.path { record = Record(modID: mod.id, folder: exeFolder.path, backedUp: [], created: [:]) }
        var changed: [String] = []
        for item in mod.copies ?? [] {
            let source = exeFolder.appendingPathComponent(item.source), target = exeFolder.appendingPathComponent(item.target)
            guard !fm.fileExists(atPath: target.path), fm.fileExists(atPath: source.path) else { continue }
            try fm.copyItem(at: source, to: target)
            record.created[item.target] = hash(target)
            changed.append("\(item.target) from \(item.source)")
        }
        for item in mod.files {
            let source = downloadFolder(mod).appendingPathComponent(item.source), target = exeFolder.appendingPathComponent(item.target)
            let wanted = hash(source)
            if fm.fileExists(atPath: target.path) {
                if hash(target) == wanted { continue }
                // The game's own file (or one a store update put back): kept once, never overwritten.
                let backup = target.appendingPathExtension("mgt-backup")
                if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: target) } else { try fm.moveItem(at: target, to: backup) }
                if !record.backedUp.contains(item.target) { record.backedUp.append(item.target) }
            } else if !record.backedUp.contains(item.target) {
                record.created[item.target] = wanted
            }
            try fm.copyItem(at: source, to: target)
            changed.append(item.target)
        }
        try DataFolderPath.write(JSONEncoder().encode(record), to: recordURL(game))
        return changed.isEmpty ? nil : "\(mod.title) on: put in \(changed.joined(separator: ", "))"
    }

    /// Undoes what the record says MGT Launcher did; files changed by someone else since are left alone.
    static func remove(_ game: Game) throws -> String? {
        guard let record = record(game) else { return nil }
        let fm = FileManager.default
        let exeFolder = URL(fileURLWithPath: record.folder, isDirectory: true)
        var restored: [String] = []
        for target in record.backedUp {
            let url = exeFolder.appendingPathComponent(target), backup = url.appendingPathExtension("mgt-backup")
            guard fm.fileExists(atPath: backup.path) else { continue }
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            try fm.moveItem(at: backup, to: url)
            restored.append(target)
        }
        for (target, created) in record.created {
            let url = exeFolder.appendingPathComponent(target)
            guard fm.fileExists(atPath: url.path), hash(url) == created else { continue }
            try fm.removeItem(at: url)
            restored.append("removed \(target)")
        }
        try? fm.removeItem(at: recordURL(game))
        let title = mod(for: game)?.title ?? record.modID
        return restored.isEmpty ? nil : "\(title) off: \(restored.joined(separator: ", "))"
    }
}
