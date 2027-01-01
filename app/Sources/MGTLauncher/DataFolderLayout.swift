import AppKit

/// The data folder's layout 2 (2026-12-16): folders at the top, no loose files.
///   Settings/  Library/  Cache/  Stores/ (0700)  Wine Setups/  Logs/  MGT Cache.noindex/  (Drivers/  Backups/)
/// At start, before anything reads data (MGTLauncherApp.init, after an import is swapped in):
/// - A folder of layout 1 is moved once: each item is renamed to its new place (same disk: no copy, nothing deleted),
///   only when the new place is free. The small files are copied first to Backups/before layout 2 <date>/, with the
///   list of moves (moves.json), so going back is a copy and the reverse renames. Sign-in files are renamed, never read.
/// - Builds from before layout 2 look only at the old places: they see an empty library and write fresh files there
///   (preferred to old builds changing the new data). Those files are moved at every start to
///   Backups/written by an older build <date>/, never over the moved data.
/// - Library/.layout names the oldest build that can read the folder (`readableFrom`); an older build of layout 2 does
///   not open it (only when the folder really
///   changed in a way older builds can't read, not because a newer build opened it).
@MainActor
enum DataFolderLayout {
    static let version = 2
    /// The build of the last change to the data folder that older builds can't read. Raise it to the build number of
    /// the commit that makes such a change (app/build-number-base + commits): a file or folder moved or renamed here,
    /// or a file's form changed so that an older build misreads it. A new key in a file or a new file does not raise it.
    /// Builds from this number on open the folder; older ones refuse.
    static let readableFrom = 856
    /// What happened at start: said in the app log once the engine is up.
    static var notes: [String] = []

    /// Layout 1's items and their place in layout 2, in the order they move (a folder before the files that go into
    /// it). Shader caches, Wine setups, logs, drivers and backups do not move.
    static let moves: [(old: String, new: String)] = [
        ("Settings.json", "Settings/Settings.json"),
        ("Log Presets.json", "Settings/Log Presets.json"),
        ("Trace Presets.json", "Settings/Trace Presets.json"),
        ("Windows PCs", "Settings/Windows PCs"),
        ("Library.json", "Library/Library.json"),
        ("library-state.json", "Library/Library state.json"),
        ("library-order.json", "Library/Order.json"),
        ("lists.json", "Library/Lists.json"),
        ("game-notes.json", "Library/Notes.json"),
        ("Wine Setups.json", "Library/Wine Setups.json"),
        ("Machine.json", "Library/Machine.json"),
        ("Profiles", "Library/Profiles"),
        ("Profile Drafts", "Library/Profiles/Drafts"),
        ("Covers", "Library/Covers"),
        ("Groups", "Library/Groups"),
        ("Mods", "Library/Mods"),
        ("cache", "Cache/Stores"),
        ("Game sizes.json", "Cache/Sizes/Game sizes.json"),
        ("storage-sizes.json", "Cache/Sizes/storage-sizes.json"),
        ("shader-cache-sizes.json", "Cache/Sizes/shader-cache-sizes.json"),
        ("Program Names.noindex", "Cache/Program Names.noindex"),
        ("Tools", "Cache/Tools"),
        ("bin", "Cache/Tools"),          // its files (gogdl) go into Cache/Tools
        ("redist", "Cache/Tools/redist"),
        ("gstreamer-registry.bin", "Cache/gstreamer-registry.bin"),
        ("legendary", "Stores/Epic"),
        ("nile", "Stores/Amazon"),
        ("amazon-setup-applied.json", "Stores/Amazon/setup-applied.json"),
        ("gog-auth.json", "Stores/GOG/auth.json"),
        ("gog-scripts-applied.json", "Stores/GOG/scripts-applied.json"),
        ("gog-save-sync.ts", "Stores/GOG/save-sync.ts"),
        ("Xbox", "Stores/Xbox"),
        ("Installers", "Stores/Launchers"),
        ("launcher-installs.json", "Stores/Launchers/launcher-installs.json"),
        ("steamgriddb-key", "Stores/steamgriddb-key"),
    ]
    /// Sign-ins: renamed with their folders, never copied into the backup.
    static let signIns: Set<String> = ["legendary", "nile", "gog-auth.json", "Xbox", "steamgriddb-key"]
    /// Folders that may be large (images, mods, downloads): moved, not copied into the backup.
    static let notBackedUp: Set<String> = ["Covers", "Mods", "cache", "Program Names.noindex", "Tools", "bin", "redist",
                                           "gstreamer-registry.bin", "Installers"]
    /// Layout 2's own top-level names (a stray of an older build never has one of these, in any case).
    static let topNames: Set<String> = ["settings", "library", "cache", "stores", "wine setups", "logs", "drivers",
                                        "backups", "separate prefixes"]

