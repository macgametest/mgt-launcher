import AppKit
import CryptoKit
import SwiftUI

// MARK: What a profile says

/// A profile's installer with this block ("guided") gets the guided window: three short pages, a progress list that
/// names its steps, a success page, and Manage and Reinstall once it is installed. Every other profile keeps
/// GameInstaller's own window. Nothing here knows a program: what differs is in the profile. A store launcher
/// (`launcherGames`) has a games folder and a tab and updates itself. A game has neither: its window installs newer and
/// older files, can keep the installed version, and makes the profile's edits.
struct GuidedInstallSpec: Codable, Equatable {
    /// The short name for the Start button and for the maker's own window ("Start <startName>").
    var startName: String
    /// The success page's line under "The first start may take longer".
    var firstStart: String
    /// The installer opens its own window and waits for the user, and what to do there.
    var needsUser: Bool?
    var needsUserHint: String?
    /// File names of the launcher's background programs outside its own folders (Battle.net's "agent.exe"): they don't
    /// keep the copy of the launcher that its installer started open (watchInstaller).
    var backgroundPrograms: [String]?
    /// False: the launcher is not started when the install is done. For an installer that starts it without asking.
    var startWhenDone: Bool?
    /// Programs the maker's installer starts at its end when the user leaves its "run" box ticked, each as "<its
    /// folder>\\<file>.exe". Started there they lack the launcher's settings: the window ends that session once the
    /// installer is gone, and starts the launcher its normal way when the install is done (watchInstaller).
    var startedByInstaller: [String]?
}

// MARK: The saved installer

/// What a downloaded installer was when it arrived: <Installers>/<file>.mgt.json beside the file. A file is offered
/// again only when this fits its name and size, and used only when its SHA-256 fits too.
struct SavedInstaller: Codable, Equatable {
    var profile: String
    var file: String
    var host: String
    var date: Date
    var size: Int64
    var sha256: String

    static var folder: URL { Paths.launcherInstallers }
    static func record(for file: URL) -> URL { file.appendingPathExtension("mgt.json") }
    var url: URL { Self.folder.appendingPathComponent(file) }

