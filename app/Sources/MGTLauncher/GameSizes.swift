import Foundation
import SwiftUI
import AppKit

/// The last known size of each game's folder, for the list's Size column and the game window. Speed
/// first: nothing reads a disk to show a size. A size comes from the store's own record (Epic: Legendary's
/// install_size; Amazon: nile's size; Xbox: the package file; GOG: Heroic's record of the same folder, if any), or from a
/// measurement the user asked for (↻, View › Measure All Sizes) or that follows an install, update or repair.
/// Measuring runs in the background at the lowest priority; Measure All waits while a game is running.
/// Saved in Application Support/MGT Launcher/Game sizes.json, keyed by folder path.
@MainActor
final class GameSizes: ObservableObject {
    static let shared = GameSizes()

    struct Entry: Codable, Equatable {
        var bytes: Int64
        var date: Date
        /// "measured", or the store whose record gave it ("Epic", "Amazon", "Xbox", "GOG").
        var source: String
    }

    @Published private(set) var entries: [String: Entry] = [:]
    @Published private(set) var measuring: Set<String> = []
    @Published private(set) var measuringAll = false
    private var storeFiguresRead = false

    private var url: URL { Paths.sizesFile("Game sizes.json") }

    init() {
        if let data = try? Data(contentsOf: url) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            // Keyed by folder, relative to the data folder when inside it (the data folder is movable).
            let saved = (try? decoder.decode([String: Entry].self, from: data)) ?? [:]
            entries = DataFolderPath.resolvedKeys(saved)
            // Keys saved before paths were relative: written once in the new form.
            if let first = entries.first, DataFolderPath.storedKeys(entries).keys.sorted() != saved.keys.sorted() { set(first.key, first.value) }
        }
    }

    /// The game's folder: its install folder when that holds the .exe, else the .exe's folder without the usual
    /// sub-folders games keep their .exe in (Binaries/Win64, Build/Final, x64 …). Names only, no disk access.
    /// For a game its launcher starts by a link: the install folder the launcher recorded, never the launcher's own.
    nonisolated static func folder(of game: Game) -> String? {
        if let folder = game.launcherGameFolder, !folder.isEmpty {
            return folder.count > 1 && folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        }
        guard !game.exePath.isEmpty else { return game.installFolder.flatMap { $0.isEmpty ? nil : $0 } }
        if let folder = game.installFolder, !folder.isEmpty, game.exePath.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/") {
            return folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        }
        let inner: Set<String> = ["binaries", "win32", "win64", "x64", "x86", "bin", "bin64", "build", "final", "retail",
                                  "shipping", "game", "program", "exe"]
        var folder = (game.exePath as NSString).deletingLastPathComponent
        while inner.contains(((folder as NSString).lastPathComponent).lowercased()), (folder as NSString).pathComponents.count > 4 {
            folder = (folder as NSString).deletingLastPathComponent
        }
        return folder
    }

    func entry(for game: Game) -> Entry? {
        readStoreFiguresOnce()
        return Self.folder(of: game).flatMap { entries[$0] }
    }

    func isMeasuring(_ game: Game) -> Bool { Self.folder(of: game).map(measuring.contains) ?? false }

    /// "33.3 GB"; nil when not known.
    func text(for game: Game) -> String? {
        entry(for: game).map { ByteCountFormatter.string(fromByteCount: $0.bytes, countStyle: .file) }
    }

    /// "Measured 3 days ago" / "From Epic's install record".
    func detail(for game: Game) -> String {
        guard let entry = entry(for: game) else { return "Not measured yet: ↻ measures it" }
        let age = RelativeDateTimeFormatter().localizedString(for: entry.date, relativeTo: Date())
        switch entry.source {
        case "measured": return "Measured \(age)"
        case "Xbox": return "Size of the Xbox package, read \(age)"
        default: return "From \(entry.source)'s install record, read \(age): ↻ measures the folder"
        }
    }

    /// Measures one game's folder in the background; the list keeps showing the old size until the new one is there.
    func measure(_ game: Game) {
        guard let folder = Self.folder(of: game), !measuring.contains(folder) else { return }
        measuring.insert(folder)
        Task.detached(priority: .background) {
            let exists = FileManager.default.fileExists(atPath: folder)
            let bytes = exists ? XboxSupport.folderSize(URL(fileURLWithPath: folder, isDirectory: true)) : 0
            await MainActor.run {
                let sizes = GameSizes.shared
                sizes.measuring.remove(folder)
                if exists { sizes.set(folder, Entry(bytes: bytes, date: Date(), source: "measured")) }
            }
        }
    }

    /// View › Measure All Sizes: one game after another, waiting while a game is running.
    func measureAll() {
        guard !measuringAll else { return }
        measuringAll = true
        let games = GameLibrary.shared.games.filter { Self.folder(of: $0) != nil }
        Task { @MainActor in
            for (index, game) in games.enumerated() {
                while Engine.shared.runningGameID != nil { try? await Task.sleep(for: .seconds(10)) }
                Engine.shared.status = "Measuring game sizes: \(index + 1) of \(games.count) (\(game.name))"
                measure(game)
                while isMeasuring(game) { try? await Task.sleep(for: .milliseconds(300)) }
            }
            Engine.shared.status = "Game sizes measured (\(games.count) games)."
            measuringAll = false
        }
    }

    private func set(_ folder: String, _ entry: Entry) {
        entries[folder] = entry
        let data = entries
        let target = url
        DispatchQueue.global(qos: .utility).async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            if let json = try? encoder.encode(DataFolderPath.storedKeys(data)) { try? DataFolderPath.write(json, to: target) }
        }
    }

    /// Store figures for folders that have no size yet, read once in the background (records on this Mac, and one
    /// file size per Xbox game), then merged; the list never waits for them.
    private func readStoreFiguresOnce() {
        guard !storeFiguresRead else { return }
        storeFiguresRead = true
        let xboxFolders = GameLibrary.shared.games.filter { $0.source == .xbox }.compactMap(Self.folder(of:))
        let legendary = Paths.legendaryConfig.appendingPathComponent("installed.json")
        let nile = Paths.nileConfig.appendingPathComponent("nile/installed.json")
        Task.detached(priority: .utility) {
            let found = Self.storeFigures(legendary: legendary, nile: nile, xboxFolders: xboxFolders)
            await MainActor.run {
                let sizes = GameSizes.shared
                var changed: String?
                for (folder, entry) in found where sizes.entries[folder] == nil {
                    sizes.entries[folder] = entry
                    changed = folder
                }
                if let changed, let entry = sizes.entries[changed] { sizes.set(changed, entry) }
            }
        }
    }

    nonisolated private static func storeFigures(legendary: URL, nile: URL, xboxFolders: [String]) -> [String: Entry] {
        var found: [String: Entry] = [:]
        func json(_ url: URL) -> Any? { (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) } }
        func plain(_ path: String) -> String { path.hasSuffix("/") ? String(path.dropLast()) : path }
        if let epic = json(legendary) as? [String: [String: Any]] {
            for item in epic.values {
                if let path = item["install_path"] as? String, let size = (item["install_size"] as? NSNumber)?.int64Value {
                    found[plain(path)] = Entry(bytes: size, date: Date(), source: "Epic")
                }
            }
        }
        if let amazon = json(nile) as? [[String: Any]] {
            for item in amazon {
                if let path = item["path"] as? String, let size = (item["size"] as? NSNumber)?.int64Value {
                    found[plain(path)] = Entry(bytes: size, date: Date(), source: "Amazon")
                }
            }
        }
        // GOG: Heroic's record of a folder it installed ("68.71 GiB"); read only.
        let heroic = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/heroic/gog_store/installed.json")
        if let object = json(heroic) as? [String: Any], let list = object["installed"] as? [[String: Any]] {
            for item in list {
                guard let path = item["install_path"] as? String, let text = item["install_size"] as? String else { continue }
                let parts = text.split(separator: " ")
                guard parts.count == 2, let number = Double(parts[0]) else { continue }
                let unit: Double = ["KiB": 1024, "MiB": 1_048_576, "GiB": 1_073_741_824, "TiB": 1_099_511_627_776][String(parts[1])] ?? 0
                if unit > 0 { found[plain(path)] = Entry(bytes: Int64(number * unit), date: Date(), source: "Heroic") }
            }
        }
        // Xbox: the game is one package file in its folder.
        for folder in xboxFolders {
            let package = URL(fileURLWithPath: folder).appendingPathComponent(".xodus-streaming.msixvc")
            if let size = (try? FileManager.default.attributesOfItem(atPath: package.path))?[.size] as? NSNumber {
                found[folder] = Entry(bytes: size.int64Value, date: Date(), source: "Xbox")
            }
        }
        return found
    }
}


