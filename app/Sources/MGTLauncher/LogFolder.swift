import AppKit
import Foundation

/// The one Logs folder (central logging): every log the app, its engine or a driver it starts writes goes here, a
/// folder per driver. By default `Application Support/MGT Launcher/Logs`; the user may choose another folder (Wine and
/// Storage › Logs), and then "MGT Logs" in it is used. The engine gets it as MGT_LOGS.
///
/// Speed: the folder in use is worked out once at app start and again before each game (one check that the chosen
/// folder is there), never by a disk read on each use. When the chosen folder's disk isn't connected, logs go to the
/// default folder meanwhile and the app log says so: a missing log place never stops a game.
enum LogFolder {
    static let folderName = "MGT Logs"
    /// In a chosen folder: says that it is MGT Launcher's.
    static let markerName = ".mgt-logs"
    static let settingKey = "logsFolder"

    static var defaultURL: URL { Paths.support.appendingPathComponent("Logs", isDirectory: true) }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var resolved: URL?

    /// The folder in use (not made here: the writers make it when they write).
    static var current: URL {
        lock.lock()
        defer { lock.unlock() }
        if let resolved { return resolved }
        let url = pick().url
        resolved = url
        return url
    }

    /// The folder the user chose, or nil for the default.
    static var chosen: URL? {
        #if DEBUG
        // A run on scratch data never uses the user's own folder.
        if ProcessInfo.processInfo.environment["MGT_SUPPORT_DIR"]?.isEmpty == false { return nil }
        #endif
        guard let saved = UserDefaults.standard.string(forKey: settingKey), !saved.isEmpty else { return nil }
        return URL(fileURLWithPath: DataFolderPath.resolved(saved), isDirectory: true)
    }

    static var usesDefault: Bool { chosen == nil }

    private static func pick() -> (url: URL, note: String?) {
        guard let chosen else { return (defaultURL, nil) }
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: chosen.path, isDirectory: &directory), directory.boolValue,
           FileManager.default.isWritableFile(atPath: chosen.path) {
            return (chosen, nil)
        }
        return (defaultURL, "Logs: the chosen folder isn't there or can't be written to (is its disk connected?): \(chosen.path). "
                + "Logs go to \(defaultURL.path) meanwhile.")
    }

    /// Works out the folder again (app start, before each game). Returns a note when the chosen folder can't be used
    /// and that is new.
    @discardableResult
    static func resolve() -> String? {
        let (url, note) = pick()
        lock.lock()
        let changed = resolved != url
        resolved = url
        lock.unlock()
        let first = !resolvedOnce
        resolvedOnce = true
        return changed || first ? note : nil
    }
    nonisolated(unsafe) private static var resolvedOnce = false

    /// Makes the folder in use when it is missing; on the caller's (background) thread.
    static func make(_ folder: URL? = nil) {
        try? FileManager.default.createDirectory(at: folder ?? current, withIntermediateDirectories: true)
    }

    /// Uses "MGT Logs" in `parent` from now on (nil: the default folder). Nothing is moved. Returns what is wrong.
    @MainActor
    static func change(to parent: URL?) -> String? {
        guard let parent else {
            UserDefaults.standard.removeObject(forKey: settingKey)
            resolve()
            Engine.shared.report("Logs: folder \(defaultURL.path) (default)")
            return nil
        }
        let picked = parent.resolvingSymlinksInPath()
        let folder = isLogsFolder(picked) ? picked : picked.appendingPathComponent(folderName, isDirectory: true)
        if folder.standardizedFileURL.path == defaultURL.standardizedFileURL.path { return change(to: nil) }
        if let problem = unsuitable(folder.deletingLastPathComponent()) { return problem }
        let fm = FileManager.default
        if !isLogsFolder(folder) {
            if let names = try? fm.contentsOfDirectory(atPath: folder.path), names.contains(where: { $0 != ".DS_Store" }) {
                return "There is already a folder of this name with other things in it:\n\(folder.path)"
            }
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("MGT Launcher's logs\n".utf8).write(to: folder.appendingPathComponent(markerName))
            } catch {
                return "The folder can't be made: \(error.localizedDescription)"
            }
        }
        UserDefaults.standard.set(DataFolderPath.stored(folder.path) as String, forKey: settingKey)
        resolve()
        Engine.shared.report("Logs: folder \(folder.path)")
        return nil
    }

    static func isLogsFolder(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(markerName).path)
    }

    /// A local disk that can be written to (Mac disks, exFAT and FAT32 flash drives), not a network disk (a lost
    /// share can hang every program that touches it, a game writing its log too), not in the cloud, not in an app.
    private static func unsuitable(_ parent: URL) -> String? {
        var info = statfs()
        guard statfs(parent.path, &info) == 0 else { return "The folder isn't there." }
        guard info.f_flags & UInt32(MNT_LOCAL) != 0 else {
            return "Choose a folder on a disk of this Mac or one connected to it. Network disks can stop games when the connection is lost."
        }
        guard info.f_flags & UInt32(MNT_RDONLY) == 0, FileManager.default.isWritableFile(atPath: parent.path) else {
            return "This folder can't be written to."
        }
        let path = parent.standardizedFileURL.path + "/"
        if path.contains("/Library/Mobile Documents/") || path.contains("/Library/CloudStorage/")
            || (try? parent.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true {
            return "Choose a folder that isn't kept in the cloud."
        }
        if path.contains(".app/") { return "Choose a folder outside apps." }
        return nil
    }

    /// A file name that works on every disk the folder may be on (exFAT and FAT32 too).
    static func safeName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "\\/:*?\"<>|").union(.controlCharacters)
        let cleaned = name.unicodeScalars.map { bad.contains($0) ? "-" : String($0) }.joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return cleaned.isEmpty ? "log" : cleaned
    }

    /// `name` in `folder`, numbered when taken.
    static func freeURL(in folder: URL, name: String, ext: String) -> URL {
        var url = folder.appendingPathComponent("\(name).\(ext)")
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(number).\(ext)")
            number += 1
        }
        return url
    }
}

