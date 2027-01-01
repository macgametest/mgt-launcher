import AppKit
import SwiftUI

/// Prepares a game's graphics without starting the game: an offline build of everything the game would otherwise
/// compile on its first start. A profile opts in with "offlineShaderBuild": "<folder in Resources>" (the folder holds
/// the install script, its tools and the game's lists; the builder is Contents/Helpers/<folder>_build). Which drivers
/// the build knows is in `driverKind`.
///
/// The design:
/// - Each driver's build lives in its own folder next to the game, `MGT-Graphics/<driver id>/`. Nothing is renamed or
///   swapped when the driver changes; a build makes nothing for another driver.
/// - Whether a build is ready is read from its files and nothing else: the pack file opens (or, for a driver that keeps
///   loose libraries, its saved cache file and a library are there). No markers, no states kept elsewhere.
/// - With one of these drivers the game starts only with that driver's build; there is no way around it in the app.
/// - While a build runs the game is locked (`lockReason`): no start, no change of driver, no store action.
@MainActor
final class OfflineShaderBuild: ObservableObject {
    static let shared = OfflineShaderBuild()

    enum Phase: Equatable {
        case working
        case failed(String)
    }

    struct Job {
        var phase: Phase = .working
        var step = 1
        var stepText = OfflineShaderBuild.stepTitles[0]
        var done = 0
        var total = 0
        /// Pipelines left to the game so far (not in its files, refused by the driver, or in a piece that failed).
        var skipped = 0
        var secondsLeft: Int?
        var started = Date()
        var notes: [String] = []
        /// A run that only takes in what the game met since the last build: no window, nothing kept on failure.
        var quiet = false

        /// 0…1 over the whole build: the long step is nearly all of it.
        var fraction: Double {
            switch step {
            case 1: return 0.01
            case 2: return 0.02
            case 3: return 0.03 + 0.93 * (total > 0 ? min(1, Double(done) / Double(total)) : 0)
            case 4: return 0.97
            case 5: return 0.98
            default: return 0.99
            }
        }
    }

    /// What is on disk for one driver.
    enum BuildState: Equatable { case none, partial, ready }

    struct BuildInfo: Equatable {
        var state: BuildState = .none
        /// Pipelines gone through, of `total` (0 when the build has not got that far).
        var done = 0
        var total = 0
        var leftToGame = 0
        var date: Date?
        var folder: URL?

        var prepared: Int { max(0, total - leftToGame) }
        var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    }

    nonisolated static let stepTitles = ["Checking the game's files", "Reading what is there", "Compiling shaders",
                             "Writing the game's cache", "Packing", "Finishing"]

    @Published var jobs: [String: Job] = [:]
    /// Folder sizes in bytes, by folder path; filled in the background.
    @Published var sizes: [String: Int64] = [:]
    /// Bumped when files changed, so views read the state again.
    @Published var revision = 0

    private var processes: [String: Process] = [:]
    private var stopped: Set<String> = []
    private var cancelled: [String: URL] = [:]
    private var known: [String: (at: Date, value: BuildInfo)] = [:]
    private var measuring: Set<String> = []

    private let engine = Engine.shared
    private let library = GameLibrary.shared

    // MARK: Which games and drivers

    static func toolFolder(_ game: Game) -> URL? {
        guard let name = GameLibrary.shared.profile(for: game)?.offlineShaderBuild, !name.isEmpty else { return nil }
        let folder = Paths.resources.appendingPathComponent(name, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.appendingPathComponent("install.sh").path),
              fm.fileExists(atPath: folder.appendingPathComponent("pipelines.bin").path),
              fm.fileExists(atPath: folder.appendingPathComponent("gamefiles.recipe").path),
              fm.isExecutableFile(atPath: builder(name).path) else { return nil }
        return folder
    }

