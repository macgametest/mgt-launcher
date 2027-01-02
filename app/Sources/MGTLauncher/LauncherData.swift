import AppKit
import UniformTypeIdentifiers

/// File › Export Launcher Data… / Import Launcher Data…: the whole MGT Launcher folder (library, game
/// settings, Settings.json, lists, covers, store install records, Wine setups with their saves, save backups) in one
/// .mgtdata file (Apple Archive, LZFSE, as .mgtwine), to move to another Mac. Never in it: store sign-ins, the
/// SteamGridDB key, logs, caches, the Xbox runtime (set up again). Shader caches only when chosen.
/// Import never replaces the folder while the app uses it: the archive is unpacked next to it ("MGT Launcher
/// (importing)") and swapped in at the next start (`swapInIfReady`, first thing at launch); the folder that was there is
/// kept as "MGT Launcher (before import <date>)", and this Mac's own sign-ins are copied into the imported folder.
struct LauncherDataManifest: Codable {
    static let fileName = ".mgt-data.json"
    /// 2: the data folder's layout 2 (Settings, Library, Cache, Stores). An archive of format 1 is moved to the new
    /// places at the start that swaps it in (DataFolderLayout).
    static let currentFormat = 2
    var format = LauncherDataManifest.currentFormat
    var exported: Date
    var mac: String
    var appVersion: String
    var wineVersion: String
    var games: [String]
    var setups: [String]
    var drives: [String]
    var bytes: Int64
    var entries: Int
    var shaderCaches: Bool
    var note: String?
}

@MainActor
enum LauncherData {
    static let fileExtension = "mgtdata"
    static let contentType = UTType(exportedAs: "com.mgt.launcher-data", conformingTo: .data)

    /// Never exported: sign-ins and keys, and what this Mac rebuilds.
    nonisolated static let alwaysLeftOut: [String] = ["Logs", "Cache", RunCommandHistory.relativePath] + thisMacsSignIns
    nonisolated static let shaderCacheFolders = [ShaderCaches.rootName, "MGT-Proton Cache", "DXVK Cache", "Zink Cache", "Driver Caches", "Retired caches"]
    /// This Mac's own sign-ins and keys: never exported, and kept through an import (the
    /// sign-in files on the target Mac are kept intact).
    nonisolated static let thisMacsSignIns: [String] = signInPlaces.map(\.now)
    /// Each sign-in file's place in layout 2 and in layout 1 (an imported archive of format 1 has the old one).
    nonisolated static let signInPlaces: [(now: String, before: String)] = [
        ("Stores/Epic/user.json", "legendary/user.json"), ("Stores/GOG/auth.json", "gog-auth.json"),
        ("Stores/steamgriddb-key", "steamgriddb-key"), ("Stores/Amazon/nile/current_user.json", "nile/nile/current_user.json"),
        ("Stores/Xbox/Xodus/.xodus-keyring.ron", "Xbox/Xodus/.xodus-keyring.ron"),
    ]