// MARK: - Trim and Clean

/// The Logs folder's size, and Trim / Clean (by hand only: Wine and Storage › Logs shows them when the folder is over
/// "Keep logs up to"). Nothing here runs by itself. Counting reads file sizes from the folder listing only (about
/// 1 ms for 120 files on an internal disk); it, Trim and Clean run on one background queue at the lowest priority.
@MainActor
final class LogsState: ObservableObject {
    static let shared = LogsState()

    @Published private(set) var bytes: Int64?
    /// "Trimming…" or "Cleaning…" while one runs.
    @Published private(set) var busy: String?

    private static let queue = DispatchQueue(label: "mgt.logs", qos: .background)

    var limit: Int64 { Int64(LogLimits.totalBytes) }
    var isOver: Bool { (bytes ?? 0) > limit }

    func measure() {
        let folder = LogFolder.current
        Self.queue.async {
            let total = Self.items(in: folder).reduce(Self.appLogBytes(folder)) { $0 + $1.bytes }
            Task { @MainActor in
                self.bytes = total
                StorageUsage.shared.update(.logs, bytes: total)
            }
        }
    }

    /// Deletes the oldest logs until the folder is under the limit.
    func trim() { run("Trimming…", clean: false) }

    /// Deletes every log but the app's own, after a question.
    func clean() {
        let size = bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""
        let answer = Alerts.show("Delete all logs\(size.isEmpty ? "" : " (\(size))")?",
                                 "They can't be brought back. MGT Launcher's own log stays.", buttons: ["Delete", "Cancel"])
        guard answer == 0 else { return }
        run("Cleaning…", clean: true)
    }

    private func run(_ title: String, clean: Bool) {
        guard busy == nil else { return }
        busy = title
        let folder = LogFolder.current
        let limit = self.limit
        // A running game's logs are never deleted: nothing written since it started.
        let keepSince = Engine.shared.sessionStarted
        Self.queue.async {
            let before = Self.items(in: folder)
            var total = before.reduce(Self.appLogBytes(folder)) { $0 + $1.bytes }
            let newestSession = before.filter { $0.kind == "Sessions" }.max { $0.date < $1.date }?.url
            let newestTrace = before.filter { $0.kind == "Traces" }.max { $0.date < $1.date }?.url
            var freed: Int64 = 0
            for item in before.sorted(by: { $0.date < $1.date }) {
                if !clean && total <= limit { break }
                if let keepSince, item.date >= keepSince { continue }
                if !clean && (item.url == newestSession || item.url == newestTrace) { continue }
                if (try? FileManager.default.removeItem(at: item.url)) != nil {
                    // Mac files' companions on exFAT and FAT32 disks
                    let companion = item.url.deletingLastPathComponent().appendingPathComponent("._" + item.url.lastPathComponent)
                    try? FileManager.default.removeItem(at: companion)
                    total -= item.bytes
                    freed += item.bytes
                }
            }
            let left = total
            Task { @MainActor in
                self.busy = nil
                self.bytes = left
                StorageUsage.shared.update(.logs, bytes: left)
                Engine.shared.report("Logs: \(clean ? "cleaned" : "trimmed"), \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)) freed")
            }
        }
    }

