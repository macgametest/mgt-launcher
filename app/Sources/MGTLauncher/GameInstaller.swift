import AppKit
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: A game that comes as an installer file

/// How MGT Launcher installs a game that its maker hands out as one installer file (no store), declared in the
/// game's profile ("installer"). File › Install <name>… runs the file silently inside a Wine setup of the game's own
/// and updates the game the same way.
struct ProfileInstaller: Codable, Equatable {
    /// What the installer file is called, with * for the part that changes ("setup_ksa_v*.exe"). Another name only warns.
    var fileNames: [String]
    /// The installer's options for an install without windows. {folder} is `folder`, {log} the installer's own log.
    var arguments: [String]
    /// Where the game goes inside the setup, as a Windows path.
    var folder: String
    /// The program that starts the game, inside `folder`. "*/" at its start: the folder named by a version number
    /// (the newest one that has the program), for a program that puts every update of itself into a new folder.
    var exe: String
    /// The game's name in Windows' list of installed programs: its version is read from there after an install.
    var registryName: String?
    /// The setup's default name.
    var setupName: String
    var setupType: WineSetupType
    var windowsVersion: WindowsVersion
    /// About how many files the installer writes (the progress of a first install).
    var files: Int?
    /// About how much room the installed game takes.
    var sizeGB: Double?
    /// For the cover when no game store has the program: its product id in Microsoft's public store list.
    var coverProduct: String?
    /// The last choice for the cover: a picture of our own in the app's Resources/CoverArt.
    var coverArt: String?
    /// Where the installer file comes from, as the window says it ("ksa.ahwoo.com") and its address.
    var sourceName: String?
    var source: String?
    /// Text edits made on the game's files after every install and update (Kitten Space Agency: the native Mac port's
    /// shader fixes): a folder of .edits files in the app's Resources, the folder they apply to inside the game's
    /// folder, and what the window calls them. The originals are kept in the setup's "MGT Original Files" and put back
    /// before an update's installer runs and by the window's button (proposal 2026-11-22-ksa-port-features).
    var edits: String?
    var editsTarget: String?
    var editsTitle: String?
    /// Files of the app's Resources written into the Windows user's folder when they are not there yet (a first
    /// install's settings; never overwritten).
    var firstInstallFiles: [ModFile]?
    /// Folders of the Mac's home copied into the Windows user's folder once, at the first install, before
    /// firstInstallFiles: for a setup that keeps its own Documents (`setupVariables`: MGT_OWN_DOCUMENTS=1). The Mac's
    /// files are only read; nothing in the setup is overwritten.
    var firstInstallCopies: [HomeFolderCopy]?
    /// The game version the profile's optional parts were built for, and what the window calls those parts.
    var featuresBuiltFor: String?
    var featuresTitle: String?
    /// Short labels for the installed game's status rows ("Port features", "Shader fixes").
    var featuresLabel: String?
    var editsLabel: String?
    /// A file of the app's Resources with "build=" (our own number for the optional parts, e.g. "MGT-KSA-v2") and
    /// "detail=" (what they come from, e.g. "port v5949.1"): shown next to the optional parts' row.
    var featuresVersionFile: String?
    /// The Wine the program's own setup runs on, a folder in Application Support/MGT Launcher: fixed, the game window's
    /// Wine (debug) choice does not move it (WineRuntimes.fixedRoot). When the app has a pack for that name, the
    /// install makes the Wine from the one Wine (ProgramWine); otherwise it must be there already.
    var wine: String?
    /// Variables for every Wine start in the program's own setup (WineSetup.variables): Battle.net's
    /// MGT_BATTLENET_WINE=1, which makes the one Wine do what Battle.net's own Wine did and puts its emulator first.
    var setupVariables: [String: String]?
    /// Only debug builds have the profile (a trial; GameLibrary.takeProfiles leaves it out of release builds).
    var debugOnly: Bool?
    /// The program updates itself (Ubisoft Connect): the window has no update panel.
    var selfUpdating: Bool?
    /// Shown as "Experimental" next to the name.
    var experimental: Bool?
    /// The installer runs .NET code of its own: Wine's .NET is on for it (launch.py --installer-dotnet). Off for every
    /// other installer.
    var dotNet: Bool?
    /// The kind of the installer's own log ("burn": WiX Burn): its steps are shown while it runs (launch.py
    /// --installer-log-kind). Unset: nothing is known of its steps.
    var logKind: String?
    /// The maker's terms (HTTPS), linked in the guided window when its silent install does not show them.
    var terms: String?
    /// The installer's own download address at its maker (HTTPS), and the hosts the download may end on.
    var download: String?
    var downloadHosts: [String]?
    /// The window's words for a program that is not a game: the line under the title before and after installing,
    /// the setup field's caption, and a hint under the fields.
    var intro: String?
    var installedIntro: String?
    var setupCaption: String?
    var hint: String?
    /// The guided install window and its Manage and Reinstall screens (GuidedInstall) instead of this one.
    var guided: GuidedInstallSpec?
    /// A store launcher (Rockstar Games Launcher): how the games it installs are found in its setup, and what its
    /// tab needs (StoreLaunchers). Nil for every other program.
    var launcherGames: LauncherGamesSpec?

    /// "MGT-KSA-v2 (port v5949.1)", from featuresVersionFile; nil without one.
    var featuresVersion: String? {
        guard let file = featuresVersionFile,
              let text = try? String(contentsOf: Paths.resources.appendingPathComponent(file), encoding: .utf8) else { return nil }
        var fields: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { fields[parts[0]] = parts[1] }
        }
        guard let build = fields["build"], !build.isEmpty else { return nil }
        if let detail = fields["detail"], !detail.isEmpty { return "\(build) (\(detail))" }
        return build
    }
}

struct HomeFolderCopy: Codable, Equatable {
    /// Inside the Mac's home folder ("Documents/My Games/Kitten Space Agency"), and the same place in the Windows user's folder.
    var folder: String
    /// Items of that folder that stay out (logs, the graphics driver's cache).
    var leaveOut: [String]?
}

/// What is installed in a game's own setup: <setup>/.mgt-game-install.json.
struct InstalledGameRecord: Codable, Equatable {
    var profile: String
    var version: String
    var installer: String
    var date: Date
    /// The version kept in "Previous Version" (Keep the current version as a backup), when there is one.
    var previousVersion: String?
    var previousDate: Date?
    /// The last run of the profile's edits: made, there already, no longer fitting, skipped.
    var editsMade: Int?
    var editsOk: Int?
    var editsWarned: Int?
    var editsSkipped: Int?
    /// Which set of edits was made (GameInstaller.editsSet). Nil: none, or made before this was recorded.
    var editsSet: String?
}

/// One game's install window: state and work. One per profile, kept while the app runs, so a closed window never
/// loses a running install.
@MainActor
final class GameInstaller: ObservableObject {
    static let windowID = "game-installer"

    /// The one capability check: the bundled profiles that declare an installer.
    static var profiles: [BundledProfile] { GameLibrary.shared.bundled.filter { $0.installer != nil } }

    /// What the menus call an installed program's window: it is managed there (update and reinstall are inside).
    static func installedWord(_ profile: BundledProfile) -> String { "Manage" }

    private static var models: [String: GameInstaller] = [:]
    static func model(for profileID: String) -> GameInstaller? {
        if let known = models[profileID] { return known }
        guard let profile = profiles.first(where: { $0.id == profileID }), let plan = profile.installer else { return nil }
        let model = GameInstaller(profile: profile, plan: plan)
        models[profileID] = model
        return model
    }