    private struct Mark: Codable {
        var layout: Int
        /// The oldest build that can open the folder. Stored as "newestBuild": builds 856-868 read that key, refuse when
        /// it is above their own number and write their own number when it is below (each such start locks out the
        /// builds before it until a build from 869 on starts and writes `readableFrom` again).
        var readableFrom: Int
        var since: Date?

        enum CodingKeys: String, CodingKey { case layout, readableFrom = "newestBuild", since }
    }

    private static var root: URL { Paths.support }
    private static var markFile: URL { root.appendingPathComponent("Library/.layout") }
    private static var thisBuild: Int { Int(AppUpdate.build) ?? 0 }

    static func prepare() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return }   // a fresh start: Welcome makes it
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: markFile), let mark = try? decoder.decode(Mark.self, from: data) {
            refuseIfOlder(than: mark)
            moveStrays()
            // Not refused: every change to the data up to this build is in this build's floor, so the floor is written
            // as it is, also lower than the mark (a build from before 869 wrote its own number there).
            if mark.layout != version || mark.readableFrom != floorToWrite {
                writeMark(Mark(layout: version, readableFrom: floorToWrite, since: mark.since))
            }
            return
        }
        migrate()
        writeMark(Mark(layout: version, readableFrom: floorToWrite, since: Date()))
    }

    /// What this build writes: `readableFrom`, never above its own number (a build never locks itself out).
    private static var floorToWrite: Int { thisBuild > 0 ? min(readableFrom, thisBuild) : readableFrom }

    // MARK: The move (once)

    private static func migrate() {
        let fm = FileManager.default
        let present = Set((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])   // exact names: "cache" is not "Cache"
        // The Vulkan driver files (one per driver a launch used) go into Cache/Vulkan drivers; the engine writes them
        // again at the next launch, naming a data-folder driver from there.
        let vulkan = present.filter(isVulkanFile).sorted()
        let pending = moves.filter { present.contains($0.old) } + vulkan.map { (old: $0, new: "Cache/Vulkan drivers/\($0)") }
        if pending.isEmpty { return }
        let stamp = Self.stamp()

        // The backup first: the small files and folders, and the list of moves (filled in below).
        let backup = root.appendingPathComponent("Backups/before layout 2 \(stamp)", isDirectory: true)
        try? fm.createDirectory(at: backup, withIntermediateDirectories: true)
        for item in pending where !signIns.contains(item.old) && !notBackedUp.contains(item.old) {
            try? fm.copyItem(at: root.appendingPathComponent(item.old), to: backup.appendingPathComponent(item.old))
        }

        // "cache" becomes "Cache/Stores": on a disk that does not tell case apart "Cache" is the same name, so the old
        // folder is set aside first.
        var sources: [String: URL] = [:]
        if present.contains("cache") {
            let aside = root.appendingPathComponent(".cache layout 1", isDirectory: true)
            if (try? fm.moveItem(at: root.appendingPathComponent("cache"), to: aside)) != nil { sources["cache"] = aside }
        }

        var done: [[String: String]] = [], kept: [String] = []
        for item in pending {
            let source = sources[item.old] ?? root.appendingPathComponent(item.old)
            let target = root.appendingPathComponent(item.new)
            makeParent(of: target, privately: item.new.hasPrefix("Stores/"))
            if item.old == "bin" {
                // Its files join Cache/Tools; the emptied folder goes.
                for name in (try? fm.contentsOfDirectory(atPath: source.path)) ?? [] {
                    let to = target.appendingPathComponent(name)
                    try? fm.createDirectory(at: target, withIntermediateDirectories: true)
                    if !fm.fileExists(atPath: to.path), (try? fm.moveItem(at: source.appendingPathComponent(name), to: to)) != nil {
                        done.append(["from": "bin/\(name)", "to": "\(item.new)/\(name)"])
                    }
                }
                if ((try? fm.contentsOfDirectory(atPath: source.path)) ?? []).filter({ $0 != ".DS_Store" }).isEmpty {
                    try? fm.removeItem(at: source)
                } else { kept.append(item.old) }
                continue
            }
            // A new place made empty before the move (a folder asked for early) is taken.
            if isEmptyFolder(target) { try? fm.removeItem(at: target) }
            if fm.fileExists(atPath: target.path) { kept.append(item.old); continue }
            do {
                try fm.moveItem(at: source, to: target)
                done.append(["from": item.old, "to": item.new])
            } catch {
                kept.append(item.old)
            }
        }
        // The old "cache" held winetricks' cache too (XDG_CACHE_HOME was the data folder's "Cache"): back to Cache/.
        let winetricks = root.appendingPathComponent("Cache/Stores/winetricks"), wanted = root.appendingPathComponent("Cache/winetricks")
        if fm.fileExists(atPath: winetricks.path), !fm.fileExists(atPath: wanted.path) { try? fm.moveItem(at: winetricks, to: wanted) }
        // Set aside but not moved: back to its name.
        if let aside = sources["cache"], fm.fileExists(atPath: aside.path) {
            try? fm.moveItem(at: aside, to: root.appendingPathComponent("cache"))
        }
        // Sign-ins and store tools: readable only by the user (a moved folder keeps the mode it had).
        let stores = root.appendingPathComponent("Stores", isDirectory: true)
        for folder in [stores] + ((try? fm.contentsOfDirectory(at: stores, includingPropertiesForKeys: nil)) ?? [])
        where (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
        // Run 1's per-game prefixes folder, made empty at every start until now: an empty one goes.
        let prefixes = root.appendingPathComponent("Prefixes")
        if present.contains("Prefixes"), isEmptyFolder(prefixes) { try? fm.removeItem(at: prefixes) }

        let list = ["moved": done, "kept at the old place (the new place was taken)": kept.map { ["item": $0] }]
        if let data = try? JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: backup.appendingPathComponent("moves.json"))
        }
        notes.append("Data folder: layout 2: \(done.count) items moved into Settings, Library, Cache and Stores; the small "
                     + "files before the move are in Backups/\(backup.lastPathComponent)"
                     + (kept.isEmpty ? "" : "; kept at the old place (the new place was taken): \(kept.joined(separator: ", "))"))
    }

    // MARK: Older builds

    /// Files and folders an older build (layout 1) wrote at the old places: into Backups, never over the moved data.
    private static func moveStrays() {
        let fm = FileManager.default
        let oldNames = Set(moves.map(\.old))
        let present = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        // An older build makes an empty Prefixes at every start: it goes. One with run 1's prefixes in it stays.
        if present.contains("Prefixes"), isEmptyFolder(root.appendingPathComponent("Prefixes")) {
            try? fm.removeItem(at: root.appendingPathComponent("Prefixes"))
        }
        let strays = present.filter { (oldNames.contains($0) || isVulkanFile($0)) && !topNames.contains($0.lowercased()) }
        guard !strays.isEmpty else { return }
        let folder = root.appendingPathComponent("Backups/written by an older build \(stamp())", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var moved: [String] = []
        for name in strays where (try? fm.moveItem(at: root.appendingPathComponent(name), to: folder.appendingPathComponent(name))) != nil {
            moved.append(name)
        }
        if !moved.isEmpty {
            notes.append("Data folder: an older MGT Launcher (before layout 2) wrote \(moved.joined(separator: ", ")) at the "
                         + "old places; moved to Backups/\(folder.lastPathComponent). Nothing of this library was changed.")
        }
    }

    /// A build older than the folder's data form (the mark's `readableFrom`) does not open it.
    private static func refuseIfOlder(than mark: Mark) {
        guard thisBuild > 0, mark.readableFrom > thisBuild else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["MGT_LAYOUT_TEST"] == "1" {
            print("layout: refused: build \(thisBuild) is older than build \(mark.readableFrom)")
            exit(3)
        }
        #endif
        let alert = NSAlert()
        alert.messageText = "This data folder needs a newer MGT Launcher"
        alert.informativeText = "MGT Launcher build \(mark.readableFrom) changed how this folder is stored, and this "
            + "build (\(thisBuild)) can't read it. Opening it could damage the data, so it does not. Use build "
            + "\(mark.readableFrom) or later.\n\n"
            + root.path
        alert.addButton(withTitle: "Quit")
        NSApplication.shared.activate()
        alert.runModal()
        exit(0)
    }

    // MARK: Helpers

    private static func writeMark(_ mark: Mark) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(mark) else { return }
        try? FileManager.default.createDirectory(at: markFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: markFile, options: .atomic)
    }

    private static func makeParent(of target: URL, privately: Bool) {
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        guard !fm.fileExists(atPath: parent.path) else { return }
        try? fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: privately ? [.posixPermissions: 0o700] : nil)
        if privately { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent("Stores").path) }
    }

    /// vulkan-icd.json, vulkan-icd-<hash>.json, vulkan-icd-tool.json: written by launch.py before layout 2.
    private static func isVulkanFile(_ name: String) -> Bool { name.hasPrefix("vulkan-icd") && name.hasSuffix(".json") }

    private static func isEmptyFolder(_ url: URL) -> Bool {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
        return ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? ["?"]).filter { $0 != ".DS_Store" }.isEmpty
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter.string(from: Date())
    }

    #if DEBUG
    /// MGT_LAYOUT_TEST=1: prepares the data folder (MGT_SUPPORT_DIR), prints its top and the notes, and quits.
    static func runTestIfRequested() {
        guard ProcessInfo.processInfo.environment["MGT_LAYOUT_TEST"] == "1" else { return }
        let top = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0 != ".DS_Store" }.sorted()
        print("layout: top: \(top.joined(separator: " | "))")
        for note in notes { print("layout: \(note)") }
        exit(0)
    }
    #endif
}