    struct Item {
        var url: URL
        var kind: String
        var bytes: Int64
        var date: Date
    }

    /// Every log as one item: a file, or a whole folder (a trace, a driver's per-program folder), never part of one.
    /// `app.log` isn't an item (it keeps its own 10 MB); neither are the folder's own marker files.
    nonisolated static func items(in folder: URL) -> [Item] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .totalFileAllocatedSizeKey, .contentModificationDateKey]
        var result: [Item] = []
        func item(_ url: URL, kind: String) -> Item? {
            let name = url.lastPathComponent
            if name.hasPrefix(".") { return nil }   // .DS_Store, .last, the marker, the disks' ._ companions
            let values = try? url.resourceValues(forKeys: Set(keys))
            var date = values?.contentModificationDate ?? .distantPast
            var bytes = Int64(values?.totalFileAllocatedSize ?? 0)
            if values?.isDirectory == true {
                bytes = 0
                if let inside = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: nil) {
                    for case let file as URL in inside {
                        let v = try? file.resourceValues(forKeys: Set(keys))
                        bytes += Int64(v?.totalFileAllocatedSize ?? 0)
                        if let changed = v?.contentModificationDate, changed > date { date = changed }
                    }
                }
            }
            return Item(url: url, kind: kind, bytes: bytes, date: date)
        }
        for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? [] {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                for inside in (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys)) ?? [] {
                    if let found = item(inside, kind: url.lastPathComponent) { result.append(found) }
                }
            } else if url.lastPathComponent != "app.log", let found = item(url, kind: "") {
                result.append(found)
            }
        }
        return result
    }

    nonisolated static func appLogBytes(_ folder: URL) -> Int64 {
        Int64((try? folder.appendingPathComponent("app.log").resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
    }

    /// Changes the Logs folder (Wine and Storage › Logs › Change…). Nothing is moved.
    func changeFolder() {
        let old = LogFolder.current
        var buttons = ["Choose a Folder…", "Cancel"]
        if !LogFolder.usesDefault { buttons.insert("Use Default", at: 1) }
        let answer = Alerts.show("Change the Logs folder?",
                                 "New logs go to the new folder from now on. Nothing is moved or deleted; the old logs stay here:\n\(old.path)",
                                 buttons: buttons)
        guard buttons.indices.contains(answer), buttons[answer] != "Cancel" else { return }
        var parent: URL?
        if buttons[answer] != "Use Default" {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "Choose"
            panel.message = "MGT Launcher makes “\(LogFolder.folderName)” in the folder you choose."
            guard panel.runModal() == .OK, let url = panel.url else { return }
            parent = url
        }
        if let problem = LogFolder.change(to: parent) {
            Alerts.show("The Logs folder was not changed", problem)
            return
        }
        objectWillChange.send()
        measure()
    }
}

// MARK: - Logs from before, moved in once

/// The logs that were written outside the Logs folder before central logging are moved in once, a few seconds after
/// the first start of an app that has it, in the background: Mullion's (~/Library/Logs/Mullion), each Wine setup's
/// install log (drive_c/mgt-game-install.log) and a custom KosmicKrisp's (kk-compat.log next to it in Drivers). A
/// setup on a disk that isn't connected is done at a later start. WineMetalGL's (~/Library/Logs/WineMetalGL) came
/// later, so it has a mark of its own: an app that already moved the others moves it once too.
enum OutsideLogs {
    static let doneKey = "outsideLogsMoved"
    static let wineMetalGLKey = "outsideLogsMovedWineMetalGL"

    @MainActor
    static func moveOnce() {
        #if DEBUG
        // A run on scratch data (MGT_SUPPORT_DIR) or a snapshot never touches the user's own logs, nor the setting.
        let environment = ProcessInfo.processInfo.environment
        if environment["MGT_SUPPORT_DIR"]?.isEmpty == false || environment["MGT_SNAPSHOT"]?.isEmpty == false { return }
        #endif
        let others = !UserDefaults.standard.bool(forKey: doneKey)
        let wineMetalGL = !UserDefaults.standard.bool(forKey: wineMetalGLKey)
        if AutoRun.isActive || !(others || wineMetalGL) { return }
        let setups = [Paths.prefix, Paths.olderPrefix] + WineSetupStore.shared.setups.map(\.url)
        // a setup on a disk that isn't connected now: the move is done again at a later start
        let away = WineSetupStore.shared.setups.contains { $0.isMissing }
        let logs = LogFolder.current
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 8) {
            var moved = 0
            let fm = FileManager.default
            // Mullion's crash records and traces; WineMetalGL's logs
            if wineMetalGL { moved += moveDriverFolder("WineMetalGL", into: logs) }
            if others { moved += moveDriverFolder("Mullion", into: logs) }
            guard others else {
                let count = moved
                Task { @MainActor in
                    UserDefaults.standard.set(true, forKey: wineMetalGLKey)
                    if count > 0 { Engine.shared.report("Logs: \(count) older log file(s) moved into \(logs.path)") }
                    LogsState.shared.measure()
                }
                return
            }
            // Install logs in the setups
            for setup in setups {
                let source = setup.appendingPathComponent("drive_c/\(InstallLogs.fileName)")
                guard fm.fileExists(atPath: source.path) else { continue }
                let date = ((try? fm.attributesOfItem(atPath: source.path))?[.modificationDate] as? Date) ?? Date()
                if (try? InstallLogs.keep(source, setupName: setup.lastPathComponent, date: date, in: logs, move: true)) != nil {
                    moved += 1
                }
            }
            // A custom KosmicKrisp's log
            let drivers = Paths.support.appendingPathComponent("Drivers", isDirectory: true)
            for name in (try? fm.contentsOfDirectory(atPath: drivers.path)) ?? [] {
                guard let inside = fm.enumerator(at: drivers.appendingPathComponent(name), includingPropertiesForKeys: nil) else { continue }
                for case let url as URL in inside where url.lastPathComponent == "kk-compat.log" {
                    let target = logs.appendingPathComponent("KosmicKrisp", isDirectory: true)
                    try? fm.createDirectory(at: target, withIntermediateDirectories: true)
                    let file = LogFolder.freeURL(in: target, name: LogFolder.safeName("before \(name)"), ext: "log")
                    if (try? fm.moveItem(at: url, to: file)) != nil { moved += 1 }
                }
            }
            let count = moved
            Task { @MainActor in
                // Done unless a setup's disk was away (then again at a later start).
                if !away { UserDefaults.standard.set(true, forKey: doneKey) }
                UserDefaults.standard.set(true, forKey: wineMetalGLKey)
                if count > 0 { Engine.shared.report("Logs: \(count) older log file(s) moved into \(logs.path)") }
                LogsState.shared.measure()
            }
        }
    }

    /// Moves ~/Library/Logs/<name> into the Logs folder's <name> folder (a file whose name is taken gets a number) and
    /// removes the folder when it is empty. Returns how many files were moved. Runs off the main thread.
    nonisolated static func moveDriverFolder(_ name: String, into logs: URL) -> Int {
        let fm = FileManager.default
        let folder = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/\(name)", isDirectory: true)
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path), !names.isEmpty else { return 0 }
        let target = logs.appendingPathComponent(name, isDirectory: true)
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        var moved = 0
        for file in names where file != ".DS_Store" {
            let source = folder.appendingPathComponent(file)
            let ext = (file as NSString).pathExtension
            let base = ext.isEmpty ? file : (file as NSString).deletingPathExtension
            var url = target.appendingPathComponent(file)
            var number = 2
            while fm.fileExists(atPath: url.path) {
                url = target.appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
                number += 1
            }
            if (try? fm.moveItem(at: source, to: url)) != nil { moved += 1 }
        }
        if (try? fm.contentsOfDirectory(atPath: folder.path))?.allSatisfy({ $0 == ".DS_Store" }) == true {
            try? fm.removeItem(at: folder)
        }
        return moved
    }
}