    /// The version of `game` its own installer put in (the setup's record), or nil.
    nonisolated static func installedVersion(of game: Game) -> String? {
        guard let setup = game.wineSetup, setup.reservedFor != nil else { return nil }
        let file = setup.url.appendingPathComponent(".mgt-game-install.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: file)).flatMap { try? decoder.decode(InstalledGameRecord.self, from: $0) }?.version
    }

    /// Before a start: the profile's setupSystemFiles into the game's own setup's system32, when missing or different.
    static func placeSetupFiles(for game: Game) {
        guard let files = GameLibrary.shared.profile(for: game)?.setupSystemFiles, !files.isEmpty,
              let setup = game.wineSetup, setup.reservedFor != nil else { return }
        let fm = FileManager.default
        let system32 = setup.url.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
        guard fm.fileExists(atPath: system32.path) else { return }
        for path in files {
            let source = Paths.resources.appendingPathComponent(path)
            let target = system32.appendingPathComponent(source.lastPathComponent)
            guard fm.fileExists(atPath: source.path), !fm.contentsEqual(atPath: source.path, andPath: target.path) else { continue }
            try? fm.removeItem(at: target)
            do {
                try fm.copyItem(at: source, to: target)
                Engine.shared.report("\(game.name): \(source.lastPathComponent) put into its Wine setup's system32")
            } catch {
                Engine.shared.report("\(game.name): \(source.lastPathComponent) not put into system32: \(error.localizedDescription)")
            }
        }
    }

    /// True when `game` may be offered `setup`: a setup made for one game's installer belongs to that game.
    static func setupAllowed(_ setup: WineSetup, for game: Game) -> Bool {
        guard let owner = setup.reservedFor else { return true }
        return owner == game.id || owner == game.basedOn || owner == game.startsThrough
    }

    enum Phase: Equatable { case idle, preparing, backingUp, installing, editing, restoring, done, failed(String) }

    let profile: BundledProfile
    let plan: ProfileInstaller

    @Published var file: URL?
    @Published var setupName: String
    @Published var parent: URL = WineSetupStore.defaultParent
    /// A store launcher's games folder (a Mac folder or disk), chosen before the install: it becomes a drive of the
    /// launcher's setup once the setup is there (StoreLaunchers). Nil: none; it can be chosen later on the tab.
    @Published var gamesFolder: URL?
    /// Update only: the current version is kept in "Previous Version" first. Off unless the user ticks it.
    @Published var keepPrevious = false
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var step = 0
    @Published private(set) var of = 0
    @Published private(set) var stepText = ""
    @Published private(set) var started = Date()
    @Published private(set) var record: InstalledGameRecord?
    @Published private(set) var hasPrevious = false
    /// The profile's edits are made now (their originals are kept)
    @Published private(set) var editsApplied = false
    /// A line under the buttons after Cancel or a restore.
    @Published private(set) var note: String?

    private var process: Process?
    private var cancelled = false
    /// The running or last piece of work began with the game installed.
    private var runIsUpdate = false
    private var reportedVersion = ""
    /// When the edits' button last finished its work: a second click right after it is not a new one.
    private var editsEnded = Date.distantPast
    /// The set of edits this copy of the app carries: SHA-256 over its .edits files, names and contents.
    private(set) lazy var editsSet: String? = plan.edits.flatMap {
        Self.editsSet(in: Paths.resources.appendingPathComponent($0, isDirectory: true))
    }

    private init(profile: BundledProfile, plan: ProfileInstaller) {
        self.profile = profile
        self.plan = plan
        setupName = plan.setupName
        refresh()
    }

    // MARK: Where things are

    /// The setup made for this game, when there is one.
    var setup: WineSetup? { WineSetupStore.shared.all().first { $0.reservedFor == profile.id } }

    private func macPath(_ windowsPath: String, in setup: WineSetup) -> URL {
        var rest = windowsPath
        if rest.count >= 2, rest[rest.index(after: rest.startIndex)] == ":" { rest = String(rest.dropFirst(2)) }
        let parts = rest.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init)
        return parts.reduce(setup.url.appendingPathComponent("drive_c", isDirectory: true)) { $0.appendingPathComponent($1) }
    }

    func gameFolder(_ setup: WineSetup) -> URL { macPath(plan.folder, in: setup) }
    func exeURL(_ setup: WineSetup) -> URL { Self.program(plan.exe, in: gameFolder(setup)) }
    /// A profile's `exe` in its folder. Without "*/" at its start nothing is read. With it, the program is found anew
    /// each time, because the launcher updates itself into a new folder named by its version (EA: "13.841.0.6354-
    /// 1796212999") and removes the old one:
    /// 1. the maker's own link, when the folder has one: `inside` read through Windows links (EA's "EA Desktop" link,
    ///    which its updater points at the version it made current). So a version that is only staged is never started.
    /// 2. else the newest folder named by a version, with or without a "-suffix"; of two equal versions the one whose
    ///    program is newer.
    /// With neither, the path names a file that is not there.
    nonisolated static func program(_ exe: String, in folder: URL) -> URL {
        guard exe.hasPrefix("*/") else { return folder.appendingPathComponent(exe) }
        let inside = String(exe.dropFirst(2)), fm = FileManager.default
        if let linked = WineLinks.resolve(inside, in: folder), fm.fileExists(atPath: linked.path) { return linked }
        func version(_ name: String) -> String { String(name.split(separator: "-", maxSplits: 1).first ?? "") }
        func date(_ name: String) -> Date {
            let path = folder.appendingPathComponent(name).appendingPathComponent(inside).path
            return ((try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
        }
        let newest = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.range(of: "^[0-9]+(\\.[0-9]+)*(-[0-9A-Za-z]+)?$", options: .regularExpression) != nil
                && fm.fileExists(atPath: folder.appendingPathComponent($0).appendingPathComponent(inside).path) }
            .max {
                switch version($0).compare(version($1), options: .numeric) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: return date($0) < date($1)
                }
            }
        return folder.appendingPathComponent(newest ?? "*").appendingPathComponent(inside)
    }
    /// The one kept earlier version: beside Windows' drive, so Windows programs never see it.
    func previousFolder(_ setup: WineSetup) -> URL {
        setup.url.appendingPathComponent("Previous Version", isDirectory: true)
            .appendingPathComponent(gameFolder(setup).lastPathComponent, isDirectory: true)
    }
    func recordFile(_ setup: WineSetup) -> URL { setup.url.appendingPathComponent(".mgt-game-install.json") }
    /// Where the originals of the files the edits change are kept: in the setup, outside Windows' drive.
    func originalsFolder(_ setup: WineSetup) -> URL { setup.url.appendingPathComponent("MGT Original Files", isDirectory: true) }
    var hasEdits: Bool { plan.edits != nil && plan.editsTarget != nil }
    /// The edits in the game are another set than the one this copy of the app carries.
    var editsOutdated: Bool { hasEdits && isInstalled && editsApplied && editsSet != nil && record?.editsSet != editsSet }

