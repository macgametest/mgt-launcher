import CryptoKit
import Foundation

/// A program's own Wine, made on this Mac from the one Wine (an install makes everything the
/// program needs from the one Wine). A profile's installer names it ("wine", a folder in Application Support/MGT
/// Launcher), and the app carries a pack for that name: Resources/wine-packs/<pack>/ with manifest.json and the changed
/// Wine files, made by runtime/wines/build-pack.sh. Nothing is compiled: the one Wine is copied (APFS, almost no space), the
/// pack's files replace its own, and everything is checked before the new Wine is put in place.
/// A Wine this app did not make (no stamp) is never changed or replaced. No part of this knows a program.
enum ProgramWine {
    struct Manifest: Codable, Equatable {
        struct File: Codable, Equatable {
            var sha256: String
            var size: Int
            /// The sha256 of the one Wine's file this one replaces.
            var replaces: String
        }
        var format: Int
        var id: String
        /// The Wine's folder name, as profiles name it.
        var wine: String
        /// Added to the one Wine's own name (lib/wine/mgt-engine.json).
        var label: String
        /// Files the one Wine must have (the host side the changed files talk to).
        var base: [String: String]
        var files: [String: File]
    }

    struct Pack: Equatable {
        var folder: URL
        var manifest: Manifest
    }

    /// What a Wine was made from, kept inside it.
    struct Stamp: Codable, Equatable {
        var pack: String
        var base: String
    }

    static let stampPath = "lib/wine/mgt-wine-pack.json"
    static let enginePath = "lib/wine/mgt-engine.json"

    struct Problem: Error { var text: String }

    // MARK: Packs

