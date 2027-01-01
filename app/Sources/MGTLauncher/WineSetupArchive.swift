import AppKit
import AppleArchive
import IOKit
import SwiftUI
import System
import UniformTypeIdentifiers

// MARK: Wine setup archives (.mgtwine)
//
// A Wine setup is exported as it is: every file of its folder, compressed with Apple Archive (LZFSE, all cores), in
// one .mgtwine file. The archive's first entry is ".mgt-setup.json" (WineSetupManifest), so an import can show what
// the archive holds before unpacking it. An import always makes a NEW custom setup with no games: nothing existing
// is replaced. Unpacking goes into a hidden temporary folder next to the target and is renamed into place at the end,
// and an entry that would land outside that folder (an absolute path, "..", or a path through a link the archive
// made) stops the import.

/// What a .mgtwine says about itself; shown before an import.
struct WineSetupManifest: Codable {
    static let fileName = ".mgt-setup.json"
    static let currentFormat = 1

    var format = WineSetupManifest.currentFormat
    var name: String
    var type: WineSetupType
    var windowsVersion: WindowsVersion
    var exported: Date
    /// "Mac mini (2024), Apple M4, macOS 26.1": the computer's own name is left out (archives get shared).
    var mac: String
    var appVersion: String
    /// The app's Wine when exported, e.g. "11.23 (MGT, 7ad05c9)".
    var wineVersion: String
    var installers: [String] = []
    var games: [String] = []
    /// Size of the unpacked files and number of entries (files, folders, links).
    var bytes: Int64
    var entries: Int
    var note: String?
    /// The setup's Windows user (WindowsUser): "mgt" for setups made since 2026-11-19, older ones their Mac user.
    var windowsUser: String? = nil
}

enum WineSetupArchiveError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// One export or import in progress: counters written from Apple Archive's worker threads, read by the window.
final class ArchiveProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var _done: Int64 = 0
    private var _cancelled = false
    let total: Int64

    init(total: Int64) { self.total = max(total, 1) }

    var done: Int64 { lock.lock(); defer { lock.unlock() }; return _done }
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
    func add(_ n: Int64) { lock.lock(); _done += n; lock.unlock() }
    func cancel() { lock.lock(); _cancelled = true; lock.unlock() }
}

enum WineSetupArchive {
    static let fileExtension = "mgtwine"
    static let contentType = UTType(exportedAs: "com.mgt.wine-setup", conformingTo: .data)
    /// Fields kept per entry: type, path, link target, data, mode, flags, times. No owner ids (the importing user
    /// owns the files) and no extended attributes (quarantine and Finder tags of this Mac).
    private static let keys = "TYP,PAT,LNK,DAT,MOD,FLG,MTM,BTM,CTM"

    // MARK: Facts about a setup and this Mac

