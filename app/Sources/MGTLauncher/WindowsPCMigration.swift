import Foundation

/// Built-in PCs are locked since 2026-11-29; before, an edit was the user's file under the built-in PC's id. Each such
/// edit becomes one of the user's presets, and the games that chose the edited PC, or get it from their profile, move to
/// it ("Copy edits, reset default"). Wine default's edit is kept as a preset too, with no game moved
/// to it: games without their own PC are sent nothing again. Everything touched is copied to `backup` first; when that
/// fails nothing is changed. Interrupted, the next start finishes it: an edit's own file is removed last.
/// Foundation only: a test compiles this file alone.
enum WindowsPCMigration {
    /// `profilePCs`: the PC each shipped profile names, by the profile's id. `renamed`: old PC ids and what they are
    /// now. Returns what was done, one line each; empty when there was nothing to do.
    static func run(shipped: [WindowsPC], renamed: [String: String], profilePCs: [String: String],
                    pcs: URL, overrides: URL, custom: URL, backup: URL) throws -> [String] {
        let fm = FileManager.default
        func jsonFiles(_ folder: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        let files: [(url: URL, pc: WindowsPC)] = jsonFiles(pcs).compactMap { url in
            guard let pc = try? JSONDecoder().decode(WindowsPC.self, from: Data(contentsOf: url)) else { return nil }
            return (url, pc)
        }
        let edits = files.compactMap { file in shipped.first { $0.id == file.pc.id }.map { (file.url, file.pc, $0) } }
        guard !edits.isEmpty else { return [] }

        var notes: [String] = []
        var copies: [WindowsPC] = []
        var moved: [String: String] = [:]
        var existing = files.map(\.pc).filter { pc in !shipped.contains { $0.id == pc.id } }
        for (_, edit, original) in edits {
            guard !edit.sameContent(as: original) else {
                notes.append("\(original.name): the same as the built-in PC; its file is removed.")
                continue
            }
            var copy = edit
            (copy.order, copy.forGame) = (nil, nil)
            // A copy made by a start that was interrupted is used again; another preset is never overwritten.
            var number = 1
            while true {
                copy.id = "my-\(edit.id)" + (number == 1 ? "" : "-\(number)")
                guard let there = existing.first(where: { $0.id == copy.id }) else {
                    let wanted = edit.name == original.name ? copyNames[edit.id] ?? "My PC" : edit.name
                    copy.name = WindowsPCName.unique(wanted, taken: (shipped + existing).map(\.name))
                    existing.append(copy)
                    copies.append(copy)
                    break
                }
                copy.name = there.name
                if there.sameContent(as: copy) { break }
                number += 1
            }
            if edit.id == defaultID {
                notes.append("\(original.name): its changed values are kept as \"\(copy.name)\"; games without their own PC are sent nothing again.")
            } else {
                moved[edit.id] = copy.id
                notes.append("\(original.name): its changed values are now \"\(copy.name)\".")
            }
        }

        // The game records that change: a saved choice, or a profile's PC without one.
        var records: [(url: URL, data: Data)] = []
        func target(_ id: String?) -> String? { id.flatMap { moved[renamed[$0] ?? $0] } }
        for url in jsonFiles(overrides) + jsonFiles(custom) {
            guard var record = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
                  let new = target(record["windowsPC"] as? String) else { continue }
            record["windowsPC"] = new
            records.append((url, try data(record)))
            notes.append("Game record \(url.lastPathComponent): now uses \(new).")
        }
        for (id, pc) in profilePCs.sorted(by: { $0.key < $1.key }) {
            let url = overrides.appendingPathComponent("\(id).json")
            guard let new = target(pc) else { continue }
            var record: [String: Any] = [:]
            if fm.fileExists(atPath: url.path) {
                // A record that cannot be read is left alone, never replaced.
                guard let read = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else { continue }
                record = read
            }
            guard record["windowsPC"] == nil else { continue }
            record["windowsPC"] = new
            records.append((url, try data(record)))
            notes.append("Game record \(url.lastPathComponent) (its profile names the PC): now uses \(new).")
        }

        // The backup, complete before the first change.
        for (folder, name, urls) in [(pcs, "Windows PCs", jsonFiles(pcs)),
                                     (overrides, "Overrides", records.map(\.url)), (custom, "Custom", records.map(\.url))] {
            let place = backup.appendingPathComponent(name, isDirectory: true)
            for url in urls where url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path
                && fm.fileExists(atPath: url.path) {
                try fm.createDirectory(at: place, withIntermediateDirectories: true)
                let saved = place.appendingPathComponent(url.lastPathComponent)
                try fm.copyItem(at: url, to: saved)
                guard fm.contentsEqual(atPath: url.path, andPath: saved.path) else { throw CocoaError(.fileWriteUnknown) }
            }
        }
        // Backups and Windows PCs are made only when something goes into them.
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        try Data((notes.joined(separator: "\n") + "\n").utf8).write(to: backup.appendingPathComponent("What changed.txt"))
        if !copies.isEmpty { try fm.createDirectory(at: pcs, withIntermediateDirectories: true) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        for copy in copies {
            try encoder.encode(copy).write(to: pcs.appendingPathComponent("\(copy.id).json"), options: .atomic)
        }
        for record in records { try record.data.write(to: record.url, options: .atomic) }
        for (url, _, _) in edits { try fm.removeItem(at: url) }
        return notes
    }

    private static let defaultID = "default"
    /// Names of the copies, short enough for the list; a PC the user had renamed keeps that name.
    private static let copyNames = ["default": "My default", "mac-gpu": "My Mac GPU", "standard": "My Standard PC",
                                    "high-end-nvidia": "My NVIDIA PC", "high-end-amd": "My AMD PC",
                                    "forza-horizon-6": "My Forza PC"]

    private static func data(_ record: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }
}