    /// Relative paths to export (parents before their contents).
    nonisolated static func paths(in root: URL, setups: Bool, shaderCaches: Bool) -> [String] {
        var leftOut = alwaysLeftOut + (shaderCaches ? [] : shaderCacheFolders)
        if !setups { leftOut += ["Wine Setups", "prefix", "prefix-older"] }
        func skipped(_ path: String) -> Bool {
            let name = (path as NSString).lastPathComponent
            if name == ".DS_Store" || name.hasPrefix(".import-") || name.hasSuffix(".enc") && path.hasPrefix("Stores/Amazon/") { return true }
            if path.hasPrefix("prefix.failed") { return true }
            return leftOut.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        var result: [String] = []
        guard let items = FileManager.default.enumerator(atPath: root.path) else { return [] }
        while let relative = items.nextObject() as? String {
            if skipped(relative) {
                var info = stat()
                if lstat(root.path + "/" + relative, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR { items.skipDescendants() }
                continue
            }
            result.append(relative)
        }
        return result
    }

    nonisolated static func bytes(of paths: [String], in root: URL) -> Int64 {
        var total: Int64 = 0
        for relative in paths {
            var info = stat()
            if lstat(root.path + "/" + relative, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG { total += Int64(info.st_size) }
        }
        return total
    }

    // MARK: Export

    static func export() {
        if Engine.shared.runningGameID != nil || Engine.shared.isBusy || !Stores.shared.installs.isEmpty {
            Alerts.show("Quit games and installs first", "A running game, installer or download changes files while they are copied. Export again when nothing runs.")
            return
        }
        AppSettings.writeNow()
        let root = Paths.support
        // Short captions: the panel's file browser leaves little room.
        let setupsBox = NSButton(checkboxWithTitle: "Wine setups (with their saves)", target: nil, action: nil)
        setupsBox.state = .on
        let cachesBox = NSButton(checkboxWithTitle: "Shader caches", target: nil, action: nil)
        let note = NSTextField(labelWithString: "Not included: store sign-ins, saves in Documents.")
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        let accessory = paddedAccessory([setupsBox, cachesBox, note])

        let panel = NSSavePanel()
        panel.title = "Export Launcher Data"
        panel.prompt = "Export"
        panel.allowedContentTypes = [contentType]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "MGT data \(Date().formatted(.iso8601.year().month().day())).\(fileExtension)"
        panel.directoryURL = UserDefaults.standard.string(forKey: "wineSetupExportFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        panel.accessoryView = accessory
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, var destination = panel.url else { return }
        if destination.pathExtension.lowercased() != fileExtension { destination.appendPathExtension(fileExtension) }
        if destination.path.hasPrefix(root.path + "/") {
            Alerts.show("Choose another folder", "The file can't be saved inside MGT Launcher's own folder.")
            return
        }
        UserDefaults.standard.set(destination.deletingLastPathComponent().path, forKey: "wineSetupExportFolder")
        let setups = setupsBox.state == .on, caches = cachesBox.state == .on
        let games = GameLibrary.shared.games
        let gameNames = games.map(\.name).sorted()
        let drives = Array(Set(games.compactMap { LibraryRecordVolume.volume(of: $0.exePath) }.map { ($0 as NSString).lastPathComponent })).sorted()
        let setupNames = ["Shared · 64-bit", "Shared · 32-bit"] + WineSetupStore.shared.setups.map(\.displayName)
        let wine = Engine.shared.wineVersion
        let model = ArchiveJobModel(title: "Exporting MGT Launcher's data", unit: .bytes)
        WineSetupArchiveJobs.shared.begin(exporting: nil)
        ArchiveJobWindow.show(model)
        Engine.shared.report("Launcher data: exporting to \(destination.path) (Wine setups \(setups ? "in" : "left out"), shader caches \(caches ? "in" : "left out"))")
        Task.detached(priority: .userInitiated) {
            let list = paths(in: root, setups: setups, shaderCaches: caches)
            let total = bytes(of: list, in: root)
            let manifest = LauncherDataManifest(exported: Date(), mac: WineSetupArchive.macDescription(), appVersion: WineSetupArchive.appVersion,
                                                wineVersion: wine, games: gameNames, setups: setups ? setupNames : [],
                                                drives: drives, bytes: total, entries: list.count + 1, shaderCaches: caches)
            let progress = ArchiveProgress(total: total)
            await MainActor.run { model.attach(progress) }
            let result: Result<Void, Error> = Result {
                try WineSetupArchive.export(root, manifest: manifest, manifestName: LauncherDataManifest.fileName, paths: list,
                                            to: destination, progress: progress)
            }
            let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init) ?? 0
            await MainActor.run {
                WineSetupArchiveJobs.shared.end(exporting: nil)
                switch result {
                case .success:
                    let text = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                    model.finish(.done(title: "Exported", detail: "\(destination.lastPathComponent) · \(text)", reveal: destination))
                    Engine.shared.report("Launcher data: exported, \(text)")
                case .failure(let error) where error is CancellationError:
                    model.finish(.cancelled)
                case .failure(let error):
                    model.finish(.failed(error.localizedDescription))
                    Engine.shared.report("Launcher data: export failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// The panel's options in a box with margins, centred under the file browser (a bare stack sat against the
    /// panel's left edge and, with the browser open, against the file list).
    static func paddedAccessory(_ views: [NSView]) -> NSView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        let size = stack.fittingSize
        let container = NSView(frame: NSRect(x: 0, y: 0, width: size.width + 40, height: size.height + 24))
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 20),
        ])
        return container
    }

    // MARK: Import

    static func chooseImport() {
        let panel = NSOpenPanel()
        panel.title = "Import Launcher Data"
        panel.prompt = "Open"
        panel.allowedContentTypes = [contentType]
        panel.allowsMultipleSelection = false
        startMeasuring()  // while the user picks the file
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    /// The current data folder and the copies earlier imports left ("(before import …)"), for the import question.
    struct FolderSizes: Sendable { var current: Int64; var olderCount: Int; var older: Int64 }
    private static var measuring: Task<FolderSizes, Never>?

    static func startMeasuring() {
        measuring = Task.detached(priority: .userInitiated) { measureFolders() }
    }

    nonisolated static func olderCopies() -> [URL] {
        let support = Paths.support, parent = support.deletingLastPathComponent()
        let prefix = "\(support.lastPathComponent) (before import "
        return ((try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
    }

    nonisolated static func measureFolders() -> FolderSizes {
        let older = olderCopies()
        return FolderSizes(current: allocatedSize(Paths.support), olderCount: older.count,
                           older: older.reduce(0) { $0 + allocatedSize($1) })
    }

    /// Space a folder takes on disk (symbolic links, such as a Wine setup's drive links, are not followed).
    nonisolated static func allocatedSize(_ folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    /// Waits for the sizes; a small "Checking…" window shows only when that takes longer than half a second.
    private static func sizesWithNote(_ task: Task<FolderSizes, Never>) async -> FolderSizes {
        let note = CheckingNote()
        let show = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { note.show() }
        }
        let sizes = await task.value
        show.cancel()
        note.close()
        return sizes
    }

    @MainActor private final class CheckingNote {
        private var panel: NSPanel?
        func show() {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 64), styleMask: [.titled],
                                backing: .buffered, defer: false)
            panel.title = "Import Launcher Data"
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            let label = NSTextField(labelWithString: "Checking MGT Launcher's folder…")
            let stack = NSStackView(views: [spinner, label])
            stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
            panel.contentView = stack
            WindowPlaces.center(panel)
            panel.orderFront(nil)
            self.panel = panel
        }
        func close() { panel?.close(); panel = nil }
    }

    nonisolated static var staging: URL {
        Paths.support.deletingLastPathComponent().appendingPathComponent("\(Paths.support.lastPathComponent) (importing)", isDirectory: true)
    }
    nonisolated static let readyMarker = ".mgt-import-ready"

    /// A .mgtdata from Finder or chosen: shows what it holds, then unpacks it next to the current folder.
    static func open(_ url: URL) {
        let manifest: LauncherDataManifest
        do {
            manifest = try WineSetupArchive.readManifest(url, as: LauncherDataManifest.self, named: LauncherDataManifest.fileName,
                                                          what: "MGT Launcher data")
        } catch {
            Alerts.show("Can't import “\(url.lastPathComponent)”", error.localizedDescription)
            return
        }
        guard manifest.format <= LauncherDataManifest.currentFormat else {
            Alerts.show("This file needs a newer MGT Launcher", "Update MGT Launcher, then import it again.")
            return
        }
        if Engine.shared.runningGameID != nil || Engine.shared.isBusy || !Stores.shared.installs.isEmpty {
            Alerts.show("Quit games and installs first", "Importing replaces MGT Launcher's data when the app restarts.")
            return
        }
        let size = ByteCountFormatter.string(fromByteCount: manifest.bytes, countStyle: .file)
        let free = WineSetupArchive.freeSpace(at: Paths.support) ?? 0
        guard free > manifest.bytes + 1_000_000_000 else {
            Alerts.show("Not enough space", "Importing needs \(size) and 1 GB to spare; \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) is free.")
            return
        }
        let task = measuring ?? Task.detached(priority: .userInitiated) { measureFolders() }
        measuring = nil
        Task { @MainActor in
            let sizes = await sizesWithNote(task)
            confirmAndUnpack(url, manifest: manifest, size: size, sizes: sizes)
        }
    }

    private static func confirmAndUnpack(_ url: URL, manifest: LauncherDataManifest, size: String, sizes: FolderSizes) {
        let bytes = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        let name = Paths.support.lastPathComponent
        let date = manifest.exported.formatted(date: .abbreviated, time: .shortened)
        var facts = "Exported \(date) on \(manifest.mac) with MGT Launcher \(manifest.appVersion).\n"
        facts += "\(manifest.games.count) games. "
        facts += manifest.setups.isEmpty ? "No Wine setups. " : "Wine setups: \(manifest.setups.joined(separator: ", ")). "
        facts += "\(size) after import.\n\n"
        facts += "Your current data is kept, not deleted: the “\(name)” folder (\(bytes(sizes.current))) is renamed to "
        facts += "“\(name) (before import …)” in the same place when MGT Launcher restarts. Delete it yourself when you no "
        facts += "longer need it. This Mac's store sign-ins stay."
        if sizes.olderCount > 0 {
            let copies = sizes.olderCount == 1 ? "1 older copy" : "\(sizes.olderCount) older copies"
            facts += "\n\n\(copies) from earlier imports \(sizes.olderCount == 1 ? "uses" : "use") \(bytes(sizes.older))."
        }
        while true {
            switch Alerts.show("Import MGT Launcher data?", facts, buttons: ["Import and Restart", "Show Current Folder", "Cancel"]) {
            case 0: break
            case 1:
                NSWorkspace.shared.activateFileViewerSelecting([Paths.support])
                continue
            default: return
            }
            break
        }

        let model = ArchiveJobModel(title: "Importing MGT Launcher's data", unit: .entries)
        WineSetupArchiveJobs.shared.begin(exporting: nil)
        ArchiveJobWindow.show(model)
        let target = staging
        try? FileManager.default.removeItem(at: target)
        Engine.shared.report("Launcher data: importing \(url.path)")
        Task.detached(priority: .userInitiated) {
            let progress = ArchiveProgress(total: Int64(manifest.entries) + 1)
            await MainActor.run { model.attach(progress) }
            let result: Result<Void, Error> = Result {
                try WineSetupArchive.unpack(url, into: target, manifestName: LauncherDataManifest.fileName, required: manifest.format >= 2 ? "Library/Profiles" : "Profiles",
                                            missing: "The file holds no MGT Launcher library.", progress: progress)
                try Data("ready\n".utf8).write(to: target.appendingPathComponent(readyMarker))
            }
            await MainActor.run {
                WineSetupArchiveJobs.shared.end(exporting: nil)
                switch result {
                case .success:
                    model.finish(.done(title: "Imported", detail: "MGT Launcher restarts to use it.", reveal: nil))
                    Engine.shared.report("Launcher data: unpacked; it is used from the next start")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { relaunch() }
                case .failure(let error) where error is CancellationError:
                    model.finish(.cancelled)
                case .failure(let error):
                    model.finish(.failed(error.localizedDescription))
                    Engine.shared.report("Launcher data: import failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Starts a new copy of the app a moment after this one has quit.
    static func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1.5; /usr/bin/open -n \"$0\"", Bundle.main.bundleURL.path]
        try? process.run()
        NSApp.terminate(nil)
    }

    /// First thing at launch: an import that finished unpacking replaces the data folder; the old one is kept beside it.
    nonisolated static func swapInIfReady() {
        let fm = FileManager.default
        let target = staging
        guard fm.fileExists(atPath: target.appendingPathComponent(readyMarker).path) else {
            // An unfinished import (quit or crash while unpacking) is removed.
            if fm.fileExists(atPath: target.path) { try? fm.removeItem(at: target) }
            return
        }
        let support = Paths.support
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-").prefix(16)
        let kept = support.deletingLastPathComponent().appendingPathComponent("\(support.lastPathComponent) (before import \(stamp))", isDirectory: true)
        do {
            if fm.fileExists(atPath: support.path) { try fm.moveItem(at: support, to: kept) }
            try fm.moveItem(at: target, to: support)
            try? fm.removeItem(at: support.appendingPathComponent(readyMarker))
            keepSignIns(from: kept, into: support)
        } catch {
            // Put the old folder back when the swap could not finish.
            if !fm.fileExists(atPath: support.path), fm.fileExists(atPath: kept.path) { try? fm.moveItem(at: kept, to: support) }
        }
    }

    /// Copies this Mac's sign-in files from the folder that was there into the imported one (the export never has
    /// them), with their permissions; folders made for them are readable only by the user. The copies in the
    /// "(before import …)" folder stay as they were.
    nonisolated private static func keepSignIns(from old: URL, into new: URL) {
        let fm = FileManager.default
        // The imported folder is moved to layout 2 right after (DataFolderLayout) when it has no layout mark yet: its
        // sign-ins go to the old places then, and move with the rest.
        let importedIsNew = fm.fileExists(atPath: new.appendingPathComponent("Library/.layout").path)
        for place in signInPlaces {
            let fromNow = old.appendingPathComponent(place.now)
            let source = fm.fileExists(atPath: fromNow.path) ? fromNow : old.appendingPathComponent(place.before)
            let destination = new.appendingPathComponent(importedIsNew ? place.now : place.before)
            guard fm.fileExists(atPath: source.path), !fm.fileExists(atPath: destination.path) else { continue }
            let folder = destination.deletingLastPathComponent()
            if !fm.fileExists(atPath: folder.path) {
                try? fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try? fm.copyItem(at: source, to: destination)
            if let mode = (try? fm.attributesOfItem(atPath: source.path))?[.posixPermissions] {
                try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: destination.path)
            }
        }
    }

    #if DEBUG
    /// MGT_DATA_TEST="export|<file>" (whole folder, Wine setups in, caches out) or "import|<file>" (unpacks into the
    /// "(importing)" folder, marks it ready; the swap happens at the next start). Prints one line and quits.
    static func runTestIfRequested() {
        guard let spec = ProcessInfo.processInfo.environment["MGT_DATA_TEST"], !spec.isEmpty else { return }
        let parts = spec.components(separatedBy: "|")
        let root = Paths.support
        Thread.detachNewThread {
            var line: String
            do {
                let file = URL(fileURLWithPath: parts[1])
                if parts[0] == "export" {
                    let list = paths(in: root, setups: true, shaderCaches: false)
                    let total = bytes(of: list, in: root)
                    let manifest = LauncherDataManifest(exported: Date(), mac: WineSetupArchive.macDescription(), appVersion: WineSetupArchive.appVersion,
                                                        wineVersion: "test", games: ["Test"], setups: [], drives: [], bytes: total,
                                                        entries: list.count + 1, shaderCaches: false)
                    try WineSetupArchive.export(root, manifest: manifest, manifestName: LauncherDataManifest.fileName, paths: list,
                                                to: file, progress: ArchiveProgress(total: total))
                    line = "data export ok entries=\(list.count) bytes=\(total)"
                } else {
                    let manifest = try WineSetupArchive.readManifest(file, as: LauncherDataManifest.self, named: LauncherDataManifest.fileName, what: "MGT Launcher data")
                    try? FileManager.default.removeItem(at: staging)
                    try WineSetupArchive.unpack(file, into: staging, manifestName: LauncherDataManifest.fileName, required: manifest.format >= 2 ? "Library/Profiles" : "Profiles",
                                                missing: "no library", progress: ArchiveProgress(total: Int64(manifest.entries) + 1))
                    try Data("ready\n".utf8).write(to: staging.appendingPathComponent(readyMarker))
                    line = "data import ok into \(staging.path)"
                }
            } catch {
                line = "data test failed: \(error.localizedDescription)"
            }
            print(line)
            fflush(stdout)
            exit(0)
        }
    }
    #endif
}