    /// Every entry of a setup folder (links not followed) with the size of each regular file, relative paths.
    static func scan(_ folder: URL) -> (sizes: [String: Int64], bytes: Int64, entries: Int) {
        var sizes: [String: Int64] = [:]
        var bytes: Int64 = 0
        var entries = 1
        let base = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        guard let items = FileManager.default.enumerator(atPath: folder.path) else { return ([:], 0, 0) }
        while let relative = items.nextObject() as? String {
            entries += 1
            var info = stat()
            guard lstat(base + relative, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            sizes[relative] = Int64(info.st_size)
            bytes += Int64(info.st_size)
        }
        return (sizes, bytes, entries)
    }

    /// "Mac mini (2024), Apple M4, macOS 26.1".
    static func macDescription() -> String {
        var parts: [String] = []
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        if entry != 0 {
            if let data = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Data {
                let name = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
                if !name.isEmpty { parts.append(name) }
            }
            IOObjectRelease(entry)
        }
        var size = 0
        if sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 {
                parts.append(String(cString: buffer))
            }
        }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        parts.append("macOS \(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : ""))
        return parts.joined(separator: ", ")
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    /// The first number of a Wine version text ("11.23 (MGT, …)" -> [11, 23]) for comparing.
    static func wineNumber(_ text: String) -> [Int] {
        (text.split(separator: " ").first ?? "").split(separator: ".").compactMap { Int($0) }
    }

    /// True when the archive's Wine is newer than this app's.
    static func isNewerWine(_ archive: String, than app: String) -> Bool {
        let a = wineNumber(archive), b = wineNumber(app)
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a.lexicographicallyPrecedes(b) == false && a != b
    }

    static func freeSpace(at url: URL) -> Int64? {
        DiskSpace.free(at: url)
    }

    // MARK: Export

    /// Writes `folder` into `destination` (a hidden ".part" file first, renamed at the end). Runs on the caller's
    /// thread; Apple Archive uses all cores. Throws on failure or Cancel; a partial file is removed.
    static func export(_ folder: URL, manifest: WineSetupManifest, sizes: [String: Int64], to destination: URL,
                       progress: ArchiveProgress) throws {
        try export(folder, manifest: manifest, manifestName: WineSetupManifest.fileName, paths: nil, to: destination, progress: progress)
    }

    /// The same for any folder: `manifest` goes first as `manifestName`; `paths` (relative, parents before their
    /// contents) limits what is written, nil writes everything.
    static func export<M: Encodable>(_ folder: URL, manifest: M, manifestName: String, paths only: [String]?, to destination: URL,
                                     progress: ArchiveProgress) throws {
        let fm = FileManager.default
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).part")
        try? fm.removeItem(at: partial)
        var finished = false
        defer { if !finished { try? fm.removeItem(at: partial) } }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = try encoder.encode(manifest)

        guard let file = ArchiveByteStream.fileStream(path: FilePath(partial.path), mode: .writeOnly,
                                                      options: [.create, .truncate], permissions: [.ownerReadWrite]) else {
            throw WineSetupArchiveError.message("Could not create the archive file in “\(destination.deletingLastPathComponent().lastPathComponent)”.")
        }
        guard let compressed = ArchiveByteStream.compressionStream(using: .lzfse, writingTo: file) else {
            try? file.close()
            throw WineSetupArchiveError.message("Could not start compressing.")
        }
        guard let archive = ArchiveStream.encodeStream(writingTo: compressed) else {
            try? compressed.close(); try? file.close()
            throw WineSetupArchiveError.message("Could not start the archive.")
        }
        var closed = false
        func closeAll() throws {
            guard !closed else { return }
            closed = true
            try archive.close(); try compressed.close(); try file.close()
        }
        defer { try? closeAll() }

        // The manifest first, so an import can read it without unpacking everything.
        let header = ArchiveHeader()
        header.append(.uint(key: .init("TYP"), value: UInt64(ArchiveHeader.EntryType.regularFile.rawValue)))
        header.append(.string(key: .init("PAT"), value: manifestName))
        header.append(.uint(key: .init("MOD"), value: 0o644))
        header.append(.blob(key: .init("DAT"), size: UInt64(json.count)))
        try archive.writeHeader(header)
        try json.withUnsafeBytes { try archive.writeBlob(key: .init("DAT"), from: $0) }

        guard let keySet = ArchiveHeader.FieldKeySet(keys) else { throw WineSetupArchiveError.message("Archive fields.") }
        // Entry by entry (not writeDirectoryContents, which reports only while scanning): exact progress by bytes
        // read, and Cancel stops within one 4 MB chunk. Links are stored as links, never followed.
        let root = FilePath(folder.path)
        let paths = [""] + (only ?? (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []))
        var buffer = [UInt8](repeating: 0, count: 4 << 20)
        do {
            for relative in paths {
                if progress.cancelled { throw CancellationError() }
                guard let header = ArchiveHeader(keySet: keySet, directory: root, path: FilePath(relative), flags: []) else {
                    throw WineSetupArchiveError.message("Could not read “\(relative)” in the Wine setup.")
                }
                // The header helper fills type, path, link, mode and times; a regular file's data field is ours.
                var info = stat()
                let isFile = lstat(folder.path + "/" + relative, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
                let size = isFile ? UInt64(info.st_size) : 0
                if isFile { header.append(.blob(key: .init("DAT"), size: size)) }
                try archive.writeHeader(header)
                guard size > 0 else { continue }
                guard let handle = FileHandle(forReadingAtPath: folder.path + "/" + relative) else {
                    throw WineSetupArchiveError.message("Could not read “\(relative)” in the Wine setup.")
                }
                defer { try? handle.close() }
                var left = Int(size)
                while left > 0 {
                    if progress.cancelled { throw CancellationError() }
                    let want = min(left, buffer.count)
                    let got = buffer.withUnsafeMutableBytes { read(handle.fileDescriptor, $0.baseAddress, want) }
                    guard got > 0 else { throw WineSetupArchiveError.message("“\(relative)” changed while it was read.") }
                    try buffer.withUnsafeBytes { try archive.writeBlob(key: .init("DAT"), from: UnsafeRawBufferPointer(rebasing: $0[0..<got])) }
                    left -= got
                    progress.add(Int64(got))
                }
            }
        } catch let error as CancellationError {
            throw error
        } catch let error as WineSetupArchiveError {
            throw error
        } catch {
            throw WineSetupArchiveError.message("Could not write the archive: \(error.localizedDescription)")
        }
        if progress.cancelled { throw CancellationError() }
        try closeAll()
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: partial, to: destination)
        finished = true
    }

    // MARK: Import

    /// Reads only the first entry (the manifest). Fast even for a large archive.
    static func readManifest(_ url: URL) throws -> WineSetupManifest {
        try readManifest(url, as: WineSetupManifest.self, named: WineSetupManifest.fileName,
                         what: "a Wine setup archive")
    }

    static func readManifest<M: Decodable>(_ url: URL, as type: M.Type, named manifestName: String, what: String) throws -> M {
        let unreadable = WineSetupArchiveError.message("“\(url.lastPathComponent)” is not \(what) made by MGT Launcher, or it is damaged.")
        guard let file = ArchiveByteStream.fileStream(path: FilePath(url.path), mode: .readOnly, options: [], permissions: []),
              let decompressed = ArchiveByteStream.decompressionStream(readingFrom: file) else { throw unreadable }
        defer { try? decompressed.close(); try? file.close() }
        guard let archive = ArchiveStream.decodeStream(readingFrom: decompressed) else { throw unreadable }
        defer { try? archive.close() }
        guard let header = try? archive.readHeader(),
              case .string(_, let path)? = header.field(forKey: .init("PAT")), path == manifestName,
              case .blob(_, let size, _)? = header.field(forKey: .init("DAT")), size > 0, size < 1 << 20 else { throw unreadable }
        var data = Data(count: Int(size))
        try data.withUnsafeMutableBytes { try archive.readBlob(key: .init("DAT"), into: $0) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifest = try? decoder.decode(M.self, from: data) else { throw unreadable }
        return manifest
    }

    /// True when `relative` may be written inside `root`: no absolute path, no "..", no folder on the way that is a
    /// link (one the archive made, e.g. dosdevices/z: -> /), and not on top of an existing link.
    static func isSafe(_ relative: String, in root: String) -> Bool {
        if relative.isEmpty || relative == "." { return true }
        if relative.hasPrefix("/") { return false }
        let parts = relative.split(separator: "/", omittingEmptySubsequences: true)
        if parts.contains(where: { $0 == ".." }) { return false }
        var path = root
        for part in parts {
            path += "/" + part
            var info = stat()
            if lstat(path, &info) != 0 { return true }               // not there yet: nothing below can be a link
            if (info.st_mode & S_IFMT) == S_IFLNK { return false }   // a link on the way, or a link to be replaced
        }
        return true
    }

    /// Unpacks `archive` into `folder` (which must not exist): first into a hidden folder next to it, renamed at the
    /// end. The manifest is not kept in the setup. Throws on failure, an unsafe entry or Cancel; nothing is left.
    static func unpack(_ archive: URL, into folder: URL, progress: ArchiveProgress) throws {
        try unpack(archive, into: folder, manifestName: WineSetupManifest.fileName, required: "system.reg",
                   missing: "The archive holds no Wine setup (no registry was found).", progress: progress)
    }

    static func unpack(_ archive: URL, into folder: URL, manifestName: String, required: String, missing: String,
                       progress: ArchiveProgress) throws {
        let fm = FileManager.default
        let parent = folder.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let temp = parent.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        var finished = false
        defer { if !finished { try? fm.removeItem(at: temp) } }

        let damaged = WineSetupArchiveError.message("The archive could not be read. It may be damaged or incomplete.")
        guard let file = ArchiveByteStream.fileStream(path: FilePath(archive.path), mode: .readOnly, options: [], permissions: []),
              let decompressed = ArchiveByteStream.decompressionStream(readingFrom: file) else { throw damaged }
        defer { try? decompressed.close(); try? file.close() }
        guard let decoder = ArchiveStream.decodeStream(readingFrom: decompressed) else { throw damaged }
        defer { try? decoder.close() }

        let root = temp.path
        let unsafe = UnsafeFlag()
        guard let extractor = ArchiveStream.extractStream(extractingTo: FilePath(root), selectUsing: { message, path, _ in
            if progress.cancelled { return .cancel }
            switch message {
            case .extractBegin:
                if !isSafe(path.string, in: root) { unsafe.set(path.string); return .cancel }
            case .extractEnd:
                progress.add(1)
            default: break
            }
            return .ok
        }) else { throw damaged }
        do {
            _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extractor)
            try extractor.close()
        } catch {
            try? extractor.close()
            if let path = unsafe.path {
                throw WineSetupArchiveError.message("The archive was not imported: the entry “\(path)” points outside the Wine setup.")
            }
            if progress.cancelled { throw CancellationError() }
            throw WineSetupArchiveError.message("The archive could not be unpacked. It may be damaged or incomplete, or it holds files that would land outside the Wine setup.")
        }
        if let path = unsafe.path {
            throw WineSetupArchiveError.message("The archive was not imported: the entry “\(path)” points outside the Wine setup.")
        }
        if progress.cancelled { throw CancellationError() }
        guard fm.fileExists(atPath: temp.appendingPathComponent(required).path) else {
            throw WineSetupArchiveError.message(missing)
        }
        try? fm.removeItem(at: temp.appendingPathComponent(manifestName))
        try fm.moveItem(at: temp, to: folder)
        finished = true
    }
}

extension WineSetupArchive {
    /// A quit or crash during an import leaves its hidden ".import-…" folder in Wine Setups: removed at start.
    @MainActor static func removeLeftoverImports() {
        let parent = WineSetupStore.defaultParent
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names where name.hasPrefix(".import-") {
            try? FileManager.default.removeItem(at: parent.appendingPathComponent(name))
            Engine.shared.report("Wine setups: removed an unfinished import (\(name))")
        }
    }