    nonisolated static func editsSet(in folder: URL) -> String? {
        guard let names = FileManager.default.enumerator(atPath: folder.path)?.compactMap({ $0 as? String })
            .filter({ $0.hasSuffix(".edits") }).sorted(), !names.isEmpty else { return nil }
        var hash = SHA256()
        for name in names {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
            hash.update(data: Data("\(name)\n\(data.count)\n".utf8))
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static let logName = "mgt-game-install.log"

    /// The game is installed: an install finished in its setup (the record is written only then) and its program is
    /// there. The program alone is not enough: the installer writes it within the first second of a first install.
    var isInstalled: Bool {
        guard let setup, record != nil else { return false }
        return FileManager.default.fileExists(atPath: exeURL(setup).path)
    }

    /// What the window is: the update window (with the backup option) or the install window. While work runs, and
    /// in the result shown after it, it stays what it was when the work began: a first install never turns into an
    /// "Update" halfway.
    var showsUpdate: Bool {
        switch phase {
        case .idle: return isInstalled
        default: return runIsUpdate
        }
    }

    var isRunning: Bool {
        switch phase {
        case .preparing, .backingUp, .installing, .editing, .restoring: return true
        default: return false
        }
    }

    /// The window opens: a result left from the last piece of work is cleared, so the window shows what is installed now.
    func windowOpened() {
        if phase == .done { phase = .idle }
        refresh()
    }

    /// Reads what is on disk again (window opened, work finished).
    func refresh() {
        let fm = FileManager.default
        if let setup {
            record = (try? Data(contentsOf: recordFile(setup))).flatMap {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return try? decoder.decode(InstalledGameRecord.self, from: $0)
            }
            hasPrevious = fm.fileExists(atPath: previousFolder(setup).path)
            editsApplied = fm.fileExists(atPath: originalsFolder(setup).path)
        } else {
            record = nil
            hasPrevious = false
            editsApplied = false
            if !isRunning, WineSetupStore.shared.nameTaken(setupName), setupName == plan.setupName {
                var n = 2
                while WineSetupStore.shared.nameTaken("\(plan.setupName) \(n)") { n += 1 }
                setupName = "\(plan.setupName) \(n)"
            }
        }
    }

    func write(_ record: InstalledGameRecord, to setup: WineSetup) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(record) { try? DataFolderPath.write(data, to: recordFile(setup)) }
        self.record = record
    }

    // MARK: The installer file

    /// "2026.11.16.5901" from "setup_ksa_v2026.11.16.5901.exe"; nil when the name holds no version.
    var fileVersion: String? { file.flatMap { Self.version(in: $0) } }
    nonisolated static func version(in file: URL) -> String? {
        let name = file.deletingPathExtension().lastPathComponent
        guard let range = name.range(of: #"\d+(\.\d+)+"#, options: .regularExpression) else { return nil }
        return String(name[range])
    }

    /// The chosen file against the installed version.
    enum FileAge { case newer, same, older, unknown }
    var fileAge: FileAge {
        guard let version = fileVersion, isInstalled, let current = record?.version, !current.isEmpty else { return .unknown }
        switch current.compare(version, options: .numeric) {
        case .orderedAscending: return .newer
        case .orderedSame: return .same
        case .orderedDescending: return .older
        }
    }

    /// A file whose name is not what this game's installer is called: said, never refused.
    var fileWarning: String? {
        guard let file else { return nil }
        let name = file.lastPathComponent
        let known = plan.fileNames.contains { NSPredicate(format: "SELF LIKE[c] %@", $0).evaluate(with: name) }
        if known { return nil }
        return "\(profile.name)'s installer is normally called \(plan.fileNames.joined(separator: " or ")). This file may be something else."
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        panel.message = "Choose \(profile.name)'s installer file."
        panel.allowedContentTypes = [UTType(filenameExtension: "exe")].compactMap { $0 }
        if panel.runModal() == .OK, let url = panel.url { use(url) }
    }

    func use(_ url: URL) {
        guard !isRunning, url.pathExtension.lowercased() == "exe" else { return }
        file = url
        note = nil
        if phase != .idle { phase = .idle }
    }

    // MARK: Download from the maker

    /// 0...1 while the profile's installer downloads (nil otherwise), and why the last download failed.
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var downloadError: String?
    private var downloadTask: URLSessionDownloadTask?
    private var downloadObservation: NSKeyValueObservation?

    /// The installer straight from its maker (`download`), into Application Support/MGT Launcher/Installers. HTTPS
    /// only, and only when every address on the way ends on one of `downloadHosts`.
    func download() {
        guard downloadProgress == nil, !isRunning, let address = plan.download, let url = URL(string: address),
              url.scheme == "https" else { return }
        let hosts = plan.downloadHosts ?? [url.host ?? ""]
        let allowed: @Sendable (URL?) -> Bool = { url in
            guard let url, url.scheme == "https", let host = url.host?.lowercased() else { return false }
            return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
        }
        downloadError = nil
        downloadProgress = 0
        let name = profile.name
        let task = URLSession.shared.downloadTask(with: url) { [weak self] temporary, response, error in
            let final = (response as? HTTPURLResponse)?.url ?? response?.url
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var result: Result<URL, Error>
            if let error {
                result = .failure(error)
            } else if !allowed(final) {
                result = .failure(NSError(domain: "MGT", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    "The download ended on \(final?.host ?? "an unknown address"), not on \(hosts.joined(separator: " or ")). Nothing was kept."]))
            } else if status != 200 || temporary == nil {
                result = .failure(NSError(domain: "MGT", code: 2, userInfo: [NSLocalizedDescriptionKey:
                    "The server answered \(status). Try again later, or download the installer in your browser."]))
            } else {
                let folder = Paths.launcherInstallers
                let file = folder.appendingPathComponent(final?.lastPathComponent.hasSuffix(".exe") == true
                                                         ? final!.lastPathComponent : "\(name) installer.exe")
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try? FileManager.default.removeItem(at: file)
                    try FileManager.default.moveItem(at: temporary!, to: file)
                    result = .success(file)
                } catch {
                    result = .failure(error)
                }
            }
            let outcome = result
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.downloadObservation = nil
                self.downloadTask = nil
                self.downloadProgress = nil
                switch outcome {
                case .success(let file):
                    Engine.shared.report("\(name): installer downloaded from \(final?.host ?? "its maker") to \(file.path)")
                    self.use(file)
                case .failure(let error):
                    if (error as NSError).code == NSURLErrorCancelled { return }
                    self.downloadError = error.localizedDescription
                    Engine.shared.report("\(name): the installer was not downloaded: \(error.localizedDescription)")
                }
            }
        }
        downloadObservation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let value = progress.fractionCompleted
            Task { @MainActor [weak self] in if self?.downloadProgress != nil { self?.downloadProgress = value } }
        }
        downloadTask = task
        Engine.shared.report("\(name): downloading the installer from \(url.host ?? address)")
        task.resume()
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        downloadObservation = nil
        downloadProgress = nil
    }

    func chooseParent() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose where the Wine setup's folder goes."
        if panel.runModal() == .OK, let url = panel.url { parent = url }
    }

    /// A store launcher's games folder, before the install (see gamesFolder).
    func chooseGamesFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "A folder or a whole disk for the games \(profile.name) installs."
        if let gamesFolder { panel.directoryURL = gamesFolder }
        if panel.runModal() == .OK, let url = panel.url { gamesFolder = url }
    }

    // MARK: Checks

    var trimmedName: String { setupName.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The Wine fixed for this program: the one its setup was made with, before the install the profile's. Nil for none.
    var fixedWine: String? {
        if let setup {
            // A store launcher's Wine of its own that this app no longer makes: the setup runs on the one Wine
            // (StoreLaunchers.setupChange moves its record at the launcher's next start).
            if let wine = setup.wine, plan.wine == nil, StoreLaunchers.leavesWine(wine) { return nil }
            return setup.wine
        }
        return plan.wine
    }

    /// The program's Wine is missing and this app can't make it.
    var wineProblem: String? {
        guard let wine = fixedWine, WineRuntimes.root(wine) == nil, WineRuntimes.pack(wine) == nil else { return nil }
        return "\(profile.name) runs on its own Wine, “\(wine)”, which is not in Application Support/MGT Launcher."
    }

    /// What is wrong with the setup, or with the name and place chosen for a new one.
    var setupProblem: String? {
        if let setup {
            if setup.isMissing { return "The drive with “\(setup.name)” is not connected." }
            if WineSetupArchiveJobs.shared.isExporting(setup.url) { return "“\(setup.name)” is being exported." }
            return nil
        }
        if trimmedName.isEmpty { return "Enter a name for the Wine setup." }
        if WineSetupStore.shared.nameTaken(trimmedName) {
            return "A Wine setup named “\(trimmedName)” already exists. Choose another name."
        }
        let folder = WineSetupStore.folder(named: trimmedName, in: parent)
        if FileManager.default.fileExists(atPath: folder.path) {
            return "A folder named “\(folder.lastPathComponent)” already exists there. Choose another name or location."
        }
        return nil
    }

    /// Why Install is off, or nil.
    var problem: String? {
        if let wineProblem { return wineProblem }
        guard let file else { return downloadProgress != nil ? "Downloading the installer…" : "Choose the installer file." }
        if !FileManager.default.fileExists(atPath: file.path) { return "The installer file is not there any more." }
        if let setupProblem { return setupProblem }
        if Engine.shared.isBusy { return "Wait until the running game or task has finished." }
        return keepProblem
    }

    /// No room for the backup the user asked for.
    var keepProblem: String? {
        guard isInstalled, keepPrevious, let setup, let size = plan.sizeGB,
              let free = WineSetupArchive.freeSpace(at: setup.url.deletingLastPathComponent()),
              free < Int64((size + 0.5) * 1_000_000_000) else { return nil }
        let text = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
        return "The backup needs about \(String(format: "%.1f", size)) GB and \(text) is free. Untick it, or make room."
    }

    /// Not enough room for the game, as far as the drive says.
    var spaceWarning: String? {
        guard !isInstalled, let size = plan.sizeGB else { return nil }
        let place = setup?.url.deletingLastPathComponent() ?? parent
        guard let free = WineSetupArchive.freeSpace(at: place) else { return nil }
        let needed = Int64((size + 1.5) * 1_000_000_000)
        guard free < needed else { return nil }
        let text = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
        return "The game needs about \(String(format: "%.1f", size)) GB and Windows about 1 GB. \(text) is free there."
    }

    // MARK: Install and update

    /// The program's own Wine first, when the app makes it, before anything else: a failure there leaves no setup.
    func start() {
        guard !isRunning, problem == nil, let file else { return }
        guard let wine = fixedWine, WineRuntimes.pack(wine) != nil else { return begin(file) }
        let engine = Engine.shared
        runIsUpdate = isInstalled
        cancelled = false
        note = nil
        started = Date()
        step = 0
        of = 0
        phase = .preparing
        stepText = "Preparing Wine"
        engine.taskTitle = "\(runIsUpdate ? "Updating" : "Installing") \(profile.name)"
        engine.status = "Preparing “\(wine)”…"
        WineRuntimes.prepareOwnWine(wine) { [weak self] problem in
            guard let self else { return }
            if let problem {
                // An installed program keeps running on the Wine it has; a new install needs the right one.
                guard self.setup != nil, WineRuntimes.root(wine) != nil else { return self.fail(problem) }
                engine.report("\(self.profile.name): its Wine was not updated: \(problem)")
            }
            self.begin(file)
        }
    }

    private func begin(_ file: URL) {
        let engine = Engine.shared
        let target: WineSetup
        if let existing = setup {
            target = existing
        } else {
            let folder = WineSetupStore.folder(named: trimmedName, in: parent)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                phase = .failed("The Wine setup's folder could not be made: \(error.localizedDescription)")
                return
            }
            target = WineSetup(name: trimmedName, folder: folder.path, type: plan.setupType,
                               windowsVersion: plan.windowsVersion, reservedFor: profile.id, wine: fixedWine,
                               variables: plan.setupVariables?.isEmpty == false ? plan.setupVariables : nil)
            WineSetupStore.shared.add(target)
        }
        cancelled = false
        reportedVersion = ""
        note = nil
        started = Date()
        step = 0
        of = 0
        let update = isInstalled
        runIsUpdate = update
        engine.taskTitle = "\(update ? "Updating" : "Installing") \(profile.name)"
        engine.report("\(update ? "Update" : "Install") \(profile.name): \(file.lastPathComponent) into “\(target.displayName)” (\(target.url.path))")
        if !SetupPreparation.exists(target.url) {
            prepare(target, file: file)
        } else if update && editsApplied {
            // The installer and the kept version get the game's own files, not the edited ones
            runEdits(target, restore: true) { [weak self] ok in
                guard let self else { return }
                if ok { self.backUp(target, file: file, update: update) }
                else { self.fail("The original files could not be put back before the update. Nothing was changed.") }
            }
        } else {
            backUp(target, file: file, update: update)
        }
    }

    /// Step 1, a new setup only: Windows is made in it.
    private func prepare(_ setup: WineSetup, file: URL) {
        let engine = Engine.shared
        phase = .preparing
        stepText = "Preparing Windows"
        engine.status = "Preparing “\(setup.displayName)”…"
        engine.runTask(["--check", "--prefix", setup.url.path, "--setup-type", setup.type.rawValue,
                        "--windows-version", setup.windowsVersion.rawValue], onLine: { [weak self] line in
            self?.take(line, label: "Preparing Windows")
        }) { [weak self] code in
            guard let self else { return }
            if code == 0 && SetupPreparation.exists(setup.url) {
                self.backUp(setup, file: file, update: false)
            } else {
                self.fail("Preparing Windows did not finish (exit \(code)). The log says why.")
            }
        }
    }

    /// Step 2, an update with "Keep the current version as a backup": the game's folder is copied aside first (on
    /// the Mac's own disk format the copy takes room only for files the update changes). One version is kept.
    private func backUp(_ setup: WineSetup, file: URL, update: Bool) {
        let folder = gameFolder(setup)
        let previous = previousFolder(setup)
        let keep = update && keepPrevious
        phase = keep ? .backingUp : .installing
        stepText = keep ? "Keeping the current version" : "Installing"
        step = 0
        of = 0
        let fallback = plan.files ?? 0
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var problem: String?
            if keep {
                do {
                    if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
                    try fm.createDirectory(at: previous.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: folder, to: previous)
                } catch {
                    problem = error.localizedDescription
                }
            }
            // An update writes about as many files as are there now; a first install, what the profile says.
            let count = update ? Self.fileCount(in: folder) : 0
            let expected = count > 50 ? count : fallback
            let failure = problem
            await MainActor.run {
                if let failure {
                    self.fail("The current version could not be kept: \(failure) Nothing was changed.")
                } else {
                    if keep { Engine.shared.report("\(self.profile.name): the current version is kept in \(previous.path)") }
                    self.install(setup, file: file, expectedFiles: expected, keptPrevious: keep)
                }
            }
        }
    }

    nonisolated static func fileCount(in folder: URL) -> Int {
        var count = 0
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return 0 }
        for case let item as URL in walker
        where (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { count += 1 }
        return count
    }

    /// Step 3: the installer runs without windows; its own log says how far it is.
    private func install(_ setup: WineSetup, file: URL, expectedFiles: Int, keptPrevious: Bool) {
        let engine = Engine.shared
        guard !cancelled else { return stopped(setup, keptPrevious: keptPrevious) }
        phase = .installing
        stepText = "Installing"
        step = 0
        of = expectedFiles
        engine.status = "Installing \(profile.name)…"
        let log = setup.url.appendingPathComponent("drive_c/\(Self.logName)")
        var arguments = ["--run-installer", file.path, "--prefix", setup.url.path, "--setup-type", setup.type.rawValue,
                         "--installer-log", log.path, "--installer-files", String(expectedFiles)]
        for argument in plan.arguments {
            let filled = argument.replacingOccurrences(of: "{folder}", with: plan.folder)
                .replacingOccurrences(of: "{log}", with: "C:\\\(Self.logName)")
            arguments.append("--installer-arg=\(filled)")
        }
        if let name = plan.registryName, !name.isEmpty { arguments += ["--installer-registry-name", name] }
        if plan.dotNet == true { arguments.append("--installer-dotnet") }
        if let kind = plan.logKind { arguments += ["--installer-log-kind", kind] }
        let before = record
        process = engine.runTask(arguments, onLine: { [weak self] line in
            self?.take(line, label: "Installing")
        }) { [weak self] code in
            guard let self else { return }
            self.process = nil
            InstallLogs.keepAfterInstall(setup: setup.url, title: self.profile.name)   // a copy in Logs/Installs
            if self.cancelled { return self.stopped(setup, keptPrevious: keptPrevious) }
            guard code == 0, FileManager.default.fileExists(atPath: self.exeURL(setup).path) else {
                let kept = keptPrevious ? " The version from before is kept: Restore Previous Version puts it back." : ""
                return self.fail("The installer did not finish (exit \(code)). The log says why.\(kept)")
            }
            let version = !self.reportedVersion.isEmpty ? self.reportedVersion : (self.fileVersion ?? "")
            var new = InstalledGameRecord(profile: self.profile.id, version: version, installer: file.lastPathComponent, date: Date())
            if keptPrevious {
                new.previousVersion = before?.version
                new.previousDate = before?.date
            } else if FileManager.default.fileExists(atPath: self.previousFolder(setup).path) {
                new.previousVersion = before?.previousVersion
                new.previousDate = before?.previousDate
            }
            self.write(new, to: setup)
            self.addToLibrary(setup)
            self.placeFirstInstallFiles(setup)
            engine.report("\(self.profile.name): installed\(version.isEmpty ? "" : " version \(version)") in “\(setup.displayName)”")
            let finish = { [weak self] in
                guard let self else { return }
                engine.taskTitle = nil
                engine.status = "\(self.profile.name)\(version.isEmpty ? "" : " \(version)") is installed."
                self.phase = .done
                self.keepPrevious = false   // asked again at every update
                self.refresh()
            }
            if self.hasEdits {
                self.runEdits(setup, restore: false) { _ in finish() }
            } else {
                finish()
            }
        }
        if process == nil { fail("The installer could not be started. The log says why.") }
    }

    /// "step <n> <of> <text>", "log …", "status …" and "version …" from the engine.
    private func take(_ line: String, label: String) {
        let engine = Engine.shared
        let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
        if parts.count == 4, parts[0] == "step", let done = Int(parts[1]), let total = Int(parts[2]) {
            step = done
            of = total
            stepText = parts[3] == "Installing" ? label : parts[3]
            engine.status = "\(profile.name): \(stepText)… \(WindowsSetupActions.percent(parts[1], parts[2]))"
        } else if line.hasPrefix("log ") {
            engine.report(String(line.dropFirst(4)))
        } else if line.hasPrefix("version ") {
            reportedVersion = String(line.dropFirst("version ".count)).trimmingCharacters(in: .whitespaces)
        }
    }

    private func fail(_ message: String) {
        Engine.shared.taskTitle = nil
        Engine.shared.status = "\(profile.name) was not installed."
        Engine.shared.report("\(profile.name): \(message)")
        process = nil
        phase = .failed(message)
        refresh()
    }

    /// Cancel while the installer runs: the engine stops the setup's programs.
    func cancel() {
        guard phase == .installing, !cancelled else { return }
        cancelled = true
        stepText = "Stopping"
        process?.terminate()
    }

    private func stopped(_ setup: WineSetup, keptPrevious: Bool) {
        Engine.shared.taskTitle = nil
        Engine.shared.status = "Installing \(profile.name) was stopped."
        Engine.shared.report("\(profile.name): the install was stopped; the game's files may be incomplete")
        process = nil
        phase = .idle
        note = "Stopped. The game's files may be incomplete: run the installer again"
            + (keptPrevious ? ", or put the version from before back with Restore Previous Version." : ".")
        refresh()
    }

    /// The game's tile: the profile's game, started from inside its own setup. Nothing else of it is reset.
    /// `mapGamesFolder`: false when the caller has made the games drive itself.
    func addToLibrary(_ setup: WineSetup, mapGamesFolder: Bool = true) {
        let library = GameLibrary.shared
        var game = library.game(profile.id) ?? profile.defaults
        game.exePath = exeURL(setup).path
        game.prefixChoice = .custom
        game.wineSetupID = setup.id
        library.save(game)
        library.setChecked(profile.id, true)
        if mapGamesFolder, let folder = gamesFolder, let letter = GamesDrive.clean(plan.launcherGames?.gamesDrive),
           StoreLaunchers.gamesFolder(of: game) == nil {
            StoreLaunchers.shared.setGamesFolder(folder, letter: letter, setup: setup, name: profile.name, change: .first)
        }
        // Its cover now, not at the library's next start (a removed game's cover went with it)
        if let added = library.game(profile.id) { Covers.shared.fetchIfMissing(added, library: library) }
    }

    // MARK: Previous version

    /// Swaps the installed version and the kept one: nothing is deleted, so the same button goes forward again.
    func restorePrevious() {
        guard !isRunning, !Engine.shared.isBusy, let setup, hasPrevious else { return }
        runIsUpdate = true
        let old = record?.previousVersion.flatMap { $0.isEmpty ? nil : $0 } ?? "the kept version"
        let answer = Alerts.show("Go back to \(old)?",
                                 "The installed version and the kept one change places. Saves and settings are not touched; "
                                    + "a save made by the newer version may not open in the older one.",
                                 buttons: ["Go Back", "Cancel"], style: .informational)
        guard answer == 0 else { return }
        goBack(setup)
    }

    private func goBack(_ setup: WineSetup) {
        if editsApplied {
            runEdits(setup, restore: true) { [weak self] ok in
                guard let self else { return }
                if ok { self.swapVersions(setup) }
                else { self.fail("The original files could not be put back. Nothing was changed.") }
            }
        } else {
            swapVersions(setup)
        }
    }

    private func swapVersions(_ setup: WineSetup) {
        let folder = gameFolder(setup)
        let previous = previousFolder(setup)
        let aside = previous.deletingLastPathComponent().appendingPathComponent(".swap-\(UUID().uuidString)", isDirectory: true)
        phase = .restoring
        stepText = "Putting the kept version back"
        step = 0
        of = 0
        started = Date()
        Engine.shared.taskTitle = "Restoring \(profile.name)"
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var problem: String?
            do {
                let hadCurrent = fm.fileExists(atPath: folder.path)
                if hadCurrent { try fm.moveItem(at: folder, to: aside) }
                do {
                    try fm.moveItem(at: previous, to: folder)
                } catch {
                    if hadCurrent { try? fm.moveItem(at: aside, to: folder) }
                    throw error
                }
                if hadCurrent { try fm.moveItem(at: aside, to: previous) }
            } catch {
                problem = error.localizedDescription
            }
            let failure = problem
            await MainActor.run {
                Engine.shared.taskTitle = nil
                if let failure {
                    self.fail("The kept version could not be put back: \(failure)")
                    return
                }
                if var record = self.record {
                    let (version, date) = (record.version, record.date)
                    record.version = record.previousVersion ?? ""
                    record.date = record.previousDate ?? Date()
                    record.previousVersion = version
                    record.previousDate = date
                    self.write(record, to: setup)
                }
                self.addToLibrary(setup)
                Engine.shared.report("\(self.profile.name): installed and kept version changed places")
                let finish = { [weak self] in
                    guard let self else { return }
                    Engine.shared.status = "\(self.profile.name): the kept version is back."
                    self.phase = .idle
                    self.note = "The kept version is installed again. The other one is kept in its place."
                    self.refresh()
                }
                if self.hasEdits { self.runEdits(setup, restore: false) { _ in finish() } } else { finish() }
            }
        }
    }

    // MARK: Edits of the game's files

    /// Makes the profile's edits (or, with `restore`, puts the originals back); `then(true)` when it worked.
    private func runEdits(_ setup: WineSetup, restore: Bool, then: @escaping (Bool) -> Void) {
        guard let edits = plan.edits, let target = plan.editsTarget else { return then(true) }
        let engine = Engine.shared
        let title = plan.editsTitle ?? "the edits"
        phase = .editing
        stepText = restore ? "Putting the original files back" : "Making \(title)"
        step = 0
        of = 0
        engine.taskTitle = engine.taskTitle ?? "\(profile.name): \(title)"
        var arguments = ["--edit-target", gameFolder(setup).appendingPathComponent(target).path,
                         "--edit-originals", originalsFolder(setup).path]
        arguments = (restore ? ["--restore-edits"] : ["--apply-edits", Paths.resources.appendingPathComponent(edits).path]) + arguments
        var counts: [Int] = []
        var warned: [String] = []
        engine.runTask(arguments, onLine: { [weak self] line in
            guard let self else { return }
            if line.hasPrefix("edits ") {
                counts = line.split(separator: " ").dropFirst().compactMap { Int($0) }
            } else if line.hasPrefix("edit WARN ") {
                warned.append(String(line.dropFirst("edit WARN ".count)))
            } else {
                self.take(line, label: self.stepText)
            }
        }) { [weak self] code in
            guard let self else { return }
            if restore {
                if code == 0, var record = self.record {
                    record.editsMade = nil; record.editsOk = nil; record.editsWarned = nil; record.editsSkipped = nil
                    record.editsSet = nil
                    self.write(record, to: setup)
                }
            } else if code == 0, counts.count == 4, var record = self.record {
                record.editsMade = counts[0]; record.editsOk = counts[1]; record.editsWarned = counts[2]; record.editsSkipped = counts[3]
                record.editsSet = self.editsSet
                self.write(record, to: setup)
                for line in warned { engine.report("\(self.profile.name): \(title): no longer fits: \(line)") }
            }
            if code != 0 { engine.report("\(self.profile.name): \(title) did not finish (exit \(code))") }
            self.refresh()
            then(code == 0)
        }
    }

    /// The window's button: the edits made, or the originals put back.
    func toggleEdits() {
        guard !isRunning, !Engine.shared.isBusy, let setup, isInstalled, hasEdits,
              Date().timeIntervalSince(editsEnded) > 1 else { return }
        let restore = editsApplied
        runIsUpdate = true
        started = Date()
        note = nil
        runEdits(setup, restore: restore) { [weak self] ok in
            guard let self else { return }
            Engine.shared.taskTitle = nil
            self.phase = .idle
            self.editsEnded = Date()
            let title = self.plan.editsTitle ?? "The edits"
            self.note = ok ? (restore ? "The game's original files are back. \(title.prefix(1).uppercased() + title.dropFirst()) are made again at the next install or update, or with the button."
                                      : nil)
                           : "That did not finish. The log says why."
        }
    }

    /// The app's own set of edits in place of the one in the game: the originals first, so nothing of the old set stays.
    func updateEdits() {
        guard !isRunning, !Engine.shared.isBusy, let setup, editsOutdated else { return }
        runIsUpdate = true
        started = Date()
        note = nil
        let end: (Bool) -> Void = { [weak self] ok in
            Engine.shared.taskTitle = nil
            self?.phase = .idle
            self?.editsEnded = Date()
            self?.note = ok ? nil : "That did not finish. The log says why."
        }
        runEdits(setup, restore: true) { [weak self] ok in
            guard ok, let self else { return end(false) }
            self.runEdits(setup, restore: false, then: end)
        }
    }

    // MARK: Steps of the guided window's update

    /// Forgets the result of the last piece of work.
    func clearResult() {
        guard !isRunning else { return }
        phase = .idle
        note = nil
    }

    /// The edits made, or the originals put back, as one step.
    func edit(restore: Bool) async -> Bool {
        guard let setup, hasEdits else { return true }
        let ok = await withCheckedContinuation { continuation in
            runEdits(setup, restore: restore) { continuation.resume(returning: $0) }
        }
        phase = .idle
        return ok
    }

    /// The installed version becomes the kept one. The new copy is complete before the one kept until now goes, and the
    /// record names it at once: Restore is right also when the update after it fails. Returns why it did not work.
    func keepCurrent() async -> String? {
        guard let setup else { return "The Wine setup is not there any more." }
        let folder = gameFolder(setup), previous = previousFolder(setup)
        let place = previous.deletingLastPathComponent()
        let new = place.appendingPathComponent(".new", isDirectory: true), old = place.appendingPathComponent(".old", isDirectory: true)
        let problem: String? = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: place, withIntermediateDirectories: true)
                // An interrupted run: the version it was about to replace is the kept one still.
                if fm.fileExists(atPath: old.path) {
                    if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: old) } else { try fm.moveItem(at: old, to: previous) }
                }
                if fm.fileExists(atPath: new.path) { try fm.removeItem(at: new) }
                do { try fm.copyItem(at: folder, to: new) } catch { try? fm.removeItem(at: new); throw error }
                let had = fm.fileExists(atPath: previous.path)
                if had { try fm.moveItem(at: previous, to: old) }
                do { try fm.moveItem(at: new, to: previous) } catch {
                    if had { try? fm.moveItem(at: old, to: previous) }
                    throw error
                }
                if had { try? fm.removeItem(at: old) }
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        if let problem { return "The installed version could not be kept: \(problem)" }
        if var record {
            record.previousVersion = record.version
            record.previousDate = record.date
            write(record, to: setup)
        }
        Engine.shared.report("\(profile.name): the installed version is kept in \(previous.path)")
        refresh()
        return nil
    }

    // MARK: What the windows say

    /// The edits' row.
    var editsLine: String {
        guard editsApplied else { return "Off: the game's own files" }
        if let w = record?.editsWarned, w > 0 { return "On, originals kept · \(w) no longer fit this version" }
        return "On, originals kept"
    }

    var previousLine: String {
        guard let version = record?.previousVersion, !version.isEmpty else { return "An earlier version" }
        let date = record?.previousDate.map { " · installed \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""
        return "\(version)\(date)"
    }

    /// The optional parts' warning when the game is newer than what they were made for.
    var featuresWarning: String? {
        guard let built = plan.featuresBuiltFor, let installed = record?.version, !installed.isEmpty,
              installed.compare(built, options: .numeric) == .orderedDescending else { return nil }
        return "\(plan.featuresTitle ?? "The optional parts") were made for version \(built). What no longer fits this version switches itself off when the game starts."
    }

    #if DEBUG
    /// Tests: Restore without its question.
    func goBackForTest() { if let setup, hasPrevious, !isRunning { runIsUpdate = true; goBack(setup) } }
    #endif

    /// The profile's first-install files, where they are not there yet (never overwritten).
    func placeFirstInstallFiles(_ setup: WineSetup) {
        let files = plan.firstInstallFiles ?? [], copies = plan.firstInstallCopies ?? []
        guard !files.isEmpty || !copies.isEmpty else { return }
        let fm = FileManager.default
        let userName = (try? String(contentsOf: setup.url.appendingPathComponent(".mgt-windows-user"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "mgt"
        let user = setup.url.appendingPathComponent("drive_c/users/\(userName.isEmpty ? "mgt" : userName)", isDirectory: true)
        for copy in copies { self.copyHomeFolder(copy, into: user) }
        for file in files {
            let source = Paths.resources.appendingPathComponent(file.source)
            let target = user.appendingPathComponent(file.target)
            guard fm.fileExists(atPath: source.path), !fm.fileExists(atPath: target.path) else { continue }
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: target)
                Engine.shared.report("\(profile.name): \(file.target) written (first install)")
            } catch {
                Engine.shared.report("\(profile.name): \(file.target) not written: \(error.localizedDescription)")
            }
        }
    }

    /// One firstInstallCopies folder, when it is on this Mac and not in the setup yet. Never through a link to the Mac's
    /// own folders: there the copy would be the original.
    private func copyHomeFolder(_ copy: HomeFolderCopy, into user: URL) {
        let fm = FileManager.default
        let source = fm.homeDirectoryForCurrentUser.appendingPathComponent(copy.folder, isDirectory: true)
        let target = user.appendingPathComponent(copy.folder, isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(atPath: source.path), !fm.fileExists(atPath: target.path) else { return }
        let place = target.deletingLastPathComponent()
        let own = user.resolvingSymlinksInPath().path + "/"
        do {
            // The nearest folder that is there already must be inside the setup, before anything is made.
            var there = place
            while !fm.fileExists(atPath: there.path) { there = there.deletingLastPathComponent() }
            guard (there.resolvingSymlinksInPath().path + "/").hasPrefix(own) else {
                Engine.shared.report("\(profile.name): \(copy.folder) not copied: this Wine setup uses the Mac's own folder")
                return
            }
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for item in items.sorted() where !(copy.leaveOut ?? []).contains(item) && !item.hasPrefix(".") {
                try fm.copyItem(at: source.appendingPathComponent(item), to: target.appendingPathComponent(item))
            }
            Engine.shared.report("\(profile.name): \(copy.folder) copied from this Mac (first install)")
        } catch {
            Engine.shared.report("\(profile.name): \(copy.folder) not copied: \(error.localizedDescription)")
        }
    }

    func showSetupInFinder() {
        guard let setup else { return }
        NSWorkspace.shared.activateFileViewerSelecting([setup.url])
    }
}

// MARK: The window

/// File › Install <name>…: the installer file, the game's own Wine setup (name and location, asked once), then one
/// progress bar. With the game installed it is the update window.
struct GameInstallerWindow: View {
    let profileID: String

    var body: some View {
        if let guided = GuidedInstall.model(for: profileID) {
            GuidedInstallContent(model: guided, installer: guided.installer)
        } else if let model = GameInstaller.model(for: profileID) {
            GameInstallerContent(model: model)
        } else {
            Text("This game is not known to this copy of MGT Launcher.")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).padding(30)
        }
    }
}

private struct GameInstallerContent: View {
    @ObservedObject var model: GameInstaller
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var setups = WineSetupStore.shared
    /// Drawn again when a store launcher's games folder changed.
    @ObservedObject private var storeLaunchers = StoreLaunchers.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @State private var targeted = false
    @State private var refused = false
    /// The installed game's "Update Game" panel
    @State private var updateOpen = false

    private var name: String { model.profile.name }
    private var installed: Bool { model.showsUpdate }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if installed {
                statusPanel
                if model.plan.selfUpdating != true { updatePanel }
            } else {
                fileField
                setupField
                if let hint = model.plan.hint {
                    Hint(StoreLaunchers.filled(hint, letter: StoreLaunchers.gamesDrive(model.plan.launcherGames, in: model.setup)))
                }
            }
            if let problem = model.wineProblem { Hint(problem, warning: true) }
            if model.isRunning { progress }
            if case .failed(let message) = model.phase {
                Hint(message, warning: true)
            }
            if model.phase == .done {
                Label("\(name)\(model.record.map { $0.version.isEmpty ? "" : " \($0.version)" } ?? "") is installed and in your library",
                      systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(Theme.ready)
            }
            if let note = model.note, !model.isRunning { Hint(note) }
            buttons
        }
        .padding(20)
        .frame(width: 560)
        .background(Theme.background)
        .navigationTitle(installed ? name : "Install \(name)")
        .onAppear { model.windowOpened(); if model.file != nil && installed { updateOpen = true } }
        .onChange(of: setups.setups) { _, _ in model.refresh() }
        .onChange(of: model.file) { _, new in if new != nil && installed { updateOpen = true } }
        // An installer file dropped anywhere on an installed game's window: the update panel opens with it
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard installed, !model.isRunning, let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in model.use(url); updateOpen = true }
            }
            return true
        }
    }

    // MARK: The installed game

    /// What is installed: version, Wine setup, graphics, the profile's optional parts and edits, a kept version.
    private var statusPanel: some View {
        let game = GameLibrary.shared.game(model.profile.id)
        return VStack(alignment: .leading, spacing: 9) {
            if let record = model.record, !record.version.isEmpty {
                row("Version", "\(record.version) · installed \(record.date.formatted(date: .abbreviated, time: .omitted))")
            }
            if let setup = model.setup {
                row("Wine setup", setup.displayName) {
                    Button { model.showSetupInFinder() } label: { Image(systemName: "folder") }
                        .buttonStyle(.borderless).foregroundStyle(Theme.textSecondary)
                        .help("Show the Wine setup in Finder: \(setup.url.path)")
                }
            }
            if let wine = model.fixedWine {
                row("Wine", "\(WineRuntimes.root(wine).map(WineRuntimes.title) ?? wine) · fixed")
            }
            if let game, let letter = StoreLaunchers.gamesDrive(of: game) {
                let folder = StoreLaunchers.gamesFolder(of: game)
                row("Games folder", folder.map { "drive \(letter): · \($0.path)" } ?? "not chosen") {
                    Button { StoreLaunchers.shared.chooseGamesFolder(for: game) } label: { Image(systemName: "folder.badge.gearshape") }
                        .buttonStyle(.borderless).foregroundStyle(Theme.textSecondary)
                        .help("Choose the folder or disk that is drive \(letter): in the launcher")
                }
            }
            if let game {
                row("Graphics", DriverStore.shared.title(for: game.resolvedDriver))
            }
            if let parts = model.profile.optionalParts, let game {
                row(model.plan.featuresLabel ?? parts.title,
                    (game.optionalPartsOff ? "Off (the game's settings, Advanced)" : "On")
                        + (model.plan.featuresVersion.map { " · \($0)" } ?? ""))
            }
            if let warning = model.featuresWarning { Hint(warning, warning: true) }
            if model.hasEdits {
                row(model.plan.editsLabel ?? "Edits", model.editsLine) {
                    Button(model.editsApplied ? "Undo" : "Make Them") { model.toggleEdits() }
                        .buttonStyle(QuietButtonStyle())
                        .disabled(model.isRunning || engine.isBusy)
                        .help(model.editsApplied ? "Puts the game's original files back; the next install or update makes the fixes again"
                                                 : "Makes the fixes again; the originals are kept")
                }
            }
            if model.hasPrevious {
                row("Kept version", model.previousLine) {
                    Button("Restore…") { model.restorePrevious() }.buttonStyle(QuietButtonStyle())
                        .disabled(model.isRunning || engine.isBusy)
                        .help("The installed version and the kept one change places")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
    }

    private func row(_ title: String, _ value: String) -> some View {
        row(title, value) { EmptyView() }
    }

    private func row<Trailing: View>(_ title: String, _ value: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                .frame(width: 120, alignment: .leading)
            Text(value).font(.system(size: 12)).foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            trailing()
        }
    }

    /// "Update Game": the installer file, the backup and the Update button, folded away until needed.
    private var updatePanel: some View {
        DisclosureGroup(isExpanded: $updateOpen) {
            VStack(alignment: .leading, spacing: 12) {
                fileField
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: $model.keepPrevious) {
                        Text("Keep the current version as a backup").font(.system(size: 12)).foregroundStyle(Theme.text)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(model.isRunning)
                    .help(keepLine)
                }
                HStack {
                    if !model.isRunning, let problem = model.problem, model.file != nil {
                        Text(problem).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    }
                    Spacer()
                    Button("Update") { model.start() }
                        .buttonStyle(EmberButtonStyle())
                        .disabled(model.isRunning || model.problem != nil)
                }
            }
            .padding(.top, 8)
        } label: {
            Text("Update Game").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation { updateOpen.toggle() } }
        }
        .tint(Theme.textSecondary)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(nsImage: AppIcon.current).resizable().frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(installed ? name : "Install \(name)")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                    if model.plan.experimental == true {
                        Text("Experimental").font(.system(size: 11)).foregroundStyle(Theme.ember)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().strokeBorder(Theme.ember.opacity(0.6), lineWidth: 1))
                    }
                }
                Text(status).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var status: String {
        guard installed else {
            return model.plan.intro ?? "MGT Launcher runs the game's installer by itself, inside a Wine setup of the game's own, and adds the game to your library."
        }
        return model.plan.installedIntro ?? "Installed in a Wine setup of its own. Drop a newer installer file here to update it."
    }

    private var fileField: some View {
        VStack(alignment: .leading, spacing: 4) {
            FieldCaption(title: "Installer file", format: model.plan.sourceName.map { "the Windows installer from \($0)" } ?? "the game's Windows installer")
            HStack(spacing: 8) {
                Image(systemName: "shippingbox").foregroundStyle(Theme.textSecondary)
                Text(model.file?.path ?? "Drop the file here, or choose it")
                    .font(.system(size: 12)).foregroundStyle(model.file == nil ? Theme.textSecondary : Theme.text)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Choose…") { model.choose() }.buttonStyle(QuietButtonStyle()).disabled(model.isRunning)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(targeted ? Theme.fillStrong : Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4])).foregroundStyle(targeted ? Theme.ember : Theme.fillStrong))
            .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                guard let provider = providers.first else { return false }
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in model.use(url) }
                }
                return true
            }
            if let version = model.fileVersion, model.file != nil {
                Hint(fileLine(version))
            }
            if let warning = model.fileWarning { Hint(warning, warning: true) }
            if let progress = model.downloadProgress {
                HStack(spacing: 8) {
                    ProgressView(value: progress).tint(Theme.ember)
                    Text("\(Int((progress * 100).rounded())) %").font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(Theme.textSecondary)
                    Button("Cancel") { model.cancelDownload() }.buttonStyle(QuietButtonStyle(small: true))
                }
            } else if model.file == nil, model.plan.download != nil, let label = model.plan.sourceName {
                HStack(spacing: 8) {
                    Button("Download from \(label)") { model.download() }.buttonStyle(QuietButtonStyle())
                        .disabled(model.isRunning)
                        .help("Downloads \(name)'s installer straight from \(label) into MGT Launcher's Installers folder")
                    if let source = model.plan.source, let url = URL(string: source) {
                        Button("Open the download page") { NSWorkspace.shared.open(url) }
                            .buttonStyle(.link).font(.system(size: 11))
                    }
                }
            }
            if let error = model.downloadError, model.file == nil { Hint(error, warning: true) }
            if model.file == nil, model.downloadProgress == nil, model.plan.download == nil,
               let source = model.plan.source, let url = URL(string: source), let label = model.plan.sourceName {
                HStack(spacing: 4) {
                    Text("Get the \(name) installer from").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    Button(label) { NSWorkspace.shared.open(url) }
                        .buttonStyle(.link).font(.system(size: 11))
                        .help("Opens \(label) in your browser")
                }
            }
        }
    }

    private func fileLine(_ version: String) -> String {
        guard installed, let current = model.record?.version, !current.isEmpty else { return "This file is version \(version)." }
        switch current.compare(version, options: .numeric) {
        case .orderedAscending: return "This file is version \(version): newer than the installed \(current)."
        case .orderedSame: return "This file is version \(version), the one installed: Update reinstalls it."
        case .orderedDescending: return "This file is version \(version): older than the installed \(current)."
        }
    }

    @ViewBuilder private var setupField: some View {
        if let setup = model.setup {
            VStack(alignment: .leading, spacing: 4) {
                FieldCaption(title: "Wine setup", format: model.plan.setupCaption ?? "this game's own; the game is installed inside it")
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(setup.displayName).font(.system(size: 12)).foregroundStyle(Theme.text)
                        Text(setup.url.path).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Button("Show in Finder") { model.showSetupInFinder() }.buttonStyle(QuietButtonStyle())
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                FieldCaption(title: "Wine setup name", format: model.plan.setupCaption ?? "this game's own setup; the game is installed inside it")
                TextField("", text: $model.setupName).textFieldStyle(.mgt).accessibilityLabel("Wine setup name")
                    .disabled(model.isRunning)
                    .onChange(of: model.setupName) { _, new in
                        let allowed = WineSetupStore.allowedName(new)
                        if allowed != new { model.setupName = allowed; refused = true }
                    }
                if refused {
                    Text("A name can't contain \\ / : * ? \" < > | or start with a dot.")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                FieldCaption(title: "Location", format: "a folder named after the setup is made here")
                HStack(spacing: 8) {
                    Text(model.parent.path).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose…") { model.chooseParent() }.buttonStyle(QuietButtonStyle()).disabled(model.isRunning)
                        .help("Choose another folder, for example on an external drive")
                }
                if let warning = model.spaceWarning { Hint(warning, warning: true) }
            }
            if let letter = StoreLaunchers.gamesDrive(model.plan.launcherGames, in: model.setup) {
                // A store launcher: where the games it installs go, as a drive of its setup.
                VStack(alignment: .leading, spacing: 4) {
                    FieldCaption(title: "Games folder", format: "a folder or a whole disk for the games; optional")
                    HStack(spacing: 8) {
                        Text(model.gamesFolder?.path ?? "Not chosen").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") { model.chooseGamesFolder() }.buttonStyle(QuietButtonStyle()).disabled(model.isRunning)
                    }
                    Hint(model.gamesFolder == nil
                         ? "The folder you choose becomes drive \(letter): in \(model.profile.name). You can also choose it later, on the launcher's tab."
                         : "This folder becomes drive \(letter): in \(model.profile.name). At your first game install there, choose \(letter): with Browse; the launcher remembers it.")
                }
                if let wine = model.fixedWine {
                    if WineRuntimes.pack(wine) != nil {
                        Hint("Wine: “\(wine)”, made from MGT Launcher's own Wine for \(name).")
                    } else if let root = WineRuntimes.root(wine) {
                        Hint("Wine: \(WineRuntimes.title(root)), fixed for \(name).")
                    }
                }
                Hint("Saves and settings go to the Mac's Documents folder, so they stay when the setup is removed.")
            }
        }
    }

    private var keepLine: String {
        model.hasPrevious
            ? "One version is kept: ticked, this update replaces the kept one with the version installed now (a full copy of the game\(model.plan.sizeGB.map { String(format: ", about %.1f GB", $0) } ?? ""))."
            : "One version is kept, inside the Wine setup: a full copy of the game\(model.plan.sizeGB.map { String(format: ", about %.1f GB", $0) } ?? ""), as the installer rewrites every file."
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.of > 0 {
                ProgressView(value: Double(min(model.step, model.of)), total: Double(model.of)).tint(Theme.ember)
            } else {
                ProgressView().progressViewStyle(.linear).tint(Theme.ember)
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(spacing: 6) {
                    Text(model.stepText + "…").lineLimit(1)
                    Spacer()
                    if model.of > 0 {
                        Text("\(Int((Double(min(model.step, model.of)) / Double(model.of) * 100).rounded())) %").monospacedDigit()
                    }
                    Text("\(WelcomeTime.clock(context.date.timeIntervalSince(model.started))) so far").monospacedDigit()
                }
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private var buttons: some View {
        HStack {
            Button("Log") { openWindow(id: "log") }.buttonStyle(QuietButtonStyle())
            if !installed, !model.isRunning, model.phase != .done, let problem = model.problem, model.file != nil {
                Text(problem).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(2)
            }
            Spacer()
            if model.phase == .installing {
                Button("Cancel") { model.cancel() }.buttonStyle(QuietButtonStyle())
            } else {
                Button("Close") { dismiss() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
                    .help(model.isRunning ? "The work goes on; the status bar shows it" : "")
            }
            if model.phase == .done || (installed && !model.isRunning), let game = GameLibrary.shared.game(model.profile.id) {
                // With the update panel open, Update is the window's main button: Play steps back
                if installed && updateOpen && model.phase != .done {
                    Button(StoreLaunchers.startWord(game)) { dismiss(); Launcher.shared.play(game, saved: true) }
                        .buttonStyle(QuietButtonStyle()).disabled(engine.isBusy)
                } else {
                    Button(StoreLaunchers.startWord(game)) {
                        dismiss()
                        Launcher.shared.play(game, saved: true)
                    }
                    .buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction).disabled(engine.isBusy)
                }
            } else if !installed {
                Button("Install") { model.start() }
                    .buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(model.isRunning || model.problem != nil)
            }
        }
    }
}