    /// The profile's newest kept installer whose file is there with the recorded size. Reads no file's contents.
    static func find(_ profile: String) -> SavedInstaller? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".mgt.json") }.compactMap { name -> SavedInstaller? in
            let record = folder.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: record),
                  let saved = try? JSONDecoder.iso.decode(SavedInstaller.self, from: data),
                  saved.profile == profile, name == saved.file + ".mgt.json",
                  let values = try? FileManager.default.attributesOfItem(atPath: saved.url.path),
                  values[.type] as? FileAttributeType == .typeRegular,
                  (values[.size] as? NSNumber)?.int64Value == saved.size else { return nil }
            return saved
        }.max { $0.date < $1.date }
    }

    /// Puts a finished download in its place, with its record. Call it off the main thread.
    static func keep(_ temporary: URL, as name: String, profile: String, host: String) throws -> SavedInstaller {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let values = try fm.attributesOfItem(atPath: temporary.path)
        guard let sum = ProgramWine.sha256(temporary), let size = (values[.size] as? NSNumber)?.int64Value else {
            throw CocoaError(.fileReadUnknown)
        }
        let saved = SavedInstaller(profile: profile, file: name, host: host, date: Date(), size: size, sha256: sum)
        let record = record(for: saved.url)
        // Into the folder first (the download may be on another disk), then over the file kept from before, which
        // stays until the new one is complete.
        let part = folder.appendingPathComponent(".part-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: part) }
        try fm.moveItem(at: temporary, to: part)
        try? fm.removeItem(at: record)
        guard rename(part.path, saved.url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try DataFolderPath.write(JSONEncoder.pretty.encode(saved), to: record)
        return saved
    }
}

// MARK: The run

/// One program's guided install: its pages and its work. One per profile, kept while the app runs, so a closed window
/// never loses a running install. The setup, the record and the library entry are GameInstaller's.
@MainActor
final class GuidedInstall: ObservableObject {
    private static var models: [String: GuidedInstall] = [:]

    /// The profile's guided install; nil for a profile without the block.
    static func model(for profileID: String) -> GuidedInstall? {
        if let known = models[profileID] { return known }
        guard let installer = GameInstaller.model(for: profileID), let spec = installer.plan.guided else { return nil }
        let model = GuidedInstall(installer: installer, spec: spec)
        models[profileID] = model
        return model
    }

    enum Page: Equatable { case installer, setup, games, manage, reinstall }
    enum Phase: Equatable { case form, running, failed, stopped, done }
    enum Source: Equatable { case saved, download, file }
    enum Kind: String { case download, check, wine, windows, originals, backup, install, edits, drive, tab }
    enum State: Equatable { case waiting, running, done, failed, stopped }

    struct Step: Identifiable, Equatable {
        let kind: Kind
        var title: String
        var state: State = .waiting
        /// A line under the step, and how far it is (0...1) where that is known.
        var detail: String?
        var fraction: Double?
        /// The installer's own step, where its log tells it ("Installing", 4 of 5), and when the installer began.
        var part: Part?
        var began: Date?
        var id: String { kind.rawValue }

        struct Part: Equatable { var name: String; var number: Int; var of: Int }
    }

    /// What a run does, and its words.
    enum Work {
        case install, reinstall, update, older
        /// The main button, the window's title and the first step.
        var button: String { self == .older ? "Install Older" : verb }
        var verb: String { self == .reinstall ? "Reinstall" : self == .update ? "Update" : "Install" }
        var doing: String { self == .reinstall ? "Reinstalling" : self == .update ? "Updating" : "Installing" }
        var done: String { self == .reinstall ? "reinstalled" : self == .update ? "updated" : "installed" }
    }

    struct Warning: Equatable { var title: String; var text: String }

    private enum Outcome { case ok, warning(Warning), failed(String), stopped(String?) }

    let installer: GameInstaller
    let spec: GuidedInstallSpec

    @Published var page: Page = .installer
    @Published var source: Source = .download
    @Published private(set) var phase: Phase = .form
    @Published private(set) var steps: [Step] = []
    @Published private(set) var saved: SavedInstaller?
    @Published private(set) var started = Date()
    /// Cancel was pressed: the running step is being stopped.
    @Published private(set) var stopping = false
    /// The last run began with the program installed: a reinstall, or a game's update.
    @Published private(set) var reinstalling = false
    @Published private(set) var work = Work.install
    /// Looking for running programs, or moving an unfinished setup away, before a run begins.
    @Published private(set) var checking = false
    /// Something the success page must say.
    @Published private(set) var warning: Warning?
    /// Why a button's work did not begin.
    @Published var note: String?
    /// Free room where the setup goes, and the chosen games folder's disk: read off the main thread.
    @Published private(set) var freeSpace: Int64?
    @Published private(set) var gamesDisk = ""

    private var process: Process?
    private var downloadTask: URLSessionDownloadTask?
    private var downloadObservation: NSKeyValueObservation?
    /// The installer this run uses.
    private var file: URL?
    /// The setup this run registered, until its Windows is ready: the only one ever moved to the Trash by itself.
    private var madeSetup: String?
    private var version = ""
    /// The games drive's folder before a reinstall.
    private var driveBefore: URL?
    /// The file the backup box was last set for: the user's own tick stays until another file is chosen.
    private var keepSetFor: URL?
    /// The maker's installer started its program by itself: the launcher is started when the install is done.
    @Published private(set) var startsWhenDone = false

    private init(installer: GameInstaller, spec: GuidedInstallSpec) {
        self.installer = installer
        self.spec = spec
        page = installer.isInstalled ? .manage : .installer
        refreshSaved(choose: true)
    }

    // MARK: What it is

    var name: String { installer.profile.name }
    var tabTitle: String { installer.plan.launcherGames?.tabTitle ?? name }
    /// The games drive's letter. Installed, or with a games drive from an earlier try: the setup's. Before: the one
    /// chosen on the games page, else the profile's.
    var driveLetter: String? {
        let launcher = installer.plan.launcherGames
        guard let standard = GamesDrive.clean(launcher?.gamesDrive) else { return nil }
        if let setup = installer.setup, let its = StoreLaunchers.gamesDrive(launcher, in: setup),
           installer.isInstalled || StoreLaunchers.gamesFolder(letter: its, in: setup) != nil { return its }
        return chosenLetter ?? installer.setup.flatMap { GamesDrive.saved(in: $0.url) } ?? standard
    }
    /// The letters of the games page's menu; none when the setup has its games drive already.
    var driveLetters: [String] {
        guard let letter = driveLetter else { return [] }
        if let setup = installer.setup, StoreLaunchers.gamesFolder(letter: letter, in: setup) != nil { return [] }
        return GamesDrive.choices(standard: installer.plan.launcherGames?.gamesDrive, current: letter, in: installer.setup?.url)
    }
    @Published var chosenLetter: String?
    /// A game, not a store launcher: no games folder and no tab, and newer versions come as files.
    var isGame: Bool { installer.plan.launcherGames == nil }
    /// The last page before Install.
    var lastPage: Page { isGame ? .setup : .games }
    /// What the installed program's file page does with the chosen file.
    var fileWork: Work {
        guard isGame else { return .reinstall }
        switch installer.fileAge {
        case .same: return .reinstall
        case .older: return .older
        case .newer, .unknown: return .update
        }
    }
    var isExperimental: Bool { installer.plan.experimental == true }
    var isRunning: Bool { phase == .running }
    var current: Step? { steps.first { $0.state == .running } }
    /// The installer's own window is open and waits for the user.
    var waitsForUser: Bool { spec.needsUser == true && current?.kind == .install && !stopping }
    /// The moment-long steps at the end can't be stopped.
    var canCancel: Bool {
        guard isRunning, !stopping, let kind = current?.kind else { return false }
        return ![.drive, .tab, .originals, .edits].contains(kind)
    }

    /// The games folder shown on its page: the one chosen, else the one an earlier try made the drive.
    var gamesFolder: URL? {
        if let chosen = installer.gamesFolder { return chosen }
        guard let letter = driveLetter, let setup = installer.setup else { return nil }
        return StoreLaunchers.gamesFolder(letter: letter, in: setup)
    }

    /// About how much room the program and its Windows take, in GB.
    var neededGB: Double? { installer.plan.sizeGB.map { $0 + 1 } }
    var lowSpace: Bool {
        guard installer.setup == nil, let size = installer.plan.sizeGB, let freeSpace else { return false }
        return freeSpace < Int64((size + 1.5) * 1_000_000_000)
    }

    // MARK: The window

    func windowOpened() {
        if phase == .done { phase = .form; steps = [] }
        installer.windowOpened()
        guard phase == .form else { return }
        note = nil
        page = installer.isInstalled ? .manage : .installer
        refreshSaved(choose: true)
        refreshSpace()
        refreshGamesDisk()
    }

    /// The setups changed (removed or added in Settings): the page follows what is installed now.
    func setupsChanged() {
        installer.refresh()
        guard phase == .form else { return }
        let installedPage = page == .manage || page == .reinstall
        if installer.isInstalled != installedPage { page = installer.isInstalled ? .manage : .installer }
    }

    /// Close after a failure or a stop: the next opening begins anew.
    func leave() {
        guard phase == .failed || phase == .stopped else { return }
        phase = .form
        steps = []
        windowOpened()
    }

    func openReinstall() {
        guard !installer.isRunning else { return }
        note = nil
        installer.clearResult()
        refreshSaved(choose: true)
        setKeep()
        page = .reinstall
    }

    /// The backup box for a newly chosen file: ticked for a newer version, when there is room for it.
    private func setKeep() {
        guard isGame, installer.file != keepSetFor else { return }
        keepSetFor = installer.file
        installer.keepPrevious = installer.fileAge == .newer
        if installer.keepProblem != nil { installer.keepPrevious = false }
    }

    func refreshSaved(choose: Bool) {
        saved = SavedInstaller.find(installer.profile.id)
        if choose {
            source = saved != nil ? .saved : installer.plan.download != nil ? .download : .file
        } else if saved == nil, source == .saved {
            source = installer.plan.download != nil ? .download : .file
        }
    }

    func refreshSpace() {
        let place = installer.setup?.url.deletingLastPathComponent() ?? installer.parent
        Task.detached(priority: .userInitiated) {
            let free = WineSetupArchive.freeSpace(at: place)
            await MainActor.run { self.freeSpace = free }
        }
    }

    func refreshGamesDisk() {
        guard let folder = gamesFolder else { gamesDisk = ""; return }
        Task.detached(priority: .userInitiated) {
            let values = try? folder.resourceValues(forKeys: [.volumeLocalizedNameKey])
            let free = DiskSpace.free(at: folder)
                .map { "\(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)) free" }
            let text = [values?.volumeLocalizedName, free].compactMap { $0 }.joined(separator: " · ")
            await MainActor.run { self.gamesDisk = text }
        }
    }

    /// A file chosen or dropped.
    func use(_ url: URL) {
        guard takesFile, url.pathExtension.lowercased() == "exe" else { return }
        if page == .manage { openReinstall() }
        installer.use(url)
        source = .file
        setKeep()
        note = nil
    }

    /// An installer file can be dropped now. On a game's first page too: it opens the file page.
    var takesFile: Bool {
        phase == .form && !checking && !installer.isRunning
            && (page == .installer || page == .reinstall || (page == .manage && isGame))
    }

    func chooseFile() {
        let before = installer.file
        installer.choose()
        if installer.file != nil, installer.file != before || source != .file { source = .file }
        setKeep()
    }

    func chooseParent() {
        installer.chooseParent()
        refreshSpace()
    }

    func chooseGamesFolder() {
        installer.chooseGamesFolder()
        refreshGamesDisk()
    }

    // MARK: Checks

    /// Why the chosen installer can't be used, or nil.
    var sourceProblem: String? {
        switch source {
        case .saved: return saved == nil ? "The saved installer is not there any more." : nil
        case .download: return installer.plan.download == nil ? "Choose the installer file." : nil
        case .file:
            guard let file = installer.file else { return "Choose the installer file." }
            return FileManager.default.fileExists(atPath: file.path) ? nil : "The installer file is not there any more."
        }
    }

    private var busyProblem: String? {
        Engine.shared.isBusy ? "Wait until the running game or task has finished." : nil
    }

    var installProblem: String? {
        installer.wineProblem ?? sourceProblem ?? installer.setupProblem ?? busyProblem
    }

    var reinstallProblem: String? {
        if let problem = installer.wineProblem ?? installer.setupProblem { return problem }
        if LauncherSessions.shared.isOpen(installer.profile.id) { return "\(name) is open." }
        return busyProblem ?? sourceProblem ?? (isGame ? installer.keepProblem : nil)
    }

    // MARK: Windows ready, and unfinished setups

    private static func readyFile(_ setup: WineSetup) -> URL { setup.url.appendingPathComponent(".mgt-windows-ready.json") }

    /// Written when Windows has been set up to its end.
    private func markReady(_ setup: WineSetup) {
        let mark = ["profile": installer.profile.id, "date": ISO8601DateFormatter().string(from: Date())]
        if let data = try? JSONEncoder.pretty.encode(mark) { try? DataFolderPath.write(data, to: Self.readyFile(setup)) }
    }

    /// A setup of this profile that holds nothing but a Windows that was not set up to its end. All of it must be so:
    /// made for this profile, its folder there, not marked ready, no install recorded, the program not in it, and no
    /// game of the library in it. Nothing else is ever moved to the Trash.
    func isUnfinished(_ setup: WineSetup) -> Bool {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        guard setup.reservedFor == installer.profile.id,
              fm.fileExists(atPath: setup.url.path, isDirectory: &isFolder), isFolder.boolValue,
              !fm.fileExists(atPath: Self.readyFile(setup).path),
              !fm.fileExists(atPath: installer.recordFile(setup).path),
              !fm.fileExists(atPath: installer.exeURL(setup).path),
              !GameLibrary.shared.profiles.contains(where: { $0.wineSetupID == setup.id }) else { return false }
        return true
    }

    /// Moves an unfinished setup to the Trash and takes it out of the list. Returns nil, or why it stays. `stopFirst`:
    /// its programs are this run's own and are stopped; otherwise running programs keep it where it is.
    private func moveAway(_ setup: WineSetup, stopFirst: Bool) async -> String? {
        guard isUnfinished(setup) else { return "The Wine setup “\(setup.name)” was left as it is." }
        let url = setup.url
        let running = await Task.detached(priority: .userInitiated) {
            stopFirst ? !Self.stopPrograms(in: url) : Self.programsRun(in: url)
        }.value
        if running { return "Programs still run in the Wine setup “\(setup.name)”, so it was left as it is." }
        guard isUnfinished(setup) else { return "The Wine setup “\(setup.name)” was left as it is." }
        do {
            try Self.trash(url)
        } catch {
            return "The unfinished Wine setup “\(setup.name)” could not be moved to the Trash: \(error.localizedDescription)"
        }
        Engine.shared.report("\(name): the unfinished Wine setup “\(setup.name)” was moved to the Trash: \(url.path)")
        WineSetupStore.shared.remove(setup.id)
        if madeSetup == setup.id { madeSetup = nil }
        installer.refresh()
        return nil
    }

    private static func trash(_ url: URL) throws {
        #if DEBUG
        // Tests on scratch data: a folder instead of the user's Trash.
        let environment = ProcessInfo.processInfo.environment
        if let folder = environment["MGT_TEST_TRASH"], !folder.isEmpty, environment["MGT_SUPPORT_DIR"] != nil {
            let place = URL(fileURLWithPath: folder, isDirectory: true)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: place.appendingPathComponent("\(url.lastPathComponent) \(UUID().uuidString)"))
            return
        }
        #endif
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// A Wine program runs in this setup. Lists all processes: call it off the main thread.
    nonisolated static func programsRun(in prefix: URL) -> Bool {
        let path = prefix.standardizedFileURL.path
        return Engine.macVKWineProcesses().contains { URL(fileURLWithPath: $0.prefix).standardizedFileURL.path == path }
    }

    /// Ends this one setup's programs (its own Wine's `wineserver -k`) and waits up to 10 s until none are left.
    nonisolated private static func stopPrograms(in prefix: URL) -> Bool {
        let server = WineRuntimes.root(forPrefix: prefix).appendingPathComponent("bin/wineserver")
        if FileManager.default.isExecutableFile(atPath: server.path) {
            for argument in ["-k", "-w"] {
                let process = Process()
                process.executableURL = server
                process.arguments = [argument]
                process.environment = ProcessInfo.processInfo.environment
                    .merging(["WINEPREFIX": prefix.path, "WINEDEBUG": "-all"]) { _, new in new }
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                let ended = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in ended.signal() }
                guard (try? process.run()) != nil else { continue }
                if ended.wait(timeout: .now() + 10) == .timedOut { process.terminate() }
            }
        }
        let deadline = Date().addingTimeInterval(10)
        while Self.programsRun(in: prefix) {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.3)
        }
        return true
    }

    /// A setup left unfinished by an earlier run or an older version is only moved away when the user says so; then
    /// `begin` runs. Without one `begin` runs at once.
    private func clearLeftover(_ begin: @escaping () -> Void) {
        guard let setup = installer.setup, setup.id != madeSetup, isUnfinished(setup) else { return begin() }
        let answer = Alerts.show("An earlier install was not finished",
                                 "The Wine setup “\(setup.name)” was not set up to its end, or nothing was installed in it. "
                                    + "A new one is made in its place.\n\n\(setup.url.path)",
                                 buttons: ["Move to Trash and Start Again", "Cancel"])
        guard answer == 0 else { return }
        checking = true
        Task {
            let problem = await moveAway(setup, stopFirst: false)
            checking = false
            if let problem { note = problem; return }
            installer.setupName = setup.name
            installer.parent = setup.url.deletingLastPathComponent()
            begin()
        }
    }

    // MARK: Install, Reinstall, Try Again, Cancel

    func install() {
        guard phase == .form, page == lastPage, !checking, installProblem == nil else { return }
        note = nil
        clearLeftover { [weak self] in
            guard let self, self.phase == .form else { return }
            if let problem = self.installProblem { self.note = problem } else { self.begin(reinstall: false) }
        }
    }

    /// Only with the launcher, its games and every other program of its setup closed.
    func reinstall() {
        guard phase == .form, page == .reinstall, reinstallProblem == nil else { return }
        note = nil
        whenClosed { [weak self] in
            guard let self, self.phase == .form else { return }
            if let problem = self.reinstallProblem { self.note = problem } else { self.begin(reinstall: true) }
        }
    }

    private func whenClosed(_ begin: @escaping () -> Void) {
        guard !checking, let setup = installer.setup else { return }
        checking = true
        let url = setup.url
        Task {
            let running = await Task.detached(priority: .userInitiated) { Self.programsRun(in: url) }.value
            checking = false
            if running { note = "Programs still run in the Wine setup “\(setup.name)”. Quit them first." } else { begin() }
        }
    }

    private func begin(reinstall: Bool) {
        reinstalling = reinstall
        work = reinstall ? fileWork : .install
        installer.clearResult()
        madeSetup = nil
        version = ""
        warning = nil
        file = source == .file ? installer.file : nil
        driveBefore = nil
        if reinstall, let letter = driveLetter, let setup = installer.setup {
            driveBefore = StoreLaunchers.gamesFolder(letter: letter, in: setup)
        }
        steps = plannedSteps()
        run()
    }

    /// The steps that will run, in their order.
    private func plannedSteps() -> [Step] {
        var list: [Step] = []
        switch source {
        case .saved: list.append(Step(kind: .check, title: "Check the saved installer"))
        case .download: list.append(Step(kind: .download, title: "Download the installer"))
        case .file: break
        }
        if let wine = installer.fixedWine, WineRuntimes.pack(wine) != nil {
            list.append(Step(kind: .wine, title: "\(WineRuntimes.root(wine) == nil ? "Create" : "Check") \(wine)"))
        }
        if !reinstalling, installer.setup.map({ !SetupPreparation.exists($0.url) }) ?? true {
            list.append(Step(kind: .windows, title: "Set up Windows"))
        }
        // The maker's installer comes last: what it needs is there before, and only the tab, which needs the installed
        // program, is added after it.
        if let letter = driveLetter, !reinstalling, installer.gamesFolder != nil {
            list.append(Step(kind: .drive, title: "Map the games folder to drive \(letter):"))
        }
        if isGame, reinstalling {
            // The installer and the kept version get the game's own files, not the edited ones.
            if installer.editsApplied { list.append(Step(kind: .originals, title: "Put the original files back")) }
            if installer.keepPrevious {
                let old = installer.record.map(\.version) ?? ""
                list.append(Step(kind: .backup, title: "Keep \(old.isEmpty ? "the installed version" : old) as a backup"))
            }
            list.append(Step(kind: .install, title: "\(work.verb) \(work == .update ? "to " : "")\(installer.fileVersion ?? name)"))
        } else {
            list.append(Step(kind: .install, title: "\(work.verb) \(name)"))
        }
        if installer.hasEdits { list.append(Step(kind: .edits, title: "Make \(editsName)")) }
        if let letter = driveLetter, reinstalling, driveBefore != nil {
            list.append(Step(kind: .drive, title: "Check drive \(letter):"))
        }
        if !reinstalling, !isGame { list.append(Step(kind: .tab, title: "Add the \(tabTitle) tab")) }
        return list
    }

    /// "the shader fixes"
    var editsName: String { "the \((installer.plan.editsLabel ?? "edits").lowercased())" }

    /// After a run that ended early: the game has its own files now, without the profile's edits.
    var leftWithoutEdits: Bool {
        (phase == .failed || phase == .stopped) && !installer.editsApplied
            && steps.contains { $0.kind == .originals && $0.state == .done }
    }

    /// How far a step is; the edits' steps are the installer's own work.
    func fraction(_ step: Step) -> Double? {
        guard step.kind == .originals || step.kind == .edits else { return step.fraction }
        return step.state == .running && installer.of > 0 ? min(Double(installer.step) / Double(installer.of), 1) : nil
    }

    /// Continues from the step that failed or was stopped.
    func tryAgain() {
        guard phase == .failed || phase == .stopped, !checking else { return }
        note = nil
        if let busyProblem { note = busyProblem; return }
        let go: () -> Void = { [weak self] in
            guard let self, self.phase == .failed || self.phase == .stopped else { return }
            if let busy = self.busyProblem { self.note = busy; return }
            for index in self.steps.indices where self.steps[index].state != .done {
                self.steps[index].state = .waiting
                self.steps[index].detail = nil
                self.steps[index].fraction = nil
                self.steps[index].part = nil
            }
            // A saved installer that was refused is downloaded instead.
            if let index = self.steps.firstIndex(where: { $0.kind == .check && $0.state != .done }), self.saved == nil {
                self.source = .download
                self.steps[index] = Step(kind: .download, title: "Download the installer")
            }
            self.run()
        }
        if reinstalling {
            if LauncherSessions.shared.isOpen(installer.profile.id) { note = "\(name) is open."; return }
            whenClosed(go)
        } else if steps.contains(where: { $0.kind == .windows && $0.state != .done }) {
            clearLeftover(go)
        } else {
            go()
        }
    }

    /// A refused saved installer can only be tried again when the profile has a download.
    var canTryAgain: Bool {
        guard let step = steps.first(where: { $0.state == .failed }), step.kind == .check else { return true }
        return installer.plan.download != nil
    }

    func cancel() {
        guard canCancel else { return }
        stopping = true
        Engine.shared.status = "Stopping the install of \(name)…"
        // Making the Wine and checking a file take a moment and leave nothing half done: the run ends after them.
        downloadTask?.cancel()
        process?.terminate()
    }

    private func run() {
        let engine = Engine.shared
        phase = .running
        stopping = false
        started = Date()
        engine.taskTitle = "\(work.doing) \(name)"
        Task { await runSteps() }
    }

    private func runSteps() async {
        let engine = Engine.shared
        for index in steps.indices where steps[index].state != .done {
            if stopping {
                steps[index].state = .stopped
                return ended(.stopped)
            }
            let step = steps[index]
            steps[index].state = .running
            steps[index].began = Date()
            engine.status = "\(name): \(step.title)…"
            engine.report("\(name): \(step.title)")
            let outcome = await perform(step.kind)
            steps[index].fraction = nil
            switch outcome {
            case .ok:
                steps[index].state = .done
                steps[index].detail = nil
            case .warning(let text):
                steps[index].state = .failed
                steps[index].detail = nil
                warning = text
                engine.report("\(name): \(text.title): \(text.text)")
            case .failed(let text):
                steps[index].state = .failed
                steps[index].detail = text
                engine.report("\(name): \(step.title): \(text)")
                return ended(.failed)
            case .stopped(let text):
                steps[index].state = .stopped
                steps[index].detail = text
                engine.report("\(name): \(step.title): stopped\(text.map { ". \($0)" } ?? "")")
                return ended(.stopped)
            }
        }
        // A reinstall has no step for this: its tab is there. It is opened now.
        if reinstalling, !isGame { finishInstall() }
        if isGame { installer.keepPrevious = false }   // asked again at every update
        ended(.done)
        // The user left the installer's "run" box ticked: the launcher starts now, with its own settings.
        if startsWhenDone, let game = GameLibrary.shared.game(installer.profile.id) {
            startsWhenDone = false
            Launcher.shared.play(game, saved: true)
        }
    }

    private func ended(_ result: Phase) {
        let engine = Engine.shared
        engine.taskTitle = nil
        switch result {
        case .done:
            engine.status = "\(name)\(version.isEmpty ? "" : " \(version)") is \(work.done)."
                + (warning.map { " \($0.title)." } ?? "")
        case .stopped: engine.status = "\(work.doing) \(name) was stopped."
        default: engine.status = "\(name) was not \(work.done)."
        }
        stopping = false
        process = nil
        phase = result
        installer.refresh()
        refreshSaved(choose: false)
        refreshSpace()
    }

    // MARK: The steps

    private func perform(_ kind: Kind) async -> Outcome {
        switch kind {
        case .download: return await download()
        case .check: return await checkSaved()
        case .wine: return await makeWine()
        case .windows: return await setUpWindows()
        case .originals:
            return await installer.edit(restore: true) ? .ok
                : .failed("The original files could not be put back. The log says why. The installed version was not changed.")
        case .backup: return await installer.keepCurrent().map { .failed("\($0) The installed version was not changed.") } ?? .ok
        case .install:
            let outcome = await runInstaller()
            // A game is installed now, also when its edits fail after this; a launcher's end comes last.
            if isGame, case .ok = outcome { finishInstall() }
            return outcome
        case .edits:
            return await installer.edit(restore: false) ? .ok
                : .warning(Warning(title: "\(installer.plan.editsLabel ?? "Edits"): not made",
                                   text: "\(name) is installed. The log says why. You can make them again in this window."))
        case .drive: return await reinstalling ? checkDrive() : mapDrive()
        case .tab:
            finishInstall()
            return .ok
        }
    }

    private func set(_ kind: Kind, fraction: Double?, detail: String? = nil) {
        guard let index = steps.firstIndex(where: { $0.kind == kind && $0.state == .running }) else { return }
        steps[index].fraction = fraction
        if let detail { steps[index].detail = detail }
    }

    /// The installer straight from its maker: HTTPS only, and only when it ends on one of the profile's hosts.
    private func download() async -> Outcome {
        set(.download, fraction: 0)
        #if DEBUG
        if let outcome = await standInDownload() { return outcome }
        #endif
        guard let address = installer.plan.download, let url = URL(string: address), url.scheme == "https" else {
            return .failed("The profile names no download address.")
        }
        let hosts = installer.plan.downloadHosts ?? [url.host ?? ""]
        let profile = installer.profile.id, fallback = "\(name) installer.exe"
        Engine.shared.report("\(name): downloading the installer from \(url.host ?? address)")
        let result: Result<SavedInstaller, Error> = await withCheckedContinuation { continuation in
            let task = URLSession.shared.downloadTask(with: url) { temporary, response, error in
                continuation.resume(returning: Result {
                    if let error { throw error }
                    func problem(_ text: String) -> NSError {
                        NSError(domain: "MGT", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
                    }
                    let final = response?.url
                    let host = final?.host?.lowercased() ?? ""
                    guard final?.scheme == "https", hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else {
                        throw problem("The download ended on \(host.isEmpty ? "an unknown address" : host), not on "
                            + "\(hosts.joined(separator: " or ")). Nothing was kept.")
                    }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200, let temporary else {
                        throw problem("The server answered \(status). Try again later, or download the installer in your browser.")
                    }
                    let last = final?.lastPathComponent ?? ""
                    let name = last.lowercased().hasSuffix(".exe") && !last.hasPrefix(".") ? last : fallback
                    return try SavedInstaller.keep(temporary, as: name, profile: profile, host: host)
                })
            }
            downloadObservation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
                let value = progress.fractionCompleted
                Task { @MainActor [weak self] in
                    guard let self, self.downloadTask != nil else { return }
                    self.set(.download, fraction: value)
                }
            }
            downloadTask = task
            task.resume()
        }
        downloadObservation = nil
        downloadTask = nil
        return downloaded(result)
    }

    private func downloaded(_ result: Result<SavedInstaller, Error>) -> Outcome {
        switch result {
        case .success(let new):
            Engine.shared.report("\(name): installer downloaded from \(new.host) to \(new.url.path)")
            saved = new
            file = new.url
            return .ok
        case .failure(let error):
            return stopping ? .stopped(nil) : .failed(error.localizedDescription)
        }
    }

    /// The saved installer is the one that was downloaded, byte for byte.
    private func checkSaved() async -> Outcome {
        guard let saved else { return .failed("The saved installer is not there any more.") }
        let same = await Task.detached(priority: .userInitiated) { ProgramWine.sha256(saved.url) == saved.sha256 }.value
        guard same else {
            // Not offered again: without its record it is a file like any other.
            try? FileManager.default.removeItem(at: SavedInstaller.record(for: saved.url))
            self.saved = SavedInstaller.find(installer.profile.id)
            return .failed("The saved installer has changed since it was downloaded, so it was not used."
                + (installer.plan.download != nil && self.saved == nil ? " Try Again downloads it." : ""))
        }
        file = saved.url
        return .ok
    }

    /// The program's own Wine, when the app makes it. Nothing is left behind when that fails.
    private func makeWine() async -> Outcome {
        guard let wine = installer.fixedWine, WineRuntimes.pack(wine) != nil else { return .ok }
        let problem: String? = await withCheckedContinuation { continuation in
            WineRuntimes.prepareOwnWine(wine) { continuation.resume(returning: $0) }
        }
        guard let problem else { return .ok }
        // A setup made before keeps running on the Wine it has; a new one needs the right one.
        guard installer.setup != nil, WineRuntimes.root(wine) != nil else { return .failed(problem) }
        Engine.shared.report("\(name): its Wine was not updated: \(problem)")
        return .ok
    }

    /// Runs the engine until it ends; its exit code. Cancel ends it, and it stops its own Wine programs then.
    private func engineTask(_ arguments: [String], onLine: @escaping (String) -> Void) async -> Int32 {
        await withCheckedContinuation { continuation in
            process = Engine.shared.runTask(arguments, onLine: onLine) { [weak self] code in
                self?.process = nil
                continuation.resume(returning: code)
            }
        }
    }

    private func setUpWindows() async -> Outcome {
        let fm = FileManager.default
        // This run's unfinished setup could not be moved away before: never continued, so it must go first.
        if let left = installer.setup, left.id == madeSetup, let problem = await moveAway(left, stopFirst: true) {
            return .failed(problem)
        }
        let setup: WineSetup
        if let existing = installer.setup {
            setup = existing
        } else {
            if let problem = installer.setupProblem { return .failed(problem) }
            let folder = WineSetupStore.folder(named: installer.trimmedName, in: installer.parent)
            do {
                try fm.createDirectory(at: installer.parent, withIntermediateDirectories: true)
                // Fails when the folder is there: only a folder this run makes may go to the Trash by itself.
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            } catch {
                return .failed("The Wine setup's folder could not be made: \(error.localizedDescription)")
            }
            setup = WineSetup(name: installer.trimmedName, folder: folder.path, type: installer.plan.setupType,
                              windowsVersion: installer.plan.windowsVersion, reservedFor: installer.profile.id,
                              wine: installer.fixedWine,
                              variables: installer.plan.setupVariables?.isEmpty == false ? installer.plan.setupVariables : nil)
            madeSetup = setup.id
            WineSetupStore.shared.add(setup)
        }
        set(.windows, fraction: 0)
        var arguments = ["--check", "--prefix", setup.url.path, "--setup-type", setup.type.rawValue,
                         "--windows-version", setup.windowsVersion.rawValue]
        // The games drive's letter is taken before Wine runs: it gives a free one to every mounted disk image.
        if let letter = driveLetter {
            arguments += ["--games-drive", letter]
            if let folder = installer.gamesFolder { arguments += ["--games-folder", folder.path] }
        }
        let code = await engineTask(arguments) { [weak self] line in self?.take(line) }
        if code == 0, SetupPreparation.exists(setup.url) {
            // A new setup keeps its letter from the start, also without a games folder: without it, it would count as
            // one from before letters could be chosen. A setup that has its drive already is left as it is.
            if let letter = driveLetter, GamesDrive.saved(in: setup.url) == nil,
               StoreLaunchers.gamesFolder(letter: letter, in: setup) == nil {
                do { try GamesDrive.save(letter, in: setup.url) } catch {
                    Engine.shared.report("\(name): drive letter \(letter): could not be kept: \(error.localizedDescription)")
                }
            }
            markReady(setup)
            madeSetup = nil
            return .ok
        }
        // Windows stopped halfway looks finished to every other check: it is made again from nothing.
        var left: String?
        if madeSetup == setup.id {
            left = await moveAway(setup, stopFirst: true) ?? "The unfinished Wine setup is in the Trash."
        } else {
            let url = setup.url
            _ = await Task.detached(priority: .userInitiated) { Self.stopPrograms(in: url) }.value
        }
        if stopping { return .stopped(left) }
        return .failed("Windows was not set up (exit \(code)). The log says why." + (left.map { " \($0)" } ?? ""))
    }

    /// "step <n> <of> <text>", "log …" and "version …" from the engine.
    private func take(_ line: String) {
        let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
        if parts.count == 4, parts[0] == "step", let done = Double(parts[1]), let total = Double(parts[2]), total > 0 {
            if isGame, current?.kind == .install {   // counted from the files its log names
                set(.install, fraction: min(done / total, 1))
                if !stopping { Engine.shared.status = "\(name): \(work.doing.lowercased())… \(WindowsSetupActions.percent(parts[1], parts[2]))" }
                return
            }
            guard current?.kind == .windows else { return }   // the launchers' installers say nothing of use
            set(.windows, fraction: min(done / total, 1), detail: parts[3])
            if !stopping { Engine.shared.status = "\(name): \(parts[3])… \(WindowsSetupActions.percent(parts[1], parts[2]))" }
        } else if parts.count == 4, parts[0] == "phase", let number = Int(parts[1]), let of = Int(parts[2]) {
            guard let index = steps.firstIndex(where: { $0.kind == .install && $0.state == .running }) else { return }
            steps[index].part = Step.Part(name: parts[3], number: number, of: of)
            if !stopping { Engine.shared.status = "\(name): \(parts[3])…" }
        } else if line.hasPrefix("log ") {
            Engine.shared.report(String(line.dropFirst(4)))
        } else if line.hasPrefix("version ") {
            version = String(line.dropFirst("version ".count)).trimmingCharacters(in: .whitespaces)
        }
    }

    private func runInstaller() async -> Outcome {
        guard let setup = installer.setup else {
            return .failed("The Wine setup is not there any more. Close this window and begin again.")
        }
        guard !setup.isMissing else { return .failed("The drive with “\(setup.name)” is not connected.") }
        guard let file, FileManager.default.fileExists(atPath: file.path) else {
            return .failed("The installer file is not there any more. Close this window and begin again.")
        }
        let plan = installer.plan
        let log = GameInstaller.logName
        var files = plan.files ?? 0
        if isGame, reinstalling {
            // An update writes about as many files as are there now.
            let folder = installer.gameFolder(setup)
            let count = await Task.detached(priority: .userInitiated) { GameInstaller.fileCount(in: folder) }.value
            if count > 50 { files = count }
            if stopping { return .stopped(nil) }
        }
        var arguments = ["--run-installer", file.path, "--prefix", setup.url.path, "--setup-type", setup.type.rawValue,
                         "--installer-log", setup.url.appendingPathComponent("drive_c/\(log)").path,
                         "--installer-files", String(files)]
        for argument in plan.arguments {
            let filled = argument.replacingOccurrences(of: "{folder}", with: plan.folder)
                .replacingOccurrences(of: "{log}", with: "C:\\\(log)")
            arguments.append("--installer-arg=\(filled)")
        }
        if let name = plan.registryName, !name.isEmpty { arguments += ["--installer-registry-name", name] }
        if plan.dotNet == true { arguments.append("--installer-dotnet") }
        if let kind = plan.logKind { arguments += ["--installer-log-kind", kind] }
        version = ""
        startsWhenDone = false
        let watch = Task { await watchInstaller(setup) }
        let code = await engineTask(arguments) { [weak self] line in self?.take(line) }
        InstallLogs.keepAfterInstall(setup: setup.url, title: name)   // a copy in Logs/Installs
        watch.cancel()
        if stopping {
            let url = setup.url
            let ended = await Task.detached(priority: .userInitiated) { Self.stopPrograms(in: url) }.value
            return .stopped(ended ? "Its files may be incomplete: Try Again runs the installer again.\(keptLine)"
                                  : "Some of its programs still run in the Wine setup “\(setup.name)”.")
        }
        guard code == 0 else {
            let part = current?.part.map { " It stopped at “\($0.name)”." } ?? ""
            return .failed("\(spec.startName)'s installer closed before it finished (exit \(code)).\(part) The log says why.\(keptLine)")
        }
        guard FileManager.default.fileExists(atPath: installer.exeURL(setup).path) else {
            return .failed("\(spec.startName)'s installer closed before it finished.\(keptLine)")
        }
        return .ok
    }

    /// After a failed update that kept the version from before.
    private var keptLine: String {
        guard steps.contains(where: { $0.kind == .backup && $0.state == .done }) else { return "" }
        return " The version from before is kept: close this window, open it again and choose Restore."
    }

    /// While the maker's installer runs: notices that it started the launcher by itself, and then, once the installer
    /// is gone and only the launcher's own programs are left in two looks in a row, ends this setup's session (the
    /// engine waits for it). The installer and other programs are never ended. Programs seen in another setup on the
    /// same Wine are not counted (LauncherSessions.running). When the installer waits for the launcher, nothing is done.
    private func watchInstaller(_ setup: WineSetup) async {
        guard let wanted = spec.startedByInstaller, !wanted.isEmpty else { return }
        let root = WineRuntimes.root(forPrefix: setup.url)
        let early = Set(wanted.map { $0.lowercased() })
        let own = Set((installer.plan.launcherGames?.ownFolders ?? []).compactMap { $0.split(separator: "\\").last?.lowercased() })
        let background = (spec.backgroundPrograms ?? []).map { "\\" + $0.lowercased() }
        let path = root.resolvingSymlinksInPath().path, installed = installer.exeURL(setup).path, url = setup.url
        var alone = 0, noticed = false
        while true {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, !stopping else { return }
            let running = await Task.detached(priority: .utility) {
                Set(LauncherSessions.running(onWine: path, inSetup: url.path).map(\.name))
            }.value
            guard !Task.isCancelled, !stopping else { return }
            guard !running.isDisjoint(with: early) else {
                alone = 0
                continue
            }
            if spec.startWhenDone == false {
                if !noticed { Engine.shared.report("\(name): its installer started it. That copy is closed; it starts from its tab.") }
                noticed = true
            } else if !startsWhenDone {
                startsWhenDone = true
                Engine.shared.report("\(name): its installer started it. It is started again when the install is done.")
            }
            let others = running.filter { name in
                !own.contains { name.hasPrefix($0 + "\\") } && !background.contains { name.hasSuffix($0) }
            }
            alone = others.isEmpty && FileManager.default.fileExists(atPath: installed) ? alone + 1 : 0
            guard alone >= 2 else { continue }
            Engine.shared.report("\(name): the installer is done; ending the copy it started")
            _ = await Task.detached(priority: .userInitiated) { Self.stopPrograms(in: url) }.value
            return
        }
    }

    private func setDrive(_ folder: URL, _ letter: String, _ setup: WineSetup) async -> Warning? {
        // Its first games drive: the letter must be free. Wine can have given it to a disk while Windows was made.
        let first = StoreLaunchers.gamesFolder(letter: letter, in: setup) == nil
        let problem: String? = await withCheckedContinuation { continuation in
            StoreLaunchers.shared.setGamesFolder(folder, letter: letter, setup: setup, name: name,
                                                 change: first ? .first : .folder) { continuation.resume(returning: $0) }
        }
        guard let problem else { return nil }
        let text = problem.prefix(1).uppercased() + problem.dropFirst() + (problem.hasSuffix(".") ? "" : ".")
        return Warning(title: "The games folder was not mapped",
                       text: "\(text) Choose it again in the \(tabTitle) tab.")
    }

    private func mapDrive() async -> Outcome {
        guard let folder = installer.gamesFolder, let letter = driveLetter, let setup = installer.setup else { return .ok }
        // A setup from an earlier try, whose letter Wine gave to a disk meanwhile: the last free letter instead (Wine
        // gives out letters from the front), and the user is told.
        if StoreLaunchers.gamesFolder(letter: letter, in: setup) == nil, GamesDrive.isTaken(letter, in: setup.url),
           let other = GamesDrive.choices(standard: nil, current: nil, in: setup.url).last {
            if let problem = await setDrive(folder, other, setup) { return .warning(problem) }
            return .warning(Warning(title: "The games folder is drive \(other):",
                                    text: "Drive \(letter): was given to a disk that is connected to this Mac. Choose \(other): in \(name)."))
        }
        return await setDrive(folder, letter, setup).map { .warning($0) } ?? .ok
    }

    /// After a reinstall: the drive is the folder it was, and that folder is there.
    private func checkDrive() async -> Outcome {
        guard let before = driveBefore, let letter = driveLetter, let setup = installer.setup else { return .ok }
        guard FileManager.default.fileExists(atPath: before.path) else {
            return .warning(Warning(title: "The games folder is not connected",
                                    text: "Drive \(letter): is \(before.path), which is not there now. Connect its disk, or choose "
                                        + "another folder in the \(tabTitle) tab."))
        }
        if StoreLaunchers.gamesFolder(letter: letter, in: setup)?.path == before.path { return .ok }
        return await setDrive(before, letter, setup).map { .warning($0) } ?? .ok
    }

    /// The install is recorded, its tile and tab are there, and the tab is selected behind this window. The app is
    /// never brought forward.
    private func finishInstall() {
        guard let setup = installer.setup, let file else { return }
        if version.isEmpty, isGame { version = GameInstaller.version(in: file) ?? "" }
        var record = InstalledGameRecord(profile: installer.profile.id, version: version, installer: file.lastPathComponent, date: Date())
        if FileManager.default.fileExists(atPath: installer.previousFolder(setup).path) {
            record.previousVersion = installer.record?.previousVersion
            record.previousDate = installer.record?.previousDate
        }
        installer.write(record, to: setup)
        installer.addToLibrary(setup, mapGamesFolder: false)
        installer.placeFirstInstallFiles(setup)
        Engine.shared.report("\(name): \(work.done)\(version.isEmpty ? "" : " version \(version)") in “\(setup.displayName)”")
        if installer.plan.launcherGames != nil { UserDefaults.standard.set(installer.profile.id, forKey: "libraryTab") }
    }
}