    #if DEBUG
    /// Debug builds: MGT_ARCHIVE_TEST="export|<setup folder>|<file>" or "import|<file>|<new folder>" or
    /// "manifest|<file>" runs the engine without windows, prints one result line and quits.
    static func runTestIfRequested() {
        guard let spec = ProcessInfo.processInfo.environment["MGT_ARCHIVE_TEST"], !spec.isEmpty else { return }
        let parts = spec.components(separatedBy: "|")
        Thread.detachNewThread {
            var line: String
            let start = Date()
            do {
                switch parts.first {
                case "export":
                    let folder = URL(fileURLWithPath: parts[1]), out = URL(fileURLWithPath: parts[2])
                    let scan = scan(folder)
                    let manifest = WineSetupManifest(name: folder.lastPathComponent, type: .games64, windowsVersion: .win10,
                                                     exported: Date(), mac: macDescription(), appVersion: appVersion,
                                                     wineVersion: "11.22 (test)", games: ["Test Game"],
                                                     bytes: scan.bytes, entries: scan.entries, note: "self test")
                    let progress = ArchiveProgress(total: scan.bytes)
                    try export(folder, manifest: manifest, sizes: scan.sizes, to: out, progress: progress)
                    line = "export ok bytes=\(scan.bytes) entries=\(scan.entries) progress=\(progress.done)"
                case "import":
                    let manifest = try readManifest(URL(fileURLWithPath: parts[1]))
                    let progress = ArchiveProgress(total: Int64(manifest.entries) + 1)
                    try unpack(URL(fileURLWithPath: parts[1]), into: URL(fileURLWithPath: parts[2]), progress: progress)
                    line = "import ok entries=\(progress.done)/\(manifest.entries)"
                case "export-cancel":
                    // Cancels 0.3 s in; the destination and its hidden .part file must not exist afterwards.
                    let folder = URL(fileURLWithPath: parts[1]), out = URL(fileURLWithPath: parts[2])
                    let scan = scan(folder)
                    let manifest = WineSetupManifest(name: "x", type: .games64, windowsVersion: .win10, exported: Date(),
                                                     mac: "", appVersion: "", wineVersion: "", bytes: scan.bytes, entries: scan.entries)
                    let progress = ArchiveProgress(total: scan.bytes)
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { progress.cancel() }
                    do {
                        try export(folder, manifest: manifest, sizes: scan.sizes, to: out, progress: progress)
                        line = "export-cancel finished before the cancel"
                    } catch is CancellationError {
                        let part = out.deletingLastPathComponent().appendingPathComponent(".\(out.lastPathComponent).part")
                        let left = FileManager.default.fileExists(atPath: out.path) || FileManager.default.fileExists(atPath: part.path)
                        line = "export-cancel ok cancelled at \(progress.done) of \(scan.bytes), files left: \(left)"
                    }
                case "manifest":
                    let m = try readManifest(URL(fileURLWithPath: parts[1]))
                    line = "manifest ok name=\(m.name) mac=\(m.mac) app=\(m.appVersion) bytes=\(m.bytes) entries=\(m.entries) games=\(m.games)"
                default: line = "unknown test"
                }
            } catch { line = "FAILED: \(error.localizedDescription)" }
            print("MGT_ARCHIVE_TEST \(line) seconds=\(String(format: "%.1f", Date().timeIntervalSince(start)))")
            fflush(stdout)
            exit(0)
        }
    }
    #endif
}

private final class UnsafeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _path: String?
    var path: String? { lock.lock(); defer { lock.unlock() }; return _path }
    func set(_ p: String) { lock.lock(); if _path == nil { _path = p }; lock.unlock() }
}