/// Install logs: the installer writes C:\mgt-game-install.log in the setup (the engine follows it for the progress);
/// after each install it is copied to Logs/Installs/<date> <game>.log.
enum InstallLogs {
    /// GameInstaller.logName, for background threads.
    static let fileName = "mgt-game-install.log"

    @discardableResult
    static func keep(_ source: URL, setupName: String, date: Date = Date(), in logs: URL = LogFolder.current,
                     move: Bool = false) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let folder = logs.appendingPathComponent("Installs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = LogFolder.freeURL(in: folder, name: LogFolder.safeName("\(formatter.string(from: date)) \(setupName)"), ext: "log")
        if move { try FileManager.default.moveItem(at: source, to: url) } else { try FileManager.default.copyItem(at: source, to: url) }
        return url
    }

    /// After an install (finished, stopped or failed): the copy is made in the background.
    static func keepAfterInstall(setup: URL, title: String) {
        let source = setup.appendingPathComponent("drive_c/\(InstallLogs.fileName)")
        DispatchQueue.global(qos: .background).async {
            guard FileManager.default.fileExists(atPath: source.path) else { return }
            _ = try? keep(source, setupName: title)
        }
        Task { @MainActor in StorageUsage.shared.measureSetups([setup]) }   // the install changed its size
    }
}