/// The store's square mark (as in Settings › Accounts), or a folder tile for a game added from a folder.
struct StoreTile: View {
    var store: Store?
    var size: CGFloat = 22

    var body: some View {
        if let store {
            StoreIcon(store: store, size: size)
        } else {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(Theme.surfaceRaised)
                .frame(width: size, height: size)
                .overlay { Image(systemName: "folder.fill").font(.system(size: size * 0.5)).foregroundStyle(Theme.textSecondary) }
                .help("Added from a folder")
                .accessibilityLabel("Added from a folder")
        }
    }
}

/// "Games · Fallout-3": the drive and the game's folder (full path on hover); a click shows it in Finder.
struct GameLocationText: View {
    var game: Game
    var full = false
    /// Hovered from outside (the FILES block lights the folder when its caption is hovered too).
    var highlighted = false
    @State private var hovering = false

    /// Opens the game's folder in Finder; false when there is none or its drive is not connected.
    @MainActor @discardableResult static func showFolder(of game: Game) -> Bool {
        guard let folder = GameSizes.folder(of: game) else { return false }
        if let drive = MountedDrives.drive(of: folder), !MountedDrives.isMounted(drive) { return false }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder, isDirectory: true)])
        return true
    }

    var body: some View {
        if let folder = GameSizes.folder(of: game) {
            let drive = MountedDrives.drive(of: folder)
            let connected = drive == nil || MountedDrives.isMounted(drive!)
            let lit = connected && (hovering || highlighted)
            Button {
                Self.showFolder(of: game)
            } label: {
                Text(full ? folder : MountedDrives.short(folder))
                    .font(.system(size: 12))
                    .underline(lit)
                    .foregroundStyle(!connected ? Theme.warning : lit ? Theme.ember : Theme.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .pointerStyle(connected ? .link : nil)
            .help(connected ? "\(folder)\nClick to show it in Finder" : "\(folder)\n\(drive.map { ($0 as NSString).lastPathComponent } ?? "The drive") is not connected")
        } else {
            Text("—").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
        }
    }
}

/// For a store launcher's game: the program that is the game, as Analyze finds it (the launcher's record, or the
/// note made from the game's folder for a game its launcher starts by a link). Nothing for other games.
struct GameProgramText: View {
    var game: Game

    /// "GTA5.exe, started by PlayGTAV.exe"; nil when the game is not a store launcher's.
    @MainActor static func text(for game: Game) -> String? {
        guard game.startsThrough != nil else { return nil }
        let name = { (path: String) in (path as NSString).lastPathComponent }
        if game.startsByLauncherLink {
            let found = GameNotes.shared.note(for: game)?.facts.programs.map { name($0.path) } ?? []
            return found.isEmpty ? "not known yet" : found.joined(separator: ", ")
        }
        let started = game.exeURL?.lastPathComponent
        // Started by its launcher with the launcher's code (Battle.net): "D2R.exe, started by Battle.net (launch OSI)".
        if let code = game.launcherLaunchCode, !code.isEmpty, let launcher = StoreLaunchers.launcher(of: game),
           StoreLaunchers.spec(for: launcher)?.launchCodes != nil {
            let main = game.launcherProgram.map(name).flatMap { $0.isEmpty ? nil : $0 } ?? started ?? "not known yet"
            return "\(main), started by \(launcher.name) (launch \(code))"
        }
        guard let main = game.launcherProgram.map(name), !main.isEmpty else { return started ?? "not known yet" }
        guard let started, started.caseInsensitiveCompare(main) != .orderedSame else { return main }
        return "\(main), started by \(started)"
    }

    var body: some View {
        if let text = Self.text(for: game) {
            Text("Program: \(text)")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                .lineLimit(1).truncationMode(.middle)
                .help("The game's own program, as Analyze reads it")
        }
    }
}

/// The last known size with ↻ to measure it again (in the background).
struct GameSizeText: View {
    var game: Game
    @ObservedObject private var sizes = GameSizes.shared

    var body: some View {
        HStack(spacing: 5) {
            Text(sizes.text(for: game) ?? "—")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                .help(sizes.detail(for: game))
            if sizes.isMeasuring(game) {
                ProgressView().controlSize(.mini)
            } else if GameSizes.folder(of: game) != nil {
                Button { sizes.measure(game) } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 9, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary)
                .help("Measure \(game.name)'s folder now (in the background)")
            }
        }
    }
}

/// Mounted drives, refreshed at most every 5 seconds (no game folder is touched).
@MainActor
enum MountedDrives {
    private static var cached: Set<String> = []
    private static var read = Date.distantPast

    static func isMounted(_ drive: String) -> Bool {
        if Date().timeIntervalSince(read) > 5 {
            cached = Set((FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? []).map(\.path))
            read = Date()
        }
        return cached.contains(drive)
    }

    /// "/Volumes/Games" for a path on that drive; nil for the Mac's own disk.
    nonisolated static func drive(of path: String) -> String? { LibraryRecordVolume.volume(of: path) }

    nonisolated static func short(_ folder: String) -> String {
        let parts = folder.split(separator: "/").map(String.init)
        let name = parts.last ?? folder
        if parts.count > 1, parts[0] == "Volumes" { return parts.count > 2 ? "\(parts[1]) · \(name)" : parts[1] }
        return "This Mac · \(name)"
    }
}

/// The drive part of a path, usable from any thread.
enum LibraryRecordVolume {
    nonisolated static func volume(of path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return parts.count > 1 && parts[0] == "Volumes" ? "/Volumes/\(parts[1])" : nil
    }
}