// MARK: The screens

struct GuidedInstallContent: View {
    @ObservedObject var model: GuidedInstall
    @ObservedObject var installer: GameInstaller
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var setups = WineSetupStore.shared
    @ObservedObject private var sessions = LauncherSessions.shared
    /// Drawn again when the games folder changed.
    @ObservedObject private var storeLaunchers = StoreLaunchers.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @State private var refusedName = false
    @State private var targeted = false

    private var name: String { model.name }
    private var isForm: Bool { model.phase == .form }

    private var title: String {
        if isForm {
            switch model.page {
            case .manage: return "Manage \(name)"
            case .reinstall: return "\(model.fileWork.verb) \(name)"
            default: return "Install \(name)"
            }
        }
        return "\(model.work.verb) \(name)"
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) { content }
                .padding(.horizontal, 40)
                .padding(.top, 22)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider().overlay(Theme.stroke)
            HStack(spacing: 10) { footer }
                .padding(.horizontal, 24)
                .frame(height: 62)
        }
        .frame(width: 640, height: 480)
        .background(Theme.background)
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.ember, lineWidth: 2).padding(6)
            }
        }
        .navigationTitle(title)
        .onAppear { model.windowOpened() }
        .onChange(of: setups.setups) { _, _ in model.setupsChanged() }
        // The installer file, dropped anywhere in the window.
        .onDrop(of: [.fileURL], isTargeted: Binding(get: { targeted }, set: { targeted = $0 && model.takesFile })) { providers in
            guard model.takesFile, let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in model.use(url) }
            }
            return true
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .form:
            switch model.page {
            case .installer: installerPage
            case .setup: setupPage
            case .games: gamesPage
            case .manage: if model.isGame { gamePage } else { managePage }
            case .reinstall: if model.isGame { gameFilePage } else { reinstallPage }
            }
        case .done: if model.isGame { gameDonePage } else { donePage }
        default: progressPage
        }
    }

    // MARK: Parts

    private var tag: some View {
        Group {
            if model.isExperimental {
                Text("Experimental").font(.system(size: 11)).foregroundStyle(Theme.ember)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().strokeBorder(Theme.ember.opacity(0.6), lineWidth: 1))
            }
        }
    }

    private func heading(_ title: String, _ text: String, tagged: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                Text(text).font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if tagged {
                Spacer(minLength: 0)
                tag
            }
        }
    }

    /// Installer, Wine setup and, for a store launcher, Games folder: where the user is.
    private var stepNames: some View {
        HStack(spacing: 10) {
            ForEach(Array((["Installer", "Wine setup"] + (model.isGame ? [] : ["Games folder"])).enumerated()), id: \.offset) { index, title in
                let position = model.page == .installer ? 0 : model.page == .setup ? 1 : 2
                if index > 0 { Rectangle().fill(Theme.fillStrong).frame(width: 34, height: 1) }
                HStack(spacing: 7) {
                    ZStack {
                        Circle().fill(index == position ? Theme.emberDeep : index < position ? Theme.ready.opacity(0.18) : Theme.fillStrong)
                        if index < position {
                            Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.ready)
                        } else {
                            Text("\(index + 1)").font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(index == position ? Color.white : Theme.textSecondary)
                        }
                    }
                    .frame(width: 20, height: 20)
                    Text(title).font(.system(size: 12, weight: index == position ? .semibold : .regular))
                        .foregroundStyle(index == position ? Theme.text : Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 0)
            tag
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.stroke))
    }

    private var line: some View { Rectangle().fill(Theme.stroke).frame(height: 1) }

    private func small(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: The installer

    private func pick(_ source: GuidedInstall.Source, _ title: String, _ text: String, choose: Bool = false) -> some View {
        let selected = model.source == source
        return HStack(spacing: 14) {
            Button { model.source = source } label: {
                HStack(spacing: 14) {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle").font(.system(size: 15))
                        .foregroundStyle(selected ? Theme.ember : Theme.textSecondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                        Text(text).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if choose { Button("Choose…") { model.chooseFile() }.buttonStyle(QuietButtonStyle()) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(selected ? Theme.ember : Theme.stroke))
    }

    private var sources: some View {
        let maker = installer.plan.sourceName ?? "its maker"
        return VStack(alignment: .leading, spacing: 8) {
            if let saved = model.saved {
                pick(.saved, "Use the saved installer",
                     "Downloaded \(saved.date.formatted(date: .abbreviated, time: .omitted)) · \(ByteCountFormatter.string(fromByteCount: saved.size, countStyle: .file))")
            }
            if installer.plan.download != nil {
                pick(.download, model.saved == nil ? "Download it" : "Download it again",
                     "From \(maker)\(model.saved == nil ? "" : ". Replaces the saved one")")
            }
            pick(.file, model.saved == nil ? "Use a file I already have" : "Use another file",
                 installer.file?.lastPathComponent ?? "Choose it, or drop it anywhere in this window", choose: true)
            if model.source == .file, let warning = installer.fileWarning { Hint(warning, warning: true) }
        }
    }

    @ViewBuilder private var installerPage: some View {
        stepNames
        heading(model.isGame ? "Choose the installer file" : "Get \(model.spec.startName) Installer",
                model.isGame ? "\(name)'s Windows installer runs by itself, without its own windows." : model.saved != nil ? "You already downloaded one."
                : installer.plan.download != nil ? "MGT Launcher can download it for you." : "Choose the installer file.")
        if model.isGame, installer.plan.download == nil, model.saved == nil { fileCard } else { sources }
        if let terms = installer.plan.terms, let url = URL(string: terms), url.scheme == "https" {
            VStack(alignment: .leading, spacing: 4) {
                Hint("The installer runs silently, so it does not show its terms. By installing, you accept them.")
                Link("Read \(model.spec.startName)'s terms", destination: url).font(.system(size: 12))
                    .foregroundStyle(Theme.ember)
            }
        }
    }

    /// The one way in for a game that comes as a file: choose it, drop it, or go to its maker's page.
    private var fileCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Image(systemName: "shippingbox").font(.system(size: 17)).foregroundStyle(Theme.textSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(installer.file?.lastPathComponent ?? "No file chosen").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle).help(installer.file?.path ?? "")
                    Text(fileLine).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button("Choose…") { model.chooseFile() }.buttonStyle(QuietButtonStyle())
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(installer.file == nil ? Theme.stroke : Theme.ember))
            if let warning = installer.fileWarning { Hint(warning, warning: true) }
            if let source = installer.plan.source, let url = URL(string: source), url.scheme == "https", let label = installer.plan.sourceName {
                HStack(spacing: 4) {
                    small("Get the installer from")
                    Link(label, destination: url).font(.system(size: 12)).foregroundStyle(Theme.ember)
                }
            }
        }
    }

    /// "Version 2 · newer than the installed 1"
    private var fileLine: String {
        guard installer.file != nil else { return "Choose it, or drop it anywhere in this window" }
        guard let version = installer.fileVersion else { return "Its name holds no version" }
        let current = installer.record?.version ?? ""
        switch installer.fileAge {
        case .newer: return "Version \(version) · newer than the installed \(current)"
        case .same: return "Version \(version) · the same as the installed one"
        case .older: return "Version \(version) · older than the installed \(current)"
        case .unknown: return "Version \(version)"
        }
    }

    // MARK: The Wine setup

    @ViewBuilder private var setupPage: some View {
        stepNames
        heading(installer.setup == nil ? "Name its Wine setup" : "Its Wine setup", "\(name) is installed in a Wine setup of its own.")
        card {
            HStack(spacing: 12) {
                Text("Name").font(.system(size: 13)).foregroundStyle(Theme.text).frame(width: 84, alignment: .leading)
                if let setup = installer.setup {
                    Text(setup.displayName).font(.system(size: 13)).foregroundStyle(Theme.text)
                    Spacer(minLength: 0)
                } else {
                    TextField("", text: $installer.setupName).textFieldStyle(.mgt).accessibilityLabel("Wine setup name")
                        .onChange(of: installer.setupName) { _, new in
                            let allowed = WineSetupStore.allowedName(new)
                            if allowed != new { installer.setupName = allowed; refusedName = true }
                        }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 13)
            line
            HStack(spacing: 12) {
                Text("Location").font(.system(size: 13)).foregroundStyle(Theme.text).frame(width: 84, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    let place = installer.setup?.url.deletingLastPathComponent() ?? installer.parent
                    Text(place.lastPathComponent).font(.system(size: 13)).foregroundStyle(Theme.text)
                    Text(place.standardizedFileURL == WineSetupStore.defaultParent.standardizedFileURL
                         ? "In MGT Launcher's own folder" : place.path)
                        .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                        .help(place.path)
                }
                Spacer(minLength: 0)
                if installer.setup == nil {
                    Button("Change…") { model.chooseParent() }.buttonStyle(QuietButtonStyle())
                        .help("Choose another folder, for example on an external drive")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 13)
        }
        if refusedName { Hint("A name can't contain \\ / : * ? \" < > | or start with a dot.") }
        if let needed = model.neededGB, installer.setup == nil {
            let free = model.freeSpace.map { " · \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)) free" } ?? ""
            let text = "Needs about \(ByteCountFormatter.string(fromByteCount: Int64(needed * 1_000_000_000), countStyle: .file))\(free)"
            if model.lowSpace { Hint(text, warning: true) } else { small(text) }
        }
    }

    // MARK: The games folder

    @ViewBuilder private var gamesPage: some View {
        stepNames
        if let letter = model.driveLetter {
            heading("Choose a folder for your games", "In \(name), this folder appears as drive \(letter):.")
            HStack(spacing: 0) {
                driveCard("On your Mac") {
                    Text(model.gamesFolder?.lastPathComponent ?? "No folder chosen")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                        .lineLimit(1).truncationMode(.middle).help(model.gamesFolder?.path ?? "")
                    Text(model.gamesFolder == nil ? "A folder or a whole disk" : model.gamesDisk)
                        .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Button(model.gamesFolder == nil ? "Choose…" : "Change…") { model.chooseGamesFolder() }
                        .buttonStyle(QuietButtonStyle())
                }
                Image(systemName: "arrow.right").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.ember)
                    .frame(width: 40).accessibilityHidden(true)
                driveCard("In \(name)") {
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(letter):").font(.system(size: 34, weight: .semibold)).foregroundStyle(Theme.text)
                        Spacer(minLength: 8)
                        let letters = model.driveLetters
                        if letters.count > 1 {
                            letterMenu(letters, current: letter) { model.chosenLetter = $0 }
                        }
                    }
                    Spacer(minLength: 0)
                    Text("Choose \(letter): when you install a game").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                }
            }
            small("Optional. You can choose or change it later in the \(model.tabTitle) tab.")
        } else {
            heading("Ready to install", "\(name) is installed in its own Wine setup.")
        }
    }

    private func letterMenu(_ letters: [String], current: String, choose: @escaping (String) -> Void) -> some View {
        Picker("Drive letter", selection: Binding(get: { current }, set: { if $0 != current { choose($0) } })) {
            // The letter in use is always in the list, also when Wine has taken it meanwhile.
            ForEach(letters.contains(current) ? letters : [current] + letters, id: \.self) { Text("\($0):").tag($0) }
        }
        .labelsHidden().pickerStyle(.menu).fixedSize().accessibilityLabel("Drive letter")
    }

    /// Manage and Reinstall: the games folder and its drive letter in use; both can be changed.
    @ViewBuilder private var gamesDriveRow: some View {
        if let game = GameLibrary.shared.game(installer.profile.id), let letter = StoreLaunchers.gamesDrive(of: game) {
            // Drawn again when the folder or the letter was changed.
            let _ = storeLaunchers.gamesFolderChange
            let folder = StoreLaunchers.gamesFolder(of: game)
            manageRow("Games folder", folder.map { "\($0.lastPathComponent) → drive \(letter):" } ?? "Not chosen", help: folder?.path) {
                HStack(spacing: 8) {
                    letterMenu(GamesDrive.choices(standard: installer.plan.launcherGames?.gamesDrive, current: letter,
                                                  in: game.wineSetup?.url), current: letter) {
                        storeLaunchers.changeGamesDrive(of: game, to: $0)
                    }
                    Button(folder == nil ? "Choose…" : "Change…") { storeLaunchers.chooseGamesFolder(for: game) }
                        .buttonStyle(QuietButtonStyle())
                }
                .disabled(storeLaunchers.changingDrive)
            }
        }
    }

    private func driveCard<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        card {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                content()
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 132)
        }
    }

    // MARK: Progress

    private var progressTitle: String {
        let verb = model.work.done
        switch model.phase {
        case .failed: return "\(name) was not \(verb)"
        case .stopped: return "Stopped"
        default:
            if model.waitsForUser { return "Continue in \(model.spec.startName)'s window" }
            return "\(model.work.doing) \(name)"
        }
    }

    private var progressText: String {
        switch model.phase {
        case .failed: return model.canTryAgain ? "Try Again continues from the step that failed." : "Choose another installer file."
        case .stopped:
            return "\(name) was not \(model.work.done). Try Again continues from the step you stopped."
        default:
            if model.waitsForUser { return "Follow its installer. The other steps run by themselves." }
            return model.reinstalling && !model.isGame ? "Its tab opens when this is done." : "This can take a few minutes."
        }
    }

    @ViewBuilder private var progressPage: some View {
        heading(progressTitle, progressText, tagged: true)
        card {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(model.steps) { step in
                    stepRow(step)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 6)
        }
        if let note = model.note { Hint(note, warning: true) }
        if model.leftWithoutEdits {
            Hint("\(name) has its own files now, without \(model.editsName). The next install makes them again, or Make Them on this window's first page.")
        }
    }

    private func stepRow(_ step: GuidedInstall.Step) -> some View {
        let waiting = model.waitsForUser && step.state == .running
        let detail = !waiting ? step.detail : model.startsWhenDone ? "\(model.spec.startName) starts when the install is done."
            : model.spec.needsUserHint ?? step.detail
        return HStack(alignment: .top, spacing: 12) {
            ZStack {
                switch step.state {
                case .waiting: Circle().strokeBorder(Theme.fillStrong, lineWidth: 1.5).frame(width: 16, height: 16)
                case .running: ProgressView().controlSize(.small)
                case .done: Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.ready)
                case .failed: Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.error)
                case .stopped: Image(systemName: "stop.fill").font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                }
            }
            .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(step.title)
                        .font(.system(size: 13, weight: step.state == .waiting || step.state == .done ? .regular : .semibold))
                        .foregroundStyle(step.state == .waiting ? Theme.textSecondary : Theme.text)
                    Spacer(minLength: 0)
                    stepLabel(step, waiting: waiting)
                }
                .frame(minHeight: 18)
                if step.state == .running, let fraction = model.fraction(step) {
                    ProgressView(value: fraction).tint(Theme.ember)
                }
                if step.state == .running, let part = step.part, let began = step.began {
                    TimelineView(.periodic(from: began, by: 1)) { time in
                        let seconds = max(0, Int(time.date.timeIntervalSince(began)))
                        small("\(part.name) · step \(part.number) of \(part.of) · \(seconds / 60):\(String(format: "%02d", seconds % 60))")
                            .monospacedDigit()
                    }
                }
                if let detail { small(detail) }
            }
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func stepLabel(_ step: GuidedInstall.Step, waiting: Bool) -> some View {
        Group {
            if step.state == .failed {
                Text("Failed").foregroundStyle(Theme.error)
            } else if step.state == .stopped {
                Text("Stopped").foregroundStyle(Theme.textSecondary)
            } else if step.state == .running, model.stopping {
                Text("Stopping…").foregroundStyle(Theme.textSecondary)
            } else if waiting {
                Text("Waiting for you").foregroundStyle(Theme.warning)
            } else if step.state == .running, let fraction = model.fraction(step) {
                Text("\(Int((fraction * 100).rounded())) %").monospacedDigit().foregroundStyle(Theme.text)
            }
        }
        .font(.system(size: 12))
    }

    // MARK: Done

    @ViewBuilder private var donePage: some View {
        doneTitle
        card {
            if let warning = model.warning {
                fact(warning.title, warning.text, warning: true)
                line
            }
            fact("The first start may take longer", model.spec.firstStart)
            if model.isExperimental {
                line
                fact("Experimental", "This is not fully tested. Some features or games may not work.", warning: true)
            }
        }
    }

    /// A game's: what is installed now, and what was kept.
    @ViewBuilder private var gameDonePage: some View {
        doneTitle
        card {
            if let warning = model.warning {
                fact(warning.title, warning.text, warning: true)
                line
            }
            if let record = installer.record, !record.version.isEmpty { manageRow("Version", record.version) { EmptyView() } }
            if installer.editsApplied, let record = installer.record {
                line
                let made = (record.editsMade ?? 0) + (record.editsOk ?? 0), warned = record.editsWarned ?? 0
                manageRow(installer.plan.editsLabel ?? "Edits",
                          "\(made) made" + (warned > 0 ? " · \(warned) no longer fit this version" : "")) { EmptyView() }
            }
            if installer.hasPrevious {
                line
                manageRow("Kept version", installer.previousLine) { EmptyView() }
            }
            if !model.reinstalling {
                line
                fact("The first start may take longer", model.spec.firstStart)
            }
        }
    }

    @ViewBuilder private var doneTitle: some View {
        HStack {
            Spacer()
            tag
        }
        .frame(height: 18)
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle").font(.system(size: 52, weight: .light)).foregroundStyle(Theme.ready)
                .accessibilityHidden(true)
            Text("\(name) is \(model.work.done)")
                .font(.system(size: 24, weight: .semibold)).foregroundStyle(Theme.text)
                .accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: .infinity)
    }

    private func fact(_ title: String, _ text: String, warning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(warning ? Theme.warning : Theme.text)
            small(text)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    // MARK: Manage and Reinstall

    @ViewBuilder private var managePage: some View {
        heading(name, installer.plan.selfUpdating == true ? "It updates itself." : "Installed in a Wine setup of its own.", tagged: true)
        card {
            if let record = installer.record {
                let date = "installed \(record.date.formatted(date: .abbreviated, time: .omitted))"
                manageRow("Version", record.version.isEmpty ? date.prefix(1).uppercased() + date.dropFirst() : "\(record.version) · \(date)") { EmptyView() }
            }
            if model.driveLetter != nil {
                line
                gamesDriveRow
            }
            if let setup = installer.setup {
                line
                manageRow("Wine setup", setup.displayName, help: setup.url.path) {
                    Button("Show in Finder") { installer.showSetupInFinder() }.buttonStyle(QuietButtonStyle())
                }
            }
            if let wine = installer.fixedWine {
                line
                manageRow("Wine", wine, help: WineRuntimes.root(wine).map(WineRuntimes.title)) {
                    if WineRuntimes.pack(wine) != nil { small("Kept up to date by MGT Launcher") }
                }
            }
        }
        if let problem = installer.wineProblem ?? installer.setupProblem { Hint(problem, warning: true) }
    }

    private func manageRow<Trailing: View>(_ title: String, _ value: String, help: String? = nil,
                                           @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.textSecondary).frame(width: 104, alignment: .leading)
            Text(value).font(.system(size: 13)).foregroundStyle(Theme.text).lineLimit(2).truncationMode(.middle)
                .help(help ?? value)
            Spacer(minLength: 6)
            trailing()
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
    }

    // MARK: An installed game

    /// What is installed: version, the profile's optional parts and edits, a kept version, the Wine setup.
    @ViewBuilder private var gamePage: some View {
        let busy = installer.isRunning || engine.isBusy
        heading(name, "Installed in a Wine setup of its own.", tagged: true)
        card {
            if let record = installer.record {
                let date = "installed \(record.date.formatted(date: .abbreviated, time: .omitted))"
                manageRow("Version", record.version.isEmpty ? date.prefix(1).uppercased() + date.dropFirst() : "\(record.version) · \(date)") { EmptyView() }
            }
            if let parts = installer.profile.optionalParts, let game = GameLibrary.shared.game(installer.profile.id) {
                line
                manageRow(installer.plan.featuresLabel ?? parts.title,
                          (game.optionalPartsOff ? "Off (the game's settings, Advanced)" : "On")
                              + (installer.plan.featuresVersion.map { " · \($0)" } ?? "")) { EmptyView() }
            }
            if installer.hasEdits {
                let label = installer.plan.editsLabel ?? "Edits"
                line
                manageRow(label, installer.editsOutdated ? "On · an update is in this app" : installer.editsLine) {
                    HStack(spacing: 8) {
                        if installer.editsOutdated {
                            Button("Update Fixes") { installer.updateEdits() }.buttonStyle(QuietButtonStyle())
                                .help("Puts the game's original files back, then makes the \(label.lowercased()) this copy of MGT Launcher brings")
                        }
                        Button(installer.editsApplied ? "Undo" : "Make Them") { installer.toggleEdits() }
                            .buttonStyle(QuietButtonStyle())
                            .help(installer.editsApplied ? "Puts the game's original files back; the next install or update makes the fixes again"
                                                         : "Makes the fixes again; the originals are kept")
                    }
                    .disabled(busy)
                }
            }
            if installer.hasPrevious {
                line
                manageRow("Kept version", installer.previousLine) {
                    Button("Restore…") { installer.restorePrevious() }.buttonStyle(QuietButtonStyle()).disabled(busy)
                        .help("The installed version and the kept one change places")
                }
            }
            if let setup = installer.setup {
                line
                manageRow("Wine setup", setup.displayName, help: setup.url.path) {
                    Button("Show in Finder") { installer.showSetupInFinder() }.buttonStyle(QuietButtonStyle())
                }
            }
        }
        if installer.isRunning {
            VStack(alignment: .leading, spacing: 5) {
                small("\(installer.stepText)…")
                if installer.of > 0 {
                    ProgressView(value: Double(min(installer.step, installer.of)), total: Double(installer.of)).tint(Theme.ember)
                } else {
                    ProgressView().progressViewStyle(.linear).tint(Theme.ember)
                }
            }
        } else if case .failed(let text) = installer.phase {
            Hint(text, warning: true)
        } else if let note = installer.note {
            Hint(note)
        } else if let problem = installer.wineProblem ?? installer.setupProblem ?? installer.featuresWarning {
            Hint(problem, warning: true)
        }
    }

    @ViewBuilder private var gameFilePage: some View {
        heading("Choose the installer file", "Saves and settings stay."
                + (model.fileWork == .older ? " A save made by the newer version may not open in the older one." : ""), tagged: true)
        fileCard
        VStack(alignment: .leading, spacing: 3) {
            Toggle(isOn: $installer.keepPrevious) {
                Text("Keep \(installer.record.map(\.version).flatMap { $0.isEmpty ? nil : $0 } ?? "the installed version") as a backup")
                    .font(.system(size: 13)).foregroundStyle(Theme.text)
            }
            .toggleStyle(.checkbox)
            small(keepLine).padding(.leading, 20)
        }
        if let note = model.note { Hint(note, warning: true) }
    }

    /// "Needs about 2.7 GB. Replaces the kept 1.0."
    private var keepLine: String {
        let room = installer.plan.sizeGB.map {
            "Needs about \(ByteCountFormatter.string(fromByteCount: Int64($0 * 1_000_000_000), countStyle: .file))."
        } ?? "A full copy of the game."
        guard installer.hasPrevious else { return room }
        let old = installer.record?.previousVersion ?? ""
        return "\(room) Replaces the kept \(old.isEmpty ? "version" : old)."
    }

    @ViewBuilder private var reinstallPage: some View {
        let drive: String = {
            guard let letter = model.driveLetter, let game = GameLibrary.shared.game(installer.profile.id),
                  StoreLaunchers.gamesFolder(of: game) != nil else { return "" }
            return " Drive \(letter): stays, unless you change it below."
        }()
        heading("Reinstall \(name)?", "Its installer runs again in the same Wine setup.\(drive)", tagged: true)
        sources
        if model.driveLetter != nil { card { gamesDriveRow } }
        Hint("Quit \(name) and its games before you reinstall.", warning: true)
        if let note = model.note { Hint(note, warning: true) }
    }

    // MARK: The buttons

    private func quiet(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(QuietButtonStyle())
    }

    private func main(_ title: String, off: Bool = false, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction).disabled(off)
    }

    /// Why the main button is off, or why its work did not begin.
    @ViewBuilder private func reason(_ text: String?) -> some View {
        if let text {
            Text(text).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(2).multilineTextAlignment(.trailing)
        }
    }

    private func start() {
        guard let game = GameLibrary.shared.game(installer.profile.id) else { return }
        dismiss()
        Launcher.shared.play(game, saved: true)
    }

    @ViewBuilder private var footer: some View {
        switch model.phase {
        case .form: formFooter
        case .running:
            quiet("Show Log") { openWindow(id: "log") }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(WelcomeTime.clock(context.date.timeIntervalSince(model.started))).font(.system(size: 12)).monospacedDigit()
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            quiet(model.stopping ? "Stopping…" : "Cancel") { model.cancel() }.disabled(!model.canCancel)
        case .failed, .stopped:
            quiet("Show Log") { openWindow(id: "log") }
            Spacer()
            quiet("Close") { dismiss(); model.leave() }.keyboardShortcut(.cancelAction)
            if model.canTryAgain { main("Try Again", off: model.checking || engine.isBusy) { model.tryAgain() } }
        case .done:
            Spacer()
            quiet(model.isGame ? "Close" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
            main(model.isGame ? "Start Game" : "Start \(model.spec.startName)", off: engine.isBusy) { start() }
        }
    }

    @ViewBuilder private var formFooter: some View {
        switch model.page {
        case .installer:
            quiet("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Spacer()
            reason(model.source == .file && installer.file == nil ? nil : model.sourceProblem)
            main("Next", off: model.sourceProblem != nil) { model.page = .setup }
        case .setup:
            quiet("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Spacer()
            if model.isGame {
                reason(model.note ?? model.installProblem)
                quiet("Back") { model.page = .installer }.disabled(model.checking)
                main("Install", off: model.checking || model.installProblem != nil) { model.install() }
            } else {
                reason(installer.setupProblem)
                quiet("Back") { model.page = .installer }
                main("Next", off: installer.setupProblem != nil) { model.page = .games }
            }
        case .games:
            quiet("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Spacer()
            reason(model.note ?? model.installProblem)
            quiet("Back") { model.page = .setup }.disabled(model.checking)
            main("Install", off: model.checking || model.installProblem != nil) { model.install() }
        case .manage where model.isGame:
            Spacer()
            quiet("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            main("Update or Reinstall…", off: installer.isRunning) { model.openReinstall() }
        case .manage:
            quiet("Reinstall…") { model.openReinstall() }
            Spacer()
            quiet("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            main("Start", off: engine.isBusy) { start() }
        case .reinstall where model.isGame:
            Spacer()
            reason(installer.file == nil ? nil : model.reinstallProblem)
            quiet("Back") { model.page = .manage }.keyboardShortcut(.cancelAction).disabled(model.checking)
            main(model.fileWork.button, off: model.checking || model.reinstallProblem != nil) { model.reinstall() }
        case .reinstall:
            Spacer()
            reason(model.reinstallProblem)
            quiet("Cancel") { model.page = .manage }.keyboardShortcut(.cancelAction).disabled(model.checking)
            main("Reinstall", off: model.checking || model.reinstallProblem != nil) { model.reinstall() }
        }
    }
}

// MARK: Debug builds: pictures and tests

#if DEBUG
extension GuidedInstall {
    /// MGT_TEST_DOWNLOAD=<file> (scratch data only): this file is "downloaded", so a test never asks a maker's server.
    private func standInDownload() async -> Outcome? {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["MGT_TEST_DOWNLOAD"], !path.isEmpty, environment["MGT_SUPPORT_DIR"] != nil else { return nil }
        for part in 1...20 {
            try? await Task.sleep(for: .milliseconds(150))
            if stopping { return .stopped(nil) }
            set(.download, fraction: Double(part) / 20)
        }
        let profile = installer.profile.id
        let result: Result<SavedInstaller, Error> = await Task.detached {
            Result {
                let original = URL(fileURLWithPath: path)
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.copyItem(at: original, to: copy)
                return try SavedInstaller.keep(copy, as: original.lastPathComponent, profile: profile, host: "stand-in")
            }
        }.value
        return downloaded(result)
    }

    /// MGT_SNAPSHOT_OPEN=guided:<profile id>:<screen> draws a screen without doing its work.
    func showForSnapshot(_ screen: String) {
        windowOpened()
        let example = SavedInstaller(profile: installer.profile.id, file: "Example.exe", host: "example.com", date: Date(),
                                     size: 251_000_000, sha256: "")
        func show(_ phase: Phase, at kind: Kind, _ state: State, fraction: Double? = nil, detail: String? = nil) {
            source = isGame ? .file : .download
            work = reinstalling ? fileWork : .install
            steps = plannedSteps()
            guard let index = steps.firstIndex(where: { $0.kind == kind }) else { return }
            for earlier in 0..<index { steps[earlier].state = .done }
            steps[index].state = state
            steps[index].fraction = fraction
            steps[index].detail = detail
            started = Date().addingTimeInterval(-48)
            self.phase = phase
        }
        if !isGame, screen != "nofolder", !["manage", "reinstall"].contains(screen), installer.gamesFolder == nil {
            installer.gamesFolder = FileManager.default.homeDirectoryForCurrentUser.deletingLastPathComponent()
        }
        switch screen {
        case "installer": saved = nil; source = .download; page = .installer
        case "saved": saved = example; source = .saved; page = .installer
        case "setup": page = .setup
        case "games": page = .games; refreshGamesDisk()
        case "nofolder": installer.gamesFolder = nil; page = .games
        case "progress": show(.running, at: .windows, .running, fraction: 0.62, detail: "Installing Visual C++ runtimes")
        case "installing": show(.running, at: .install, .running)
        case "stopping": show(.running, at: .windows, .running, fraction: 0.62); stopping = true
        case "failed":
            show(.failed, at: .install, .failed, detail: "\(spec.startName)'s installer closed before it finished.")
        case "stopped": show(.stopped, at: .windows, .stopped, detail: "The unfinished Wine setup is in the Trash.")
        case "done", "nodrive":
            if screen == "nodrive" {
                warning = Warning(title: "The games folder was not mapped",
                                  text: "The folder is not there. Choose it again in the \(tabTitle) tab. The launcher itself is installed.")
            }
            phase = .done
        case "manage": page = .manage
        case "reinstall" where isGame: openReinstall()
        case "updatefailed":
            (reinstalling, installer.keepPrevious) = (true, true)
            show(.failed, at: .install, .failed, detail: "\(spec.startName)'s installer closed before it finished.\(keptLine)")
        case "updated":   // a game's success page after an update
            (reinstalling, work, phase) = (true, .update, .done)
        case "reinstall": saved = example; source = .saved; page = .reinstall
        case "reinstalling":
            reinstalling = true
            driveBefore = URL(fileURLWithPath: "/")
            show(.running, at: .install, .running)
        default: break
        }
    }

    /// MGT_GUIDED_TEST=<profile id> (scratch data only): a run from its form to its end, its steps noted, then quits.
    /// MGT_GUIDED_SOURCE download (default), saved or a file; MGT_GUIDED_GAMES a games folder; MGT_GUIDED_REINSTALL=1;
    /// MGT_GUIDED_CANCEL=<step>[:<seconds>] presses Cancel there; MGT_GUIDED_RETRY=1 presses Try Again once;
    /// MGT_GUIDED_CLOSE=1 closes the window first.
    func test(_ note: @escaping (String) -> Void, window: (() -> Void)?, done: @escaping () -> Void) {
        let environment = ProcessInfo.processInfo.environment
        // The selected tab is a setting of the user's: put back at the end.
        let tab = UserDefaults.standard.object(forKey: "libraryTab")
        Task {
            window?()
            // The window's own first look at the state is done by then.
            try? await Task.sleep(for: .seconds(2))
            windowOpened()
            if environment["MGT_GUIDED_CLOSE"] == "1" { NSApp.windows.filter { $0.title.contains(name) }.forEach { $0.close() } }
            if let wanted = environment["MGT_GUIDED_DO"], !wanted.isEmpty {
                // undo, make, fixes (Update Fixes), twice (the edits' button pressed again at once), restore
                for item in wanted.split(separator: ",") {
                    note("guided: \(item): edits made \(installer.editsApplied), outdated \(installer.editsOutdated)")
                    if item == "fixes" { installer.updateEdits() } else if item == "restore" { installer.goBackForTest() } else { installer.toggleEdits() }
                    while installer.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
                    if item == "twice" { installer.toggleEdits() }
                    while installer.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
                    try? await Task.sleep(for: .milliseconds(1200))
                    note("guided: \(item) done: edits made \(installer.editsApplied), outdated \(installer.editsOutdated), version \(installer.record?.version ?? "none"), "
                        + "kept \(installer.hasPrevious ? installer.previousLine : "none"), note \(installer.note ?? "none")")
                }
                done()
                return
            }
            let wanted = environment["MGT_GUIDED_SOURCE"] ?? ""
            note("guided: saved installer offered: \(saved?.file ?? "none"), chosen first: \(source)")
            if wanted.hasPrefix("/") { use(URL(fileURLWithPath: wanted)) } else if wanted == "saved" { source = .saved } else { source = .download }
            if let folder = environment["MGT_GUIDED_GAMES"], !folder.isEmpty { installer.gamesFolder = URL(fileURLWithPath: folder) }
            let again = environment["MGT_GUIDED_REINSTALL"] == "1"
            if again, isGame {
                openReinstall()
                if let keep = environment["MGT_GUIDED_KEEP"] { installer.keepPrevious = keep == "1" }
                note("guided: \(fileWork), backup ticked: \(installer.keepPrevious)")
            }
            page = again ? .reinstall : lastPage
            note("guided: installed \(installer.isInstalled), problem: \((again ? reinstallProblem : installProblem) ?? "none")")
            if again { reinstall() } else { install() }
            var cancel = (environment["MGT_GUIDED_CANCEL"] ?? "").split(separator: ":").map(String.init)
            var retry = environment["MGT_GUIDED_RETRY"] == "1"
            var seen: [Step] = [], reached: Date?
            let end = Date().addingTimeInterval(900)
            while Date() < end {
                try? await Task.sleep(for: .milliseconds(200))
                for step in steps where !seen.contains(where: { $0.id == step.id && $0.state == step.state }) {
                    note("guided: \(step.title): \(step.state)\(step.state == .running ? "" : step.detail.map { " (\($0))" } ?? "")")
                }
                seen = steps
                if let step = cancel.first, current?.kind.rawValue == step {
                    let since = reached ?? Date()
                    reached = since
                    if Date().timeIntervalSince(since) >= (cancel.count > 1 ? Double(cancel[1]) ?? 0 : 0) {
                        cancel = []
                        note("guided: Cancel pressed, possible: \(canCancel)")
                        self.cancel()
                    }
                }
                if checking || isRunning { continue }
                if retry, phase == .failed || phase == .stopped {
                    note("guided: \(phase); Try Again")
                    retry = false
                    tryAgain()
                    continue
                }
                break
            }
            note("guided: ended \(phase); note: \(self.note ?? "none"); warning: \(warning.map { "\($0.title): \($0.text)" } ?? "none")")
            note("guided: installed \(installer.isInstalled), setup: \(installer.setup?.url.path ?? "none"), version: \(installer.record?.version ?? "none")"
                + (isGame ? ", edits made \(installer.editsApplied), outdated \(installer.editsOutdated), kept \(installer.hasPrevious ? installer.previousLine : "none")" : ""))
            note("guided: tab selected: \(UserDefaults.standard.string(forKey: "libraryTab") ?? "none"), in the library: \(GameLibrary.shared.isChecked(installer.profile.id))")
            note("guided: status: \(Engine.shared.status)")
            if let tab { UserDefaults.standard.set(tab, forKey: "libraryTab") } else { UserDefaults.standard.removeObject(forKey: "libraryTab") }
            done()
        }
    }
}
#endif