// MARK: Jobs (what runs now), shared with menus and Play

/// Exports and imports in progress. A setup being exported can't be played, changed or removed.
@MainActor
final class WineSetupArchiveJobs: ObservableObject {
    static let shared = WineSetupArchiveJobs()
    /// Setup folders being exported (standardized paths).
    @Published private(set) var exporting: Set<String> = []
    @Published private(set) var running = 0

    nonisolated static func key(_ url: URL) -> String { url.standardizedFileURL.path }
    func isExporting(_ url: URL) -> Bool { exporting.contains(Self.key(url)) }
    func begin(exporting url: URL?) { running += 1; if let url { exporting.insert(Self.key(url)) } }
    func end(exporting url: URL?) { running = max(0, running - 1); if let url { exporting.remove(Self.key(url)) } }
}

// MARK: Export flow: save panel with the setup's facts, then a progress window

@MainActor
final class ExportPanelInfo: ObservableObject {
    @Published var bytes: Int64?
    @Published var free: Int64?
    @Published var note = ""
    let title: String
    let detail: String
    init(title: String, detail: String) { self.title = title; self.detail = detail }
}

private struct ExportPanelInfoView: View {
    @ObservedObject var info: ExportPanelInfo

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            row("Wine setup", "\(info.title) · \(info.detail)")
            if let bytes = info.bytes {
                // Measured: a fresh setup packs to about a fifth; games' own files (caches, saves) pack less.
                row("Size", "\(size(bytes)), archive about \(size(bytes / 5))–\(size(bytes * 3 / 5))")
            } else {
                row("Size", "Measuring…")
            }
            if let free = info.free { row("Free there", size(free)) }
            HStack(spacing: 8) {
                Text("Note").frame(width: 84, alignment: .leading).foregroundStyle(.secondary)
                TextField("Optional, shown at import", text: $info.note).textFieldStyle(.roundedBorder).frame(width: 300)
            }
            Label("The archive holds the setup's saves and any game sign-ins. Keep it private.", systemImage: "lock")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 20).padding(.vertical, 12)
        .frame(width: 520, alignment: .leading)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).frame(width: 84, alignment: .leading).foregroundStyle(.secondary)
            Text(value).lineLimit(1).truncationMode(.middle)
        }
    }
}