    static func builder(_ name: String) -> URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)_build")
    }

    /// The install script's name for a driver, or nil when the build does not know the driver.
    static func driverKind(_ choice: DriverChoice) -> String? {
        switch choice {
        case .kosmicKrispDetroit: return "kosmickrisp"
        default: return nil
        }
    }

    /// A game whose graphics are prepared by a build that is not finished (and not running): its tile says so and
    /// offers Prepare….
    static func isUnprepared(_ game: Game) -> Bool {
        applies(game) && ShaderCache.shared.building[game.id] == nil && !shared.isPrepared(game)
    }

    /// The game's graphics are prepared by a build with the driver it is set to.
    static func applies(_ game: Game) -> Bool {
        game.isInstalled && driverKind(game.resolvedDriver) != nil && toolFolder(game) != nil
    }

    // MARK: Where things are

    static func gameFolder(_ game: Game) -> URL? { game.exeURL?.deletingLastPathComponent() }

    /// Where the builds of this game live: MGT-Graphics in the game's folder (each driver's default), or the folder the
    /// user named for this game with MGT_GRAPHICS_DIR in Advanced. One answer for the build, the ready check, Play
    /// and the window.
    static func storeRoot(_ game: Game) -> URL? {
        if let custom = customStoreRoot(game) { return custom }
        return gameFolder(game)?.appendingPathComponent("MGT-Graphics", isDirectory: true)
    }

    /// The folder the user named in Advanced (MGT_GRAPHICS_DIR), or nil for the default next to the game.
    static func customStoreRoot(_ game: Game) -> URL? {
        guard let value = game.extraEnvironment["MGT_GRAPHICS_DIR"]?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        return URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// The folder of one driver's build: <root>/<driver id>. Each driver finds the default itself; the launcher also
    /// names it at every start (MGT_GRAPHICS_DIR), so a custom place and an unusual working folder work the same.
    static func storeURL(_ game: Game, driver: DriverChoice) -> URL? {
        storeRoot(game)?.appendingPathComponent(driver.rawValue, isDirectory: true)
    }

    /// The custom place cannot be used: missing or not writable (nil when it can, or when there is none).
    static func customRootProblem(_ game: Game) -> String? {
        guard let root = customStoreRoot(game) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            return "the folder set in Advanced (MGT_GRAPHICS_DIR) is not there: \(root.path)"
        }
        return FileManager.default.isWritableFile(atPath: root.path) ? nil : "the folder set in Advanced cannot be written: \(root.path)"
    }

    /// The game's own shader folder: its three shader files as installed, and the cache file of the driver that
    /// played last. Never renamed.
    static func gameShaderFolder(_ game: Game) -> URL? {
        gameFolder(game)?.appendingPathComponent("ShaderCache", isDirectory: true)
    }

    // MARK: Ready or not, from the files

    /// How many entries a pack file holds, or nil when it is not a pack this app can use: the signature, the format
    /// number, at least one entry, and an index that fits inside the file. Nothing is checked per shader.
    static func packEntries(_ url: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 32), head.count == 32,
              head.prefix(8) == Data("MGTDKP1\0".utf8),
              let size = try? handle.seekToEnd() else { return nil }
        let bytes = [UInt8](head)
        func little(_ at: Int, _ count: Int) -> UInt64 {
            (0..<count).reduce(UInt64(0)) { $0 | (UInt64(bytes[at + $1]) << (8 * UInt64($1))) }
        }
        let version = little(8, 4), count = little(12, 4), indexAt = little(16, 8)
        guard version == 1, count > 0, indexAt >= 32, indexAt + count * 56 <= size else { return nil }
        return Int(count)
    }

    private static func number(_ url: URL, line: Int = 0) -> Int? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n")
        return line < lines.count ? Int(lines[line].trimmingCharacters(in: .whitespaces)) : nil
    }

    private static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// The state of one driver's build, read from its folder.
    static func info(_ game: Game, driver: DriverChoice) -> BuildInfo {
        var info = BuildInfo()
        guard let store = storeURL(game, driver: driver) else { return info }
        let fm = FileManager.default
        info.folder = store
        let notes = store.appendingPathComponent("build", isDirectory: true)
        let marks = (try? fm.contentsOfDirectory(at: notes.appendingPathComponent("slices"), includingPropertiesForKeys: nil)) ?? []
        var skipped = 0
        for mark in marks where mark.pathExtension == "done" {
            info.done += number(mark) ?? 0
            skipped += number(mark, line: 1) ?? 0
        }
        info.total = number(notes.appendingPathComponent("list-size.txt")) ?? 0
        info.leftToGame = skipped + (number(notes.appendingPathComponent("left-out.txt")) ?? 0)
        let pack = store.appendingPathComponent("store.pack")
        let saved = store.appendingPathComponent("VkPipelineCache.bin")
        // Ready: the compiled shaders (a pack that opens) and the build's game-side cache file. Without that file the game makes its own long preparation at its
        // start, so it is the one thing the check does not let go (finding 8). Nothing is checked per shader.
        let compiled = packEntries(pack) != nil
        if compiled, fileSize(saved) > 0 {
            info.state = .ready
            info.date = (try? fm.attributesOfItem(atPath: saved.path))?[.modificationDate] as? Date
        } else if !marks.isEmpty || info.done > 0 {
            info.state = .partial
        }
        if info.state == .ready, info.total == 0 { info.total = info.done }
        return info
    }

    /// `info` for the game's current driver, remembered for a few seconds (tiles and windows ask often).
    func info(_ game: Game) -> BuildInfo { info(game, driver: game.resolvedDriver) }

    func info(_ game: Game, driver: DriverChoice) -> BuildInfo {
        let key = game.id + "|" + driver.rawValue
        if let hit = known[key], Date().timeIntervalSince(hit.at) < 3 { return hit.value }
        let value = Self.info(game, driver: driver)
        known[key] = (Date(), value)
        return value
    }

    func isPrepared(_ game: Game) -> Bool { info(game).state == .ready }

    func isWorking(_ id: String) -> Bool { jobs[id]?.phase == .working }

    /// Every slice is built and only the end is missing (the game-side cache file, the pack): about a minute.
    static func onlyEndMissing(_ info: BuildInfo) -> Bool { info.state == .partial && info.total > 0 && info.done >= info.total }

    var anyWorking: Bool { jobs.values.contains { $0.phase == .working && !$0.quiet } }

    /// Why this game cannot be started or changed right now, or nil: a build of its graphics is running.
    func lockReason(_ game: Game) -> String? {
        guard let job = jobs[game.id], job.phase == .working, !job.quiet else { return nil }
        return "The graphics of \(game.name) are being prepared. Pause the build first, or wait until it has finished."
    }

    /// Files changed: read the state again and measure the folders again.
    func refresh(_ game: Game) {
        known = known.filter { !$0.key.hasPrefix(game.id + "|") }
        revision += 1
        measure(game)
    }

    /// The size of the driver's folder and of the game's own shader files, off the main thread.
    func measure(_ game: Game) {
        var folders = [Self.gameShaderFolder(game)].compactMap { $0 }
        if let store = Self.storeURL(game, driver: game.resolvedDriver) { folders.append(store) }
        for folder in folders where !measuring.contains(folder.path) {
            measuring.insert(folder.path)
            let path = folder.path
            DispatchQueue.global(qos: .utility).async {
                var bytes: Int64 = 0
                if let files = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.fileSizeKey]) {
                    for case let file as URL in files {
                        bytes += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                    }
                }
                let total = bytes
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.measuring.remove(path)
                        if self.sizes[path] != total { self.sizes[path] = total }
                    }
                }
            }
        }
    }

    // MARK: Before and after a session

    /// Before Play / Test Run. False: the game is not started (the window is shown instead).
    func beforeLaunch(_ game: Game) -> Bool {
        if isWorking(game.id) {
            GraphicsPreparationWindow.show(game)
            return false
        }
        let driver = game.resolvedDriver
        refresh(game)
        let now = info(game, driver: driver)
        guard now.state == .ready else {
            // A build with only its end missing is finished now (about a minute) instead of starting the game.
            if Self.onlyEndMissing(now) { start(game) }
            GraphicsPreparationWindow.show(game)
            return false
        }
        Self.putCacheFileInPlace(game, driver: driver)
        // The game must find this driver's cache file, or it makes its own long preparation (finding 8).
        guard Self.cacheFileInPlace(game, driver: driver) else {
            Alerts.show("\(game.name) was not started",
                        "The prepared graphics of \(DriverStore.shared.title(for: driver)) could not be put in the game's folder. Check that the game's drive is connected and can be written, then try again.")
            return false
        }
        return true
    }

    /// The game's ShaderCache holds the cache file this driver's build made, or that file grown in play: the same
    /// first 316 bytes (the driver) and not older than the build's file. The 316 bytes are the same for every build of
    /// one driver, so a file older than the build is an earlier build's (2026-11-21: such a file stayed in
    /// place after a new build and the game was given it).
    static func cacheFileInPlace(_ game: Game, driver: DriverChoice) -> Bool {
        guard let store = storeURL(game, driver: driver), let folder = gameShaderFolder(game) else { return false }
        return cacheFileIsCurrent(store.appendingPathComponent("VkPipelineCache.bin"),
                                  in: folder.appendingPathComponent("VkPipelineCache.bin"))
    }

    private static func cacheFileHead(_ url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: 316)
    }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// `target` is the build's file `saved`, or that file grown in play.
    static func cacheFileIsCurrent(_ saved: URL, in target: URL) -> Bool {
        guard let mine = cacheFileHead(saved), mine.count == 316, cacheFileHead(target) == mine,
              let built = modified(saved), let there = modified(target) else { return false }
        return there >= built.addingTimeInterval(-2)
    }

    /// The game reads one cache file, `ShaderCache/VkPipelineCache.bin`, and that file belongs to one driver. When the
    /// one there is missing, another driver's (another driver played last, another Mac) or older than this build's file
    /// (an earlier build's), the file this driver's build made is put there: a clone on APFS, a copy elsewhere. A file
    /// of this driver that grew in play since stays.
    static func putCacheFileInPlace(_ game: Game, driver: DriverChoice) {
        guard let store = storeURL(game, driver: driver), let folder = gameShaderFolder(game) else { return }
        let saved = store.appendingPathComponent("VkPipelineCache.bin")
        guard fileSize(saved) > 0 else { return }
        let target = folder.appendingPathComponent("VkPipelineCache.bin")
        if cacheFileIsCurrent(saved, in: target) { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["VkPipelineCache.bin", "VkPipelineCache.bak"] {
            let to = folder.appendingPathComponent(name)
            try? fm.removeItem(at: to)
            try? fm.copyItem(at: saved, to: to)
        }
        try? fm.removeItem(at: folder.appendingPathComponent("CorruptedCache"))
        Engine.shared.report("Graphics for \(game.name): the cache file of \(DriverStore.shared.title(for: driver)) is put in place.")
    }

    /// After the game quit: take in what it met that the build did not have (seconds).
    func afterSession(_ game: Game) {
        guard Self.applies(game), !isWorking(game.id) else { return }
        refresh(game)
        guard isPrepared(game) else { return }
        start(game, quiet: true)
    }

    // MARK: The build

    private func process(_ game: Game, driver: DriverChoice, more: [String] = []) -> Process? {
        guard let tools = Self.toolFolder(game), let kind = Self.driverKind(driver), let folder = Self.gameFolder(game),
              let name = library.profile(for: game)?.offlineShaderBuild,
              let resolved = try? DriverStore.shared.resolve(driver) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [tools.appendingPathComponent("install.sh").path, folder.path, "--driver", kind] + more
        var environment = ProcessInfo.processInfo.environment
        environment["DETROIT_TOOLS"] = tools.path
        environment["DETROIT_BUILDER"] = Self.builder(name).path
        environment["DETROIT_LIST"] = tools.appendingPathComponent("pipelines.bin").path
        environment["DETROIT_RECIPE"] = tools.appendingPathComponent("gamefiles.recipe").path
        environment["PYTHON"] = Paths.python.path
        // The bundled Python must not write __pycache__ into the signed app (that breaks its seal).
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["DRIVER_LIB"] = resolved.library.path
        if let store = Self.storeURL(game, driver: driver) { environment["DETROIT_STORE"] = store.path }
        environment["DETROIT_DRIVER_ID"] = driver.rawValue
        if let developer = ShaderCache.xcodeDeveloperDir { environment["DEVELOPER_DIR"] = developer }
        process.environment = environment
        return process
    }

    /// Starts the build, or goes on with one that was paused or interrupted. `quiet`: after a session, no window.
    func start(_ game: Game, quiet: Bool = false) {
        let driver = game.resolvedDriver
        guard !isWorking(game.id) else { return }
        guard let process = process(game, driver: driver) else {
            if !quiet { jobs[game.id] = Job(phase: .failed("The graphics driver for this game is missing from the app.")) }
            return
        }
        let id = game.id, gameName = game.name
        var job = Job()
        job.quiet = quiet
        jobs[id] = job
        stopped.remove(id)
        if !quiet { ShaderCache.shared.showProgress(id, percent: 0, text: "Preparing graphics…") }
        engine.report("Graphics for \(gameName): \(quiet ? "taking in what the last session met" : "preparing") (\(DriverStore.shared.title(for: driver))).")
        var problem = ""
        var summary = ""
        let running = engine.run(process, onLine: { [weak self] line in
            guard let self, var job = self.jobs[id] else { return }
            let text = line.trimmingCharacters(in: .whitespaces)
            let words = text.split(separator: " ")
            if text.hasPrefix("step "), words.count >= 4, let number = Int(words[1]) {
                job.step = number
                job.stepText = number >= 1 && number <= Self.stepTitles.count ? Self.stepTitles[number - 1]
                    : words.dropFirst(4).joined(separator: " ")
            } else if text.hasPrefix("progress "), words.count >= 5, let done = Int(words[1]), let total = Int(words[2]) {
                job.done = done
                job.total = total
                job.skipped = Int(words[3]) ?? job.skipped
                job.secondsLeft = Int(words[4])
            } else if text.hasPrefix("note:") {
                let note = String(text.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if !job.notes.contains(note) { job.notes.append(note) }
            } else if text.hasPrefix("FAILED") {
                problem = String(text.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            } else if text.hasPrefix("ALL DONE") {
                summary = text
            } else {
                return
            }
            self.jobs[id] = job
            if !job.quiet {
                ShaderCache.shared.showProgress(id, percent: job.fraction * 100, text: "Preparing graphics \(Int(job.fraction * 100))%")
            }
        }, onExit: { [weak self] status in
            guard let self else { return }
            self.processes[id] = nil
            let quiet = self.jobs[id]?.quiet ?? false
            if !quiet { ShaderCache.shared.showProgress(id, percent: nil) }
            defer { if let current = self.library.game(id) { self.refresh(current) } }
            if let folder = self.cancelled.removeValue(forKey: id) {
                self.stopped.remove(id)
                self.jobs[id] = nil
                try? FileManager.default.removeItem(at: folder)
                self.engine.report("Graphics for \(gameName): the build was cancelled and what it had made is removed.")
                return
            }
            if self.stopped.remove(id) != nil {
                self.jobs[id] = nil
                self.engine.report("Graphics for \(gameName): paused; what is finished is kept.")
                return
            }
            if status == 0 {
                self.jobs[id] = nil
                self.engine.report("Graphics for \(gameName): ready. \(summary)")
            } else if quiet {
                self.jobs[id] = nil
                self.engine.report("Graphics for \(gameName): what the last session met was not taken in (\(problem)).")
            } else {
                var job = self.jobs[id] ?? Job()
                job.phase = .failed(problem.isEmpty ? "The preparation stopped unexpectedly (\(status)). Continue goes on from where it stopped." : problem)
                self.jobs[id] = job
                self.engine.report("Graphics for \(gameName): stopped. \(problem)")
            }
        })
        if let running {
            processes[id] = running
        } else {
            jobs[id] = quiet ? nil : Job(phase: .failed("The preparation could not be started."))
        }
    }

    /// Pause: stops now; what is finished stays and Continue goes on from there.
    func stop(_ id: String) {
        guard let process = processes[id] else { return }
        stopped.insert(id)
        let pid = process.processIdentifier
        // The script's children (the builder, the tools) first, then the script.
        _ = Shell.run("/usr/bin/pkill", ["-TERM", "-P", String(pid)])
        process.terminate()
    }

    /// Pauses every running build (the app quits).
    func stopAll() { for id in Array(processes.keys) { stop(id) } }

    /// Cancel: stops a running build and removes what the build has made for this driver.
    func cancel(_ game: Game) {
        guard let store = Self.storeURL(game, driver: game.resolvedDriver) else { return }
        if isWorking(game.id), processes[game.id] != nil {
            cancelled[game.id] = store
            stop(game.id)
        } else {
            delete(game)
        }
    }

    /// Removes the build of the game's current driver. The game's own shader files stay.
    func delete(_ game: Game) {
        guard !isWorking(game.id), let store = Self.storeURL(game, driver: game.resolvedDriver) else { return }
        jobs[game.id] = nil
        do {
            if FileManager.default.fileExists(atPath: store.path) { try FileManager.default.removeItem(at: store) }
            engine.report("Graphics for \(game.name): the build for \(DriverStore.shared.title(for: game.resolvedDriver)) is deleted.")
        } catch {
            Alerts.show("The build could not be deleted", error.localizedDescription)
        }
        sizes[store.path] = nil
        refresh(game)
    }

    /// Rebuild: from the beginning.
    func rebuild(_ game: Game) {
        guard !isWorking(game.id) else { return }
        delete(game)
        start(game)
    }

    /// A failed result is forgotten (the window closed, or Continue was pressed).
    func clear(_ id: String) {
        if !isWorking(id) { jobs[id] = nil }
    }

    #if DEBUG
    /// Debug snapshots (MGT_SNAPSHOT_OPEN=graphics…:<id>): the window in a given state, without a build.
    func showForSnapshot(_ game: Game, state: String) {
        var job = Job()
        switch state {
        case "graphics-working", "prepare-working":
            job.step = 3; job.stepText = Self.stepTitles[2]; job.done = 24800; job.total = 65481; job.skipped = 49
            job.secondsLeft = 14 * 60; job.started = Date().addingTimeInterval(-9 * 60)
            jobs[game.id] = job
        case "graphics-failed", "prepare-failed":
            job.step = 3; job.done = 39900; job.total = 65481
            job.phase = .failed("not enough free space on the game's drive: 0 GB free, about 3 GB needed. Free some space, then continue.")
            jobs[game.id] = job
        case "graphics-start", "prepare-start":
            // A real build through the app's own path (use scratch data that points at a game folder made for it).
            start(game)
        default: break
        }
        GraphicsPreparationWindow.show(game)
    }
    #endif

    // MARK: Numbers for the window

    /// Minutes a first build takes, from the measured 25 on 18 cores.
    static func estimatedMinutes(_ driver: DriverChoice) -> Int {
        let cores = Double(max(4, ProcessInfo.processInfo.activeProcessorCount))
        return max(5, Int((25.0 * 18.0 / cores / 5).rounded() * 5))
    }

    /// Space a full build needs: its pack, archives and cache file and, while building, its loose libraries and the
    /// cache parts.
    static let neededGB = 7

    static func freeGB(_ game: Game) -> Int? {
        guard let folder = gameFolder(game), let bytes = DiskSpace.free(at: folder) else { return nil }
        return Int(bytes / 1_000_000_000)
    }

    /// The game's own three shader files are in its ShaderCache folder (the build checks that they can be read).
    static func hasGameShaderFiles(_ game: Game) -> Bool {
        guard let folder = gameShaderFolder(game) else { return false }
        return ["ShaderCode.bin", "MainPipelineStates.bin", "SecondaryPipelineStates.bin"]
            .allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }
}