    /// The pack for the Wine named `wine` in `packs` (Resources/wine-packs), or nil.
    static func pack(for wine: String?, in packs: URL) -> Pack? {
        guard let wine, !wine.isEmpty, !wine.hasPrefix("."), !wine.contains("/") else { return nil }
        let folders = (try? FileManager.default.contentsOfDirectory(at: packs, includingPropertiesForKeys: nil)) ?? []
        for folder in folders.sorted(by: { $0.path < $1.path }) {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("manifest.json")),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
                  manifest.format == 1, manifest.wine == wine, !manifest.files.isEmpty else { continue }
            return Pack(folder: folder, manifest: manifest)
        }
        return nil
    }

    // MARK: State

    static func stamp(of wine: URL) -> Stamp? {
        (try? Data(contentsOf: wine.appendingPathComponent(stampPath))).flatMap { try? JSONDecoder().decode(Stamp.self, from: $0) }
    }

    /// Every file of a Wine with its size, date and link target, as one checksum: another one Wine, or one with a
    /// changed file, gives another value. Reads no file's contents.
    static func fingerprint(_ wine: URL) -> String? {
        guard let entries = listing(wine, dates: true) else { return nil }
        var hasher = SHA256()
        for path in entries.keys.sorted() { hasher.update(data: Data("\(path)\t\(entries[path]!)\n".utf8)) }
        return hex(hasher.finalize())
    }

    /// True when `target` was made from this pack and the one Wine as it is now.
    static func isCurrent(_ target: URL, pack: Pack, base: URL) -> Bool {
        guard isWine(target), let stamp = stamp(of: target), stamp.pack == pack.manifest.id,
              let now = fingerprint(base) else { return false }
        return stamp.base == now
    }

    // MARK: Making it

    /// Makes the pack's Wine at `target` from the one Wine in `base`, or makes it again when either has changed.
    /// Returns nil, or what is wrong; then `target` is as it was. `inUse`: whether a program runs on `target` (a Wine
    /// in use is not replaced). Takes a second or so: call it off the main thread.
    static func make(_ pack: Pack, from base: URL, at target: URL, inUse: () -> Bool = { false },
                     log: (String) -> Void = { _ in }) -> String? {
        let fm = FileManager.default
        let name = target.lastPathComponent
        let parent = target.deletingLastPathComponent()
        let exists = (try? fm.attributesOfItem(atPath: target.path)) != nil
        if exists {
            guard stamp(of: target) != nil else {
                return "“\(name)” in \(parent.path) was not made by this version of MGT Launcher, so it was left as it is. "
                    + "Rename or move it, then try again."
            }
            if isCurrent(target, pack: pack, base: base) { return nil }
            if inUse() { return "“\(name)” is in use. Close its programs, then try again." }
        }
        // Left over from a run that was cut off. Only names this code gives.
        let making = ".\(name).making-", old = ".\(name).old-"
        for item in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? [] where item.hasPrefix(making) {
            try? fm.removeItem(at: parent.appendingPathComponent(item))
        }
        let fresh = parent.appendingPathComponent(making + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: fresh) }
        do {
            try check(base, for: pack)
            guard let before = fingerprint(base), let wanted = listing(base, dates: false) else {
                throw Problem(text: "MGT Launcher's Wine could not be read.")
            }
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try fm.copyItem(at: base, to: fresh)
            try replaceFiles(in: fresh, pack: pack)
            try rename(fresh, label: pack.manifest.label)
            try verify(fresh, against: wanted, pack: pack)
            guard fingerprint(base) == before else {
                throw Problem(text: "MGT Launcher's Wine changed while it was being copied. Try again.")
            }
            let stamp = Stamp(pack: pack.manifest.id, base: before)
            try JSONEncoder().encode(stamp).write(to: fresh.appendingPathComponent(stampPath), options: .atomic)
            try starts(fresh)
            guard exists else {
                try fm.moveItem(at: fresh, to: target)
                log("\(name) made from \(base.path)")
                return nil
            }
            if inUse() { throw Problem(text: "“\(name)” is in use. Close its programs, then try again.") }
            let aside = parent.appendingPathComponent(old + UUID().uuidString, isDirectory: true)
            try fm.moveItem(at: target, to: aside)
            do {
                try fm.moveItem(at: fresh, to: target)
            } catch {
                try? fm.moveItem(at: aside, to: target)
                throw error
            }
            try? fm.removeItem(at: aside)
            log("\(name) made again from \(base.path)")
            return nil
        } catch let problem as Problem {
            return problem.text
        } catch {
            return "“\(name)” could not be made: \(error.localizedDescription)"
        }
    }

    /// The one Wine is the one the pack's files were built for.
    private static func check(_ base: URL, for pack: Pack) throws {
        guard isWine(base) else { throw Problem(text: "MGT Launcher's Wine is not there.") }
        var expected = pack.manifest.base
        for (path, file) in pack.manifest.files { expected[path] = file.replaces }
        for (path, sum) in expected.sorted(by: { $0.key < $1.key }) {
            guard safe(path) else { throw Problem(text: "MGT Launcher's files for “\(pack.manifest.wine)” are damaged.") }
            guard sha256(base.appendingPathComponent(path)) == sum else {
                throw Problem(text: "MGT Launcher's files for “\(pack.manifest.wine)” were made for another version of its "
                    + "Wine (\(path) differs).")
            }
        }
    }

    /// Each new file gets the permissions of the one it replaces.
    private static func replaceFiles(in wine: URL, pack: Pack) throws {
        let fm = FileManager.default
        for path in pack.manifest.files.keys.sorted() {
            let destination = wine.appendingPathComponent(path)
            let permissions = try fm.attributesOfItem(atPath: destination.path)[.posixPermissions]
            try fm.removeItem(at: destination)
            try fm.copyItem(at: pack.folder.appendingPathComponent("wine").appendingPathComponent(path), to: destination)
            if let permissions { try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: destination.path) }
        }
    }

    /// "MGT Wine (one) 11.22" becomes "MGT Wine (one) 11.22 · <label>"; the file's other values stay.
    private static func rename(_ wine: URL, label: String) throws {
        let file = wine.appendingPathComponent(enginePath)
        guard var engine = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
              let name = engine["name"] as? String else {
            throw Problem(text: "MGT Launcher's Wine does not say what it is.")
        }
        engine["name"] = "\(name) · \(label)"
        try JSONSerialization.data(withJSONObject: engine, options: [.sortedKeys, .withoutEscapingSlashes])
            .write(to: file, options: .atomic)
    }

    /// Nothing missing, extra or of another size or link but the pack's files and the name; the pack's files are right.
    private static func verify(_ wine: URL, against wanted: [String: String], pack: Pack) throws {
        guard var found = listing(wine, dates: false) else { throw Problem(text: "The new Wine could not be read.") }
        var expected = wanted
        for path in pack.manifest.files.keys { found[path] = nil; expected[path] = nil }
        found[enginePath] = nil
        expected[enginePath] = nil
        guard found == expected else {
            let paths = Set(found.keys).union(expected.keys).filter { found[$0] != expected[$0] }.sorted()
            throw Problem(text: "The copy of MGT Launcher's Wine is not complete (\(paths.count) differences, first: \(paths.first ?? "")).")
        }
        for (path, file) in pack.manifest.files {
            let url = wine.appendingPathComponent(path)
            guard (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) == file.size,
                  sha256(url) == file.sha256 else {
                throw Problem(text: "MGT Launcher's files for “\(pack.manifest.wine)” are damaged (\(path)). Reinstall MGT Launcher.")
            }
        }
    }

    /// `wine --version` answers within 20 seconds. It uses no Windows setup.
    private static func starts(_ wine: URL) throws {
        let process = Process()
        process.executableURL = wine.appendingPathComponent("bin/wine")
        process.arguments = ["--version"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        if done.wait(timeout: .now() + 20) == .timedOut {
            process.terminate()
            throw Problem(text: "The new Wine did not answer.")
        }
        guard process.terminationStatus == 0 else {
            throw Problem(text: "The new Wine does not start (exit \(process.terminationStatus)).")
        }
    }

    // MARK: Files

    static func isWine(_ url: URL) -> Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: url.appendingPathComponent("bin/wine").path)
            && fm.isExecutableFile(atPath: url.appendingPathComponent("bin/wineserver").path)
    }

    /// A plain path below the Wine's folder.
    private static func safe(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == ".." || $0.isEmpty }
    }

    /// Every file and link below `root` (Finder's .DS_Store left out): "size", with `dates` "size date", or "-> target".
    private static func listing(_ root: URL, dates: Bool) -> [String: String]? {
        let top = root.path
        guard let walker = FileManager.default.enumerator(atPath: top) else { return nil }
        var entries: [String: String] = [:]
        for case let path as String in walker {
            var info = stat()
            let full = top + "/" + path
            guard lstat(full, &info) == 0 else { return nil }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: continue
            case S_IFLNK:
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: full) else { return nil }
                entries[path] = "-> \(target)"
            default:
                if path == ".DS_Store" || path.hasSuffix("/.DS_Store") { continue }
                entries[path] = dates ? "\(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)" : "\(info.st_size)"
            }
        }
        return entries.isEmpty ? nil : entries
    }

    static func sha256(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hex(hasher.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}