/// Watches the save panel's folder for the free-space line.
private final class ExportPanelDelegate: NSObject, NSOpenSavePanelDelegate {
    let info: ExportPanelInfo
    init(info: ExportPanelInfo) { self.info = info }
    func panel(_ sender: Any, didChangeToDirectoryURL url: URL?) {
        guard let url else { return }
        let free = WineSetupArchive.freeSpace(at: url)
        Task { @MainActor in self.info.free = free }
    }
}

@MainActor
enum WineSetupExport {
    /// Manage › Export…: `name` is what the menus call the setup, `games` the library games using it.
    static func start(folder: URL, name: String, type: WineSetupType, windowsVersion: WindowsVersion, games: [Game]) {
        let jobs = WineSetupArchiveJobs.shared
        if jobs.isExporting(folder) { return }
        if SeparateSetups.inUse(folder) {
            Alerts.show("This Wine setup is in use", "Quit the game or installer running in it first, so its files are complete in the archive.")
            return
        }
        let info = ExportPanelInfo(title: name, detail: "\(type.title) · \(windowsVersion.title)")
        let panel = NSSavePanel()
        panel.title = "Export Wine Setup"
        panel.prompt = "Export"
        panel.allowedContentTypes = [WineSetupArchive.contentType]
        panel.canCreateDirectories = true
        let date = Date().formatted(.iso8601.year().month().day())
        panel.nameFieldStringValue = "\(WineSetupStore.folderName(for: name)) \(date).\(WineSetupArchive.fileExtension)"
        if let last = UserDefaults.standard.string(forKey: "wineSetupExportFolder"),
           FileManager.default.fileExists(atPath: last) {
            panel.directoryURL = URL(fileURLWithPath: last, isDirectory: true)
        } else {
            panel.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        }
        let delegate = ExportPanelDelegate(info: info)
        panel.delegate = delegate
        let host = NSHostingView(rootView: ExportPanelInfoView(info: info))
        host.frame.size = host.fittingSize
        panel.accessoryView = host
        panel.isExtensionHidden = false
        info.free = panel.directoryURL.flatMap { WineSetupArchive.freeSpace(at: $0) }
        // The size is measured while the panel is open (speed first: the panel opens at once).
        Task.detached(priority: .userInitiated) {
            let bytes = WineSetupArchive.scan(folder).bytes
            await MainActor.run { info.bytes = bytes }
        }
        guard panel.runModal() == .OK, var destination = panel.url else { _ = delegate; return }
        _ = delegate
        if destination.pathExtension.lowercased() != WineSetupArchive.fileExtension {
            destination.appendPathExtension(WineSetupArchive.fileExtension)
        }
        UserDefaults.standard.set(destination.deletingLastPathComponent().path, forKey: "wineSetupExportFolder")
        if SeparateSetups.inUse(folder) {
            Alerts.show("This Wine setup is in use", "Quit the game or installer running in it first, so its files are complete in the archive.")
            return
        }
        let note = info.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = ArchiveJobModel(title: "Exporting “\(name)”", unit: .bytes)
        jobs.begin(exporting: folder)
        ArchiveJobWindow.show(model)
        let gameNames = games.map(\.name).sorted()
        let installers = SeparateSetups.installers(in: folder)
        let wine = Engine.shared.wineVersion
        Engine.shared.report("Wine setups: exporting “\(name)” (\(folder.path)) to \(destination.path)")
        Task.detached(priority: .userInitiated) {
            let scan = WineSetupArchive.scan(folder)
            let manifest = WineSetupManifest(name: name, type: type, windowsVersion: windowsVersion, exported: Date(),
                                             mac: WineSetupArchive.macDescription(), appVersion: WineSetupArchive.appVersion,
                                             wineVersion: wine, installers: installers, games: gameNames,
                                             bytes: scan.bytes, entries: scan.entries, note: note.isEmpty ? nil : note,
                                             windowsUser: WindowsUser.name(in: folder))
            let progress = ArchiveProgress(total: scan.bytes)
            await MainActor.run { model.attach(progress) }
            let result: Result<Void, Error> = Result {
                try WineSetupArchive.export(folder, manifest: manifest, sizes: scan.sizes, to: destination, progress: progress)
            }
            let archiveSize = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init)
            await MainActor.run {
                jobs.end(exporting: folder)
                switch result {
                case .success:
                    let size = ByteCountFormatter.string(fromByteCount: archiveSize ?? 0, countStyle: .file)
                    model.finish(.done(title: "Exported",
                                       detail: "\(destination.lastPathComponent) · \(size) · in “\(destination.deletingLastPathComponent().lastPathComponent)”",
                                       reveal: destination))
                    Engine.shared.report("Wine setups: exported “\(name)”, \(size)")
                case .failure(let error) where error is CancellationError:
                    model.finish(.cancelled)
                    Engine.shared.report("Wine setups: export of “\(name)” cancelled")
                case .failure(let error):
                    model.finish(.failed(error.localizedDescription))
                    Engine.shared.report("Wine setups: export of “\(name)” failed: \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: Import flow: choose a file, see what it holds, name it, unpack

@MainActor
enum WineSetupImport {
    /// The newest import window's model (debug snapshots press Import on it).
    static weak var lastModel: ImportModel?
    /// File › Import Wine Setup… and Settings' Import…: asks for the file.
    static func choose() {
        let panel = NSOpenPanel()
        panel.title = "Import Wine Setup"
        panel.prompt = "Open"
        panel.allowedContentTypes = [WineSetupArchive.contentType]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if let last = UserDefaults.standard.string(forKey: "wineSetupExportFolder") {
            panel.directoryURL = URL(fileURLWithPath: last, isDirectory: true)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    /// A .mgtwine opened from Finder, or chosen: reads its manifest and shows the import window.
    static func open(_ url: URL) {
        do {
            let manifest = try WineSetupArchive.readManifest(url)
            let model = ImportModel(url: url, manifest: manifest)
            lastModel = model
            ArchiveJobWindow.show(model.job, importModel: model)
        } catch {
            Alerts.show("Can't import “\(url.lastPathComponent)”", error.localizedDescription)
        }
    }
}

@MainActor
final class ImportModel: ObservableObject {
    let url: URL
    let manifest: WineSetupManifest
    let job: ArchiveJobModel
    @Published var name: String
    let archiveSize: Int64
    let free: Int64?

    init(url: URL, manifest: WineSetupManifest) {
        self.url = url
        self.manifest = manifest
        job = ArchiveJobModel(title: "Importing “\(manifest.name)”", unit: .entries)
        job.state = .preview
        // The archive's name, also when taken: the line under the field then says so (no automatic numbering).
        name = WineSetupStore.allowedName(manifest.name)
        archiveSize = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        free = WineSetupArchive.freeSpace(at: WineSetupStore.defaultParent)
    }

    var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var folder: URL { WineSetupStore.folder(named: trimmed, in: WineSetupStore.defaultParent) }

    /// Why Import can't start now, or nil.
    var problem: String? {
        if manifest.format > WineSetupManifest.currentFormat {
            return "This archive was made by a newer MGT Launcher. Update the app to import it."
        }
        if trimmed.isEmpty { return "Enter a name for the new Wine setup." }
        if WineSetupStore.shared.nameTaken(trimmed) { return "A Wine setup named “\(trimmed)” already exists. Choose another name." }
        if FileManager.default.fileExists(atPath: folder.path) {
            return "The folder “\(folder.lastPathComponent)” already exists in Wine Setups. Choose another name."
        }
        if let free, free < manifest.bytes + 1_000_000_000 {
            return "Not enough free space: it needs \(ByteCountFormatter.string(fromByteCount: manifest.bytes, countStyle: .file)) plus 1 GB to spare."
        }
        return nil
    }

    var warning: String? {
        WineSetupArchive.isNewerWine(manifest.wineVersion, than: Engine.shared.wineVersion)
            ? "Made with a newer Wine (\(manifest.wineVersion.split(separator: " ").first ?? "")) than this app's. Games may not start in it."
            : nil
    }

    func start() {
        guard problem == nil else { return }
        let name = trimmed, folder = folder, url = url, manifest = manifest
        let progress = ArchiveProgress(total: Int64(manifest.entries) + 1)   // + the manifest entry
        job.attach(progress)
        WineSetupArchiveJobs.shared.begin(exporting: nil)
        Engine.shared.report("Wine setups: importing \(url.path) as “\(name)” into \(folder.path)")
        let job = job
        Task.detached(priority: .userInitiated) {
            let result = Result { try WineSetupArchive.unpack(url, into: folder, progress: progress) }
            await MainActor.run {
                WineSetupArchiveJobs.shared.end(exporting: nil)
                switch result {
                case .success:
                    let setup = WineSetup(name: name, folder: folder.path, type: manifest.type, windowsVersion: manifest.windowsVersion)
                    WineSetupStore.shared.add(setup)
                    job.finish(.done(title: "Imported",
                                     detail: "“\(setup.displayName)” is ready. Choose it in a game's Wine setup menu.",
                                     reveal: nil))
                    Engine.shared.report("Wine setups: imported “\(setup.displayName)” (\(folder.path))")
                case .failure(let error) where error is CancellationError:
                    job.finish(.cancelled)
                    Engine.shared.report("Wine setups: import of \(url.lastPathComponent) cancelled")
                case .failure(let error):
                    job.finish(.failed(error.localizedDescription))
                    Engine.shared.report("Wine setups: import of \(url.lastPathComponent) failed: \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: The progress window (export and import)

@MainActor
final class ArchiveJobModel: ObservableObject {
    enum Unit { case bytes, entries }
    enum State: Equatable {
        case preview, running, cancelling, cancelled, failed(String)
        case done(title: String, detail: String, reveal: URL?)
    }
    let title: String
    let unit: Unit
    @Published var state: State = .running
    @Published var done: Int64 = 0
    @Published var total: Int64 = 0
    @Published var started = Date()
    private var progress: ArchiveProgress?
    private var timer: Timer?

    init(title: String, unit: Unit) { self.title = title; self.unit = unit }

    func attach(_ progress: ArchiveProgress) {
        self.progress = progress
        total = progress.total
        started = Date()
        state = .running
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.done = self?.progress?.done ?? 0 }
        }
    }

    func cancel() {
        guard state == .running else { return }
        progress?.cancel()
        state = .cancelling
    }

    func finish(_ state: State) {
        timer?.invalidate()
        timer = nil
        done = progress?.done ?? done
        self.state = state
    }

    var isActive: Bool { state == .running || state == .cancelling }

    var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }

    var progressText: String {
        let elapsed = Date().timeIntervalSince(started)
        var text: String
        switch unit {
        case .bytes:
            text = "\(ByteCountFormatter.string(fromByteCount: done, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
        case .entries:
            text = "\(done.formatted()) of \(total.formatted()) files"
        }
        if fraction > 0.03, elapsed > 2 {
            let left = Int(elapsed / fraction - elapsed)
            text += left < 60 ? " · about \(max(1, left)) s left" : " · about \(left / 60 + 1) min left"
        }
        return text
    }
}

private struct ArchiveJobView: View {
    @ObservedObject var job: ArchiveJobModel
    @ObservedObject var importModel: ImportModel
    let hasImport: Bool
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch job.state {
            case .preview where hasImport:
                ImportPreview(model: importModel, close: close)
            case .running, .cancelling, .preview:
                Text(job.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Text(job.state == .cancelling ? "Stopping…" : job.progressText)
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                ProgressView(value: job.fraction).progressViewStyle(.linear)
                Text(job.unit == .bytes ? "Games in this Wine setup can't start until it has finished."
                                        : "The new Wine setup is listed when it has finished.")
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                HStack { Spacer(); Button("Cancel") { job.cancel() }.buttonStyle(QuietButtonStyle()).disabled(job.state == .cancelling) }
            case .done(let title, let detail, let reveal):
                Label(title, systemImage: "checkmark.circle").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Text(detail).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    if let reveal {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([reveal]) }
                            .buttonStyle(QuietButtonStyle())
                    }
                    Button("Done") { close() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.defaultAction)
                }
            case .cancelled:
                Text("Cancelled").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Text(job.unit == .bytes ? "No archive was written." : "No Wine setup was added.")
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                HStack { Spacer(); Button("Close") { close() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.defaultAction) }
            case .failed(let message):
                Label("Didn't finish", systemImage: "exclamationmark.triangle").font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.warning)
                Text(message).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                HStack { Spacer(); Button("Close") { close() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.defaultAction) }
            }
        }
        .padding(20)
        .frame(width: 460, alignment: .leading)
        .background(Theme.background)
    }
}

private struct ImportPreview: View {
    @ObservedObject var model: ImportModel
    var close: () -> Void

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    var body: some View {
        let m = model.manifest
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "shippingbox").font(.system(size: 22)).foregroundStyle(Theme.textSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Import Wine Setup").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                    Text("\(model.url.lastPathComponent) · \(size(model.archiveSize))")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                row("Wine setup", "\(m.name) · \(m.type.title) · \(m.windowsVersion.title)")
                row("Exported", m.exported.formatted(date: .abbreviated, time: .shortened))
                row("From", m.mac)
                row("Made with", "MGT Launcher \(m.appVersion) · Wine \(m.wineVersion.split(separator: " ").first.map(String.init) ?? "?")")
                if let user = m.windowsUser {
                    row("Windows user", user == WindowsUser.fixed ? user : "\(user) · older setup, named after its Mac user")
                }
                if !m.installers.isEmpty { row("Installed", m.installers.joined(separator: ", ")) }
                row("Used by", m.games.isEmpty ? "No game" : "\(m.games.count) \(m.games.count == 1 ? "game" : "games"): " + m.games.prefix(4).joined(separator: ", ") + (m.games.count > 4 ? "…" : ""))
                row("Size", "\(size(m.bytes)) after import" + (model.free.map { " (\(size($0)) free)" } ?? ""))
                if let note = m.note { row("Note", note) }
            }
            .font(.system(size: 12))
            if let warning = model.warning {
                Label(warning, systemImage: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(Theme.warning)
            }
            HStack(spacing: 8) {
                Text("Name").font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize()
                TextField("Name of the new Wine setup", text: Binding(get: { model.name },
                                                                      set: { model.name = WineSetupStore.allowedName($0) }))
                    .textFieldStyle(.mgt)
            }
            Text(model.problem ?? "Imports as a new Wine setup with no games. Choose it in a game's Wine setup menu.")
                .font(.system(size: 11)).foregroundStyle(model.problem == nil ? Theme.textSecondary : Theme.warning)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { close() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Import") { model.start() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(model.problem != nil)
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(Theme.textSecondary)
            Text(value).foregroundStyle(Theme.text).lineLimit(2).truncationMode(.tail)
        }
    }
}

/// A small window per export or import; closing it while it runs asks to cancel.
@MainActor
final class ArchiveJobWindow: NSObject, NSWindowDelegate {
    private static var open: [ArchiveJobWindow] = []
    private let window: NSWindow
    private let job: ArchiveJobModel

    private init(job: ArchiveJobModel, importModel: ImportModel?) {
        self.job = job
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = importModel == nil ? "Export Wine Setup" : "Import Wine Setup"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let placeholder = importModel ?? ImportModel.placeholder
        let view = ArchiveJobView(job: job, importModel: placeholder, hasImport: importModel != nil) { [weak self] in
            self?.window.close()
        }
        window.contentViewController = NSHostingController(rootView: view.themed())
        WindowPlaces.center(window)
    }

    static func show(_ job: ArchiveJobModel, importModel: ImportModel? = nil) {
        let controller = ArchiveJobWindow(job: job, importModel: importModel)
        open.append(controller)
        controller.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard job.isActive else { return true }
        let answer = Alerts.show("Stop this \(job.unit == .bytes ? "export" : "import")?", "Nothing half-made is kept.",
                                 buttons: ["Stop", "Continue"])
        if answer == 0 { job.cancel() }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        Self.open.removeAll { $0 === self }
    }
}

extension ImportModel {
    /// Stands in for the import model in export windows (the view takes one either way).
    static var placeholder: ImportModel {
        ImportModel(url: URL(fileURLWithPath: "/"),
                    manifest: WineSetupManifest(name: "", type: .games64, windowsVersion: .win10, exported: Date(), mac: "",
                                                appVersion: "", wineVersion: "", bytes: 0, entries: 0))
    }
}
