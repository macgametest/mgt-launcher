import AppKit
import Darwin
import Foundation

/// What the library asks the engine to start.
struct LaunchRequest {
    var gameID: String
    var title: String
    var arguments: [String]       // launch.py arguments (without the script path)
    var driverName: String
    var customDriver: Bool
    var watchDoomCrash: Bool
    /// File name of the game's exe ("DetroitBecomeHuman.exe"): while it runs, the game is alive even
    /// with no window on screen (loading screens, Detroit loading its Metal cache).
    var exeName: String = ""
    /// The run's Wine prefix: a launcher can hand over to a game that is no child of this run.
    var prefixPath: String = ""
    /// The game folder's .exe files as Windows paths (see LaunchPlanner.folderExes): a launcher that quits leaves the game re-parented to launchd
    /// with no WINEPREFIX in its environment, so the game is found by its Windows path instead.
    var folderExeNames: Set<String> = []
    /// The game's folder as Windows paths (RunWindows.folders): its real program can be deeper than its starter.
    var gameFolders: [String] = []
    /// Extra environment for the engine only. MGT_SECRET_ARGS carries store login arguments that
    /// are appended to the game's command line and never written to a log.
    var environment: [String: String] = [:]
    /// Run a Command: no game window is expected, so its end is never reported as a failed game.
    var isInstaller = false
    /// Xbox (experimental): the game's folder. The run is `xodus-cli run <folder> xbox-launch.sh`, which fetches the
    /// licence, decrypts the program to a RAM disk and then runs launch.py with these arguments.
    var xboxFolder: String?
}

/// How a run ended.
struct LaunchOutcome {
    var gameID: String
    var title: String
    var exitCode: Int32
    var sawWindow: Bool
    var stoppedByUser: Bool
    var customDriver: Bool
    var driverName: String
    var runSeconds: Double
    var errorCount: Int
    /// Ended by Stop All.
    var forceQuit: Bool = false
    /// Lines that explain a failure: Vulkan loader / driver errors and "Cannot launch" messages.
    var problemLines: [String]
    /// The full Windows exit code, from the starter; nil without it (macOS keeps only the last byte, `exitCode`).
    var fullCode: UInt32? = nil
    var endedNormally: Bool { fullCode.map { $0 == 0 } ?? (exitCode == 0) }

    /// Never opened a window, or was gone within 30 s with an error code. Error lines don't count: games log errors
    /// while running fine. A quick quit from the game's menu ends with 0 and is no failure.
    var failed: Bool {
        guard !stoppedByUser else { return false }
        return !sawWindow || (runSeconds < 30 && !endedNormally)
    }
}

/// Log detail, chosen in Options > Logging.
enum LogDetail: String, CaseIterable, Identifiable {
    case minimal, normal, verbose

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var hint: String {
        switch self {
        case .minimal: return "Errors, and when games start and exit."
        case .normal: return "Errors, warnings and MGT Launcher's steps."
        case .verbose: return "Everything, including Wine and driver debug output. May slow games."
        }
    }
    /// launch.py --log-level
    var engineLevel: String {
        switch self {
        case .minimal: return "errors"
        case .normal: return "normal"
        case .verbose: return "verbose"
        }
    }

    static var current: LogDetail {
        LogDetail(rawValue: UserDefaults.standard.string(forKey: "logDetail") ?? "") ?? .normal
    }
}

enum LogLineKind { case error, warning, info }

/// Runs engine/launch.py with the bundled Python and turns its output into state and log lines.
@MainActor
final class Engine: ObservableObject {
    static let shared = Engine()

    /// The last status message (main window header).
    @Published var status = "Ready."
    /// Lines of the current (or last) game session, newest last (LogStore, published at most 4 times a second).
    /// Older sessions are files in Logs/Sessions.
    var sessionLines: [String] { LogStore.shared.sessionLines }
    @Published private(set) var sessionURL: URL?
    /// When the running game's session began; nil when no game runs. Trim and Clean keep everything written since.
    private(set) var sessionStarted: Date?
    /// Bytes written to this run's log file; past LogLimits.sessionBytes it stops growing.
    private var sessionBytes = 0
    private var sessionCapped = false
    /// Lines logged outside a game session (Wine setup, store tasks …), also in Logs/app.log.
    var appLines: [String] { LogStore.shared.appLines }
    @Published private(set) var runningGameID: String?
    @Published private(set) var gameWindowShown = false
    @Published var taskTitle: String?        // Wine setup, sign-in …
    @Published var wineVersion = ""
    @Published var latestWine: String?
    /// Errors logged since the log window was last shown (badge on Show Log).
    @Published var unseenErrors = 0
    /// Last run that failed, per game: shown under the tile.
    @Published var failureNote: [String: String] = [:]
    /// Set when a failed run should bring up the log window ("Open log when a game fails").
    @Published var requestLogWindow = false
    @Published private(set) var wineProcessCount = 0
    /// The Windows programs among them (games, launchers, installers), by .exe name; Wine's own helpers are not listed.
    @Published private(set) var wineProgramNames: [String] = []
    /// The same processes sorted into games, store launchers and other programs, for what the app shows (RunningNow)
    /// and for a launcher's games. What Stop All and the clean-up stop does not depend on it.
    @Published private(set) var sortedPrograms = SortedPrograms()
    private var sortingPrograms = false
    /// Only Wine's helpers have been running for 20 s, with no game, program or setup step: shown as a warning.
    @Published private(set) var wineLeftovers = false
    /// When only helpers were first seen (nil while a program runs or something starts).
    private var helpersOnlySince: Date?
    private var leftoverCleanupTried = false
    /// The run's game .exe has exited and launch.py waits for the setup to empty: helpers left now are leftovers.
    private var gameExeExited = false

    /// Settings › "Clean up after games": stop Wine's helpers left running once a game has closed (default on).
    static var cleanUpLeftovers: Bool {
        get { UserDefaults.standard.object(forKey: "cleanUpLeftovers") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "cleanUpLeftovers") }
    }

    var isBusy: Bool { runningGameID != nil || taskTitle != nil }
    /// The game slot's run is an installer, not a game.
    var runsInstaller: Bool { current?.isInstaller == true }
    /// The game slot's program has ended; its setup is not empty yet.
    var gameProgramEnded: Bool { gameExeExited }

    private var gameProcess: Process?
    private(set) var current: LaunchRequest?
    /// The Wine prefix of the game or installer running now.
    var runningPrefix: String? { current?.prefixPath }
    private var onFinish: ((LaunchOutcome) -> Void)?
    private var stoppedByUser = false
    private var forceQuitting = false
    private var problemLines: [String] = []
    private var sessionErrors = 0
    private var windowTimer: Timer?
    private var processTimer: Timer?
    private var windowGonePolls = 0
    /// Programs Wine announced in this run's setup, and those that have shown a window and still run (RunWindows).
    private var announcedPrograms: Set<Int32> = []
    private var openPrograms: Set<Int32> = []
    /// Where this run's starter writes, and what it has said so far. Nil: nothing yet, or a start without it.
    private var starterFile: URL?
    private var starter: StarterReport?
    private var launchedAt = Date.distantPast
    /// Splits, sorts and folds the game's output off the main thread (GameLogFilter).
    private let logFilter = GameLogFilter()

    init() {
        loadWineVersion()
        processTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in Engine.shared.refreshWineProcessCount() }
        }
        // Not from here: the first look needs the library, and both need the finished engine.
        Task { @MainActor in Engine.shared.refreshWineProcessCount() }
    }

    // MARK: Wine

    var wineInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: Paths.wine.appendingPathComponent("bin/wine").path)
    }

    func loadWineVersion() {
        let text = (try? String(contentsOf: Paths.wineVersionFile, encoding: .utf8)) ?? ""
        wineVersion = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Calls `then` when the bundled Wine exists; otherwise reports a broken install and stops.
    /// Each game's prefix is created by the engine on its first launch.
    func ensureWine(then continuation: @escaping () -> Void) {
        guard wineInstalled else {
            status = "The built-in Windows runtime is missing. Reinstall MGT Launcher."
            report("Wine: bundled runtime not found at \(Paths.wine.path)")
            return
        }
        continuation()
    }

    /// Asks GitHub for the newest Gcenx Wine build. Result in `latestWine`.
    func checkWineUpdate(completion: @escaping (Result<String, Error>) -> Void) {
        var latest: String?
        var failure = ""
        runTask(["--wine-latest"]) { line in
            if line.hasPrefix("latest wine ") { latest = String(line.dropFirst("latest wine ".count)) }
            if line.hasPrefix("Cannot") { failure = line }
        } onExit: { [weak self] code in
            guard let self else { return }
            if let latest, code == 0 {
                self.latestWine = latest
                completion(.success(latest))
            } else {
                completion(.failure(DriverError(failure.isEmpty ? "Could not reach GitHub to check for Wine." : failure)))
            }
        }
    }

    // MARK: Wine processes (Stop All)

    /// `program`: the Windows program's .exe name, nil for Wine's own helpers (services, explorer, winedevice …,
    /// everything run from C:\windows\) and for wineserver.
    struct WineProcess { var pid: Int32; var prefix: String; var program: String? = nil }

    /// "Z:\Games\Hogwarts\HogwartsLegacy.exe -dx12" → "HogwartsLegacy.exe"; nil for Wine's helpers.
    nonisolated static func programName(_ command: String) -> String? {
        guard let exe = command.range(of: ".exe", options: .caseInsensitive) else { return nil }
        let path = command[..<exe.upperBound]
        if path.lowercased().contains("\\windows\\") { return nil }
        let name = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init)
        return name?.lowercased() == StarterReport.program ? nil : name   // our own starter is no program of the user's
    }

    /// MGT Launcher's own Wine processes: those whose WINEPREFIX lies inside Application Support/MGT Launcher,
    /// or that run MGT Launcher's Wine binaries. Other Wine installs (CrossOver, Heroic …) never match.
    /// Every Wine setup MGT Launcher keeps: the two shared ones, old per-game `Prefixes/*`, `Separate Prefixes/*`, and
    /// the custom ones in Wine Setups.json (wherever they are).
    nonisolated static func knownPrefixes() -> [String] {
        var prefixes = [Paths.prefix.path, Paths.olderPrefix.path]
        let perGame = (try? FileManager.default.contentsOfDirectory(atPath: Paths.prefixes.path)) ?? []
        prefixes += perGame.map { Paths.prefixes.appendingPathComponent($0).path }
        let separate = Paths.support.appendingPathComponent("Separate Prefixes", isDirectory: true)
        let ownPrefixes = (try? FileManager.default.contentsOfDirectory(atPath: separate.path)) ?? []
        prefixes += ownPrefixes.filter { !$0.hasPrefix(".") }.map { separate.appendingPathComponent($0).path }
        for setup in WineSetupStore.allSetups() where !prefixes.contains(setup.url.path) { prefixes.append(setup.url.path) }
        return prefixes
    }

    /// The file a process runs (proc_pidpath), or "" when macOS doesn't say.
    nonisolated static func executablePath(_ pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
    }

    /// Every Wine MGT Launcher runs games on: the app's own and each Wine in Application Support.
    /// A game whose command line Wine rewrote shows no environment in ps; its binary's folder is then the only sign that
    /// it is ours (Fallout: New Vegas on the debug Wine was taken for a leftover and stopped, 2026-11-25).
    nonisolated static func mgtWineRoots() -> [String] {
        var roots = WineRuntimes.all().map { $0.root.path }
        // A running program's binary path is the real one: a Wine reached through a link is known by both paths.
        for root in roots {
            let real = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            if !roots.contains(real) { roots.append(real) }
        }
        return roots.map { $0 + "/" }
    }

    /// A binary of another copy of MGT Launcher's own Wine (`<copy>.app/Contents/Resources/wine/...`, a copy with this
    /// app's bundle id, open or not). A game started by another copy runs on that copy's Wine and, with its command line
    /// rewritten, shows no WINEPREFIX in ps: unknown here, it was taken for a leftover helper and "Clean up after games"
    /// stopped it ~17 s after its start (two debug builds open side by side, 2026-12-09).
    nonisolated static func isOtherMGTAppWine(_ path: String) -> Bool {
        guard let range = path.range(of: ".app/Contents/Resources/wine/") else { return false }
        let app = String(path[..<range.lowerBound]) + ".app"
        guard let own = Bundle.main.bundleIdentifier, app != Bundle.main.bundlePath else { return false }
        return Bundle(path: app)?.bundleIdentifier == own
    }

    /// A Windows program (not one of Wine's own, under \windows\) runs from any MGT Wine (any copy of the app's),
    /// whatever its setup: the last check before "Clean up after games" stops anything.
    nonisolated static func windowsProgramOnMGTWine() -> String? {
        let roots = mgtWineRoots()
        for line in Shell.run("/bin/ps", ["-axww", "-o", "pid=,command="]).output.split(separator: "\n") {
            let trimmed = line.drop { $0 == " " }
            guard let space = trimmed.firstIndex(of: " "), let pid = Int32(trimmed[..<space]),
                  let name = programName(String(trimmed[space...])) else { continue }
            let binary = executablePath(pid)
            if roots.contains(where: { binary.hasPrefix($0) }) || isOtherMGTAppWine(binary) { return name }
        }
        return nil
    }

    nonisolated static func macVKWineProcesses() -> [WineProcess] {
        // `ps -E` appends each process's environment; paths contain spaces, so match known prefixes.
        let prefixes = knownPrefixes()
        let wineRoots = mgtWineRoots()
        let text = Shell.run("/bin/ps", ["-axEww", "-o", "pid=,command="]).output
        // The command lines alone (without the environment, which can hold ".exe" too), to name each program.
        // Zombies (ended, not yet collected by their parent) are left out: they no longer run and can't be killed.
        var commands: [Int32: String] = [:]
        var zombies: Set<Int32> = []
        for line in Shell.run("/bin/ps", ["-axww", "-o", "pid=,stat=,command="]).output.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count >= 2, let pid = Int32(fields[0]) else { continue }
            if fields[1].hasPrefix("Z") { zombies.insert(pid) }
            commands[pid] = fields.count > 2 ? String(fields[2]) : ""
        }
        var found: [WineProcess] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.drop { $0 == " " }
            guard let space = trimmed.firstIndex(of: " "), let pid = Int32(trimmed[..<space]), pid != getpid(),
                  !zombies.contains(pid) else { continue }
            let rest = String(trimmed[space...]) + " "
            // The engine's own Python is not a Wine process.
            if rest.contains("/python/bin/python3") { continue }
            if let prefix = prefixes.first(where: { rest.contains("WINEPREFIX=\($0) ") }) {
                found.append(WineProcess(pid: pid, prefix: prefix, program: programName(commands[pid] ?? "")))
            } else if wineRoots.contains(where: { rest.contains($0) || executablePath(pid).hasPrefix($0) })
                        || isOtherMGTAppWine(executablePath(pid)) {
                // Wine rewrites a game's command line (Z:\…\Game.exe) and ps then shows no environment; the
                // process's binary is still MGT's wine (seen: a Hogwarts Legacy process left after its wineserver quit).
                found.append(WineProcess(pid: pid, prefix: prefixes[0], program: programName(commands[pid] ?? "")))
            }
        }
        return found
    }

    /// A Windows program other than Wine's own services still runs in this prefix.
    nonisolated static func windowsProgramRunning(prefix: String) -> Bool {
        guard !prefix.isEmpty else { return false }
        for line in Shell.run("/bin/ps", ["-axEww", "-o", "command="]).output.split(separator: "\n") {
            guard line.contains("WINEPREFIX=\(prefix) "),
                  let exe = line.range(of: ".exe", options: .caseInsensitive) else { continue }
            let program = line[..<exe.lowerBound].lowercased()
            if !program.contains("\\windows\\") { return true }
        }
        return false
    }

    func refreshWineProcessCount() {
        DispatchQueue.global(qos: .utility).async {
            let processes = Engine.macVKWineProcesses()
            let programs = Array(Set(processes.compactMap(\.program))).sorted()
            Task { @MainActor in Engine.shared.updateWineProcesses(count: processes.count, programs: programs) }
        }
        sortPrograms()
    }

    /// Off the main thread and by itself: a game's disk that answers late never holds up the count above, and no
    /// second look starts meanwhile.
    private func sortPrograms() {
        guard !sortingPrograms else { return }
        sortingPrograms = true
        let request = StoreLaunchers.programRequest()
        DispatchQueue.global(qos: .utility).async {
            let sorted = request.look()
            Task { @MainActor in
                let engine = Engine.shared
                engine.sortingPrograms = false
                if engine.sortedPrograms != sorted { engine.sortedPrograms = sorted }
            }
        }
    }

    /// Every 3 s: the counts, and whether only Wine's helpers are left. Those are stopped once after 15 s (when
    /// "Clean up after games" is on) and shown as a warning from 20 s. Never while a setup step runs, a game starts,
    /// or a run's game has not exited yet (a setup being prepared has only helpers for a while).
    private func updateWineProcesses(count: Int, programs: [String]) {
        if wineProcessCount != count { wineProcessCount = count }
        if wineProgramNames != programs { wineProgramNames = programs }
        // Never while a store launcher is open (LauncherSessions): the clean-up ends every setup's Wine session, the
        // launcher's too, and its programs are not always seen here (found 2026-11-28 with a test launcher).
        let quiet = taskTitle == nil && Launcher.shared.startingGameID == nil && (runningGameID == nil || gameExeExited)
            && LauncherSessions.shared.open.isEmpty
        if count > 0 && programs.isEmpty && quiet {
            helpersOnlySince = helpersOnlySince ?? Date()
        } else {
            helpersOnlySince = nil
            leftoverCleanupTried = false
        }
        let waited = helpersOnlySince.map { Date().timeIntervalSince($0) } ?? 0
        if waited >= 15, !leftoverCleanupTried, Self.cleanUpLeftovers {
            leftoverCleanupTried = true
            cleanUpLeftovers(count: count)
        }
        let leftovers = waited >= 20
        if wineLeftovers != leftovers { wineLeftovers = leftovers }
    }

    /// Wine's helpers left with no Windows program anywhere: stopped as Stop All does, without the question.
    /// A run still waiting for its setup to empty then ends with the game's own exit code (not "stopped").
    private func cleanUpLeftovers(count: Int) {
        let closed = current.map { "\($0.title) has closed; " } ?? ""
        DispatchQueue.global(qos: .utility).async {
            if let program = Engine.windowsProgramOnMGTWine() {
                Task { @MainActor in Engine.shared.report("Clean up: \(program) still runs, nothing stopped") }
                return
            }
            Task { @MainActor in
                Engine.shared.report("\(closed)stopping \(count) Wine process\(count == 1 ? "" : "es") left over (Settings › Clean up after games)")
            }
            let (left, stuck) = Engine.stopWineEverywhere()
            Task { @MainActor in
                let engine = Engine.shared
                if !stuck.isEmpty {
                    engine.report("Clean up: \(stuck.count) Wine process\(stuck.count == 1 ? "" : "es") could not be stopped")
                } else {
                    engine.report("Clean up: done\(left.isEmpty ? "" : ", \(left.count) force-quit")")
                }
                engine.refreshWineProcessCount()
            }
        }
    }

    /// `wineserver -k` for every Wine setup, then SIGKILL for MGT's Wine processes left after 3 s. Returns those
    /// force-quit and those still there a second later.
    nonisolated static func stopWineEverywhere() -> (left: [WineProcess], stuck: [WineProcess]) {
        let prefixes = Set(knownPrefixes()).filter { FileManager.default.fileExists(atPath: $0) }
        for prefix in prefixes {
            // Each setup's own Wine: a wineserver of another Wine version cannot talk to the one running there.
            let wineserver = WineRuntimes.root(forPrefix: URL(fileURLWithPath: prefix, isDirectory: true))
                .appendingPathComponent("bin/wineserver").path
            guard FileManager.default.isExecutableFile(atPath: wineserver) else { continue }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: wineserver)
            process.arguments = ["-k"]
            var environment = ProcessInfo.processInfo.environment
            environment["WINEPREFIX"] = prefix
            environment["WINEDEBUG"] = "-all"
            process.environment = environment
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
        // Wait for the programs to end (up to 3 s), checking every 0.2 s: with nothing running this ends at once.
        let left = waitForWineProcesses(upTo: 3)
        for process in left { kill(process.pid, SIGKILL) }
        let stuck = left.isEmpty ? [] : waitForWineProcesses(upTo: 1)
        return (left, stuck)
    }

    /// The app's own child processes still running: the engine's Python for a game, a store launcher or a setup, and
    /// store tools. Zombies and the `ps` of this very look are left out.
    nonisolated static func childProcesses() -> [Int32] {
        let me = getpid()
        var found: [Int32] = []
        for line in Shell.run("/bin/ps", ["-axo", "pid=,ppid=,stat=,comm="]).output.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count == 4, let pid = Int32(fields[0]), Int32(fields[1]) == me,
                  !fields[2].hasPrefix("Z"), fields[3] != "/bin/ps", fields[3] != "ps" else { continue }
            found.append(pid)
        }
        return found
    }

    /// The last step of a quit, after Stop All (or alone when nothing was asked): the app's own child processes get
    /// SIGTERM (an engine run then stops its own Wine), SIGKILL after 2 s; then MGT's Wine processes still left get
    /// SIGKILL. Nothing the app started outlives it. Returns the line for the log.
    nonisolated static func endEverythingForQuit() -> String {
        var children = childProcesses()
        let asked = children.count
        for pid in children { kill(pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(2)
        while !children.isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            children = childProcesses()
        }
        for pid in children { kill(pid, SIGKILL) }
        // An engine's own `wineserver -k` may still be ending its programs: up to 2 s, then the rest are killed.
        let left = waitForWineProcesses(upTo: 2)
        for process in left { kill(process.pid, SIGKILL) }
        let stuck = left.isEmpty ? [] : waitForWineProcesses(upTo: 1)
        var parts: [String] = []
        if asked > 0 { parts.append("\(asked) helper\(asked == 1 ? "" : "s") ended" + (children.isEmpty ? "" : ", \(children.count) force-quit")) }
        if !left.isEmpty { parts.append("\(left.count) Windows program\(left.count == 1 ? "" : "s") force-quit") }
        if !stuck.isEmpty { parts.append("\(stuck.count) could not be stopped: " + stuck.map { processName($0.pid) }.joined(separator: ", ")) }
        return parts.isEmpty ? "Quit: nothing left running" : "Quit: " + parts.joined(separator: "; ")
    }

    /// The Wine processes of one setup (their WINEPREFIX), from the same list Stop All uses.
    nonisolated static func wineProcesses(in prefix: URL) -> [WineProcess] {
        let path = prefix.standardizedFileURL.path
        return macVKWineProcesses().filter { URL(fileURLWithPath: $0.prefix).standardizedFileURL.path == path }
    }

    /// `wineserver -k` for one setup (with its own Wine), then SIGKILL for its programs left after 5 s. Returns those
    /// still there a second later. Other setups are not touched.
    nonisolated static func stopWine(in prefix: URL) -> [WineProcess] {
        let wineserver = WineRuntimes.root(forPrefix: prefix).appendingPathComponent("bin/wineserver").path
        if FileManager.default.isExecutableFile(atPath: wineserver) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: wineserver)
            process.arguments = ["-k"]
            var environment = ProcessInfo.processInfo.environment
            environment["WINEPREFIX"] = prefix.path
            environment["WINEDEBUG"] = "-all"
            process.environment = environment
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
        func left(upTo seconds: Double) -> [WineProcess] {
            let deadline = Date().addingTimeInterval(seconds)
            var found = wineProcesses(in: prefix)
            while !found.isEmpty && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.2)
                found = wineProcesses(in: prefix)
            }
            return found
        }
        let remaining = left(upTo: 5)
        for process in remaining { kill(process.pid, SIGKILL) }
        return remaining.isEmpty ? [] : left(upTo: 1)
    }

    /// Stop All: `wineserver -k` for every Wine setup (whatever was found running, so a hung process that
    /// was not seen is stopped too), then SIGKILL for MGT's Wine processes left after 3 s, then a last check.
    /// MGT's Wine processes still running after up to `seconds`, checked every 0.2 s (empty as soon as none are left).
    nonisolated static func waitForWineProcesses(upTo seconds: Double) -> [WineProcess] {
        let deadline = Date().addingTimeInterval(seconds)
        var left = macVKWineProcesses()
        while !left.isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
            left = macVKWineProcesses()
        }
        return left
    }

    func stopAllGames(completion: (() -> Void)? = nil) {
        let processes = Self.macVKWineProcesses()
        report("Stop All: \(processes.count) Windows program\(processes.count == 1 ? "" : "s") found")
        stoppedByUser = runningGameID != nil
        forceQuitting = runningGameID != nil
        endGameProcess()
        status = "Stopping all…"
        DispatchQueue.global(qos: .userInitiated).async {
            let (left, stuck) = Engine.stopWineEverywhere()
            let names = stuck.map { Engine.processName($0.pid) }
            Task { @MainActor in
                let engine = Engine.shared
                engine.report("Stop All: done\(left.isEmpty ? "" : ", \(left.count) force-quit")")
                if stuck.isEmpty {
                    engine.status = processes.isEmpty ? "Nothing was running. Wine setups are cleaned up." : "All stopped."
                } else {
                    for (process, name) in zip(stuck, names) {
                        engine.report("Stop All: \(name) (pid \(process.pid)) could not be stopped")
                    }
                    engine.status = "\(stuck.count) program\(stuck.count == 1 ? "" : "s") could not be stopped. Restart your Mac if the game window stays."
                }
                engine.refreshWineProcessCount()
                completion?()
            }
        }
    }

    nonisolated static func processName(_ pid: Int32) -> String {
        let name = Shell.run("/bin/ps", ["-p", "\(pid)", "-o", "comm="]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "A Windows program" : (name as NSString).lastPathComponent
    }

    // MARK: Launch

    func launch(_ request: LaunchRequest, onFinish: @escaping (LaunchOutcome) -> Void) {
        guard runningGameID == nil, taskTitle == nil else { return }
        ensureWine { [weak self] in
            self?.start(request, onFinish: onFinish)
        }
    }

    private func start(_ request: LaunchRequest, onFinish: @escaping (LaunchOutcome) -> Void) {
        guard runningGameID == nil else { return }
        current = request
        self.onFinish = onFinish
        runningGameID = request.gameID
        gameWindowShown = false
        stoppedByUser = false
        problemLines = []
        sessionErrors = 0
        windowGonePolls = 0
        announcedPrograms = []
        openPrograms = []
        starterFile = request.isInstaller ? nil : StarterReport.newFile(title: request.title)
        starter = nil
        launchedAt = Date()
        // Only the last run's problem shows in the library: a new game run clears every note.
        if !request.isInstaller { failureNote.removeAll() }
        let monitor = request.arguments.firstIndex(of: "--virtual-monitor").map { " on a virtual monitor of \(request.arguments[$0 + 1])" } ?? ""
        status = "\(request.title) is loading\(monitor). The window can take a minute to appear."
        startSession(request)

        var request = request
        if let starterFile { request.environment["MGT_STARTER_REPORT"] = starterFile.path }
        var arguments = [Paths.engineScript.path] + request.arguments + ["--log-level", LogDetail.current.engineLevel]
        var process = Process()
        configurePython(process, arguments: arguments, extra: request.environment)
        if let folder = request.xboxFolder {
            // launch.py's arguments travel as JSON to Resources/xbox/xbox-launch.sh, which Xodus calls.
            let planned = Array(arguments.dropFirst())
            let json = (try? JSONSerialization.data(withJSONObject: planned)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            var extra = request.environment
            extra["MGT_XBOX_LAUNCH_ARGS"] = json
            extra["MGT_SUPPORT"] = Paths.support.path
            extra["MGT_LOGS"] = Paths.logs.path
            extra["PYTHONDONTWRITEBYTECODE"] = "1"
            extra["MGT_APP_PID"] = "\(getpid())"
            process = XboxSupport.process(XboxSupport.cli, ["run", folder, XboxSupport.launchScript.path], extra: extra)
        }
        let filter = logFilter
        let detail = LogDetail.current
        let runner = ProcessRunner(process) { text in
            filter.consume(text, detail: detail) { items in Task { @MainActor in self.applyLog(items) } }
        } onExit: { code in
            // The last partial line first, then the end of the run, in that order.
            filter.consume("\n", detail: detail) { items in Task { @MainActor in self.applyLog(items) } }
            filter.afterPending { Task { @MainActor in self.finish(code: code) } }
        }
        do {
            try runner.start()
        } catch {
            runningGameID = nil
            sessionStarted = nil
            current = nil
            status = "Cannot start: \(error.localizedDescription)"
            report("Cannot start the engine: \(error.localizedDescription)")
            return
        }
        gameProcess = process
        windowTimer?.invalidate()
        windowTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in self.pollGameWindow() }
        }
    }

    /// Ends the run's process. An Xbox run's is xodus-cli: SIGINT, its own Ctrl-C path, which stops the game and
    /// removes the RAM disk with the decrypted program (SIGTERM would leave the disk attached).
    private func endGameProcess() {
        if current?.xboxFolder != nil { gameProcess?.interrupt() } else { gameProcess?.terminate() }
    }

    func stop() {
        guard runningGameID != nil else { return }
        stoppedByUser = true
        if let current { status = "\(current.title) stopped." }
        endGameProcess()
    }

    private func finish(code: Int32) {
        windowTimer?.invalidate()
        windowTimer = nil
        guard let request = current else { return }
        let seconds = Date().timeIntervalSince(launchedAt)
        if let starterFile { take(StarterReport.read(starterFile), of: request) }
        let fullCode = starter?.exitCode
        // The starter also knows a window that came and went between two looks.
        if starter?.everWindow == true { gameWindowShown = true }
        let codeText = fullCode.map(StarterReport.text) ?? "\(code)"
        let outcome = LaunchOutcome(
            gameID: request.gameID, title: request.title, exitCode: code, sawWindow: gameWindowShown,
            stoppedByUser: stoppedByUser, customDriver: request.customDriver, driverName: request.driverName,
            runSeconds: seconds, errorCount: sessionErrors, forceQuit: forceQuitting, problemLines: problemLines, fullCode: fullCode
        )
        forceQuitting = false
        let duration = Self.duration(seconds)
        if request.isInstaller {
            status = stoppedByUser ? "\(request.title) stopped." : "\(request.title) finished (exit \(code))."
        } else if outcome.failed {
            let what = sessionErrors > 0 ? "with errors" : (outcome.endedNormally ? "" : "with exit code \(codeText)")
            // A missing Windows library is not a graphics problem: name it instead of suggesting other graphics.
            let missing = problemLines.lazy.compactMap { line -> String? in
                guard let range = line.range(of: #"Library \S+ \(which is needed"#, options: .regularExpression) else { return nil }
                return line[range].split(separator: " ").dropFirst().first.map(String.init)
            }.first
            let note = missing.map { "Missing \($0)." } ?? (gameWindowShown ? "Quit after \(duration). Try other graphics." : "Didn't start. Try other graphics.")
            failureNote[request.gameID] = note
            status = "\(request.title): \(note.lowercasedFirst)"
            writeSession("── \(request.title) quit after \(duration) \(what) (exit \(codeText)). " + (missing.map { "It needs \($0), which is not installed." } ?? "\(request.driverName) may not suit this game: try other graphics in its window."), kind: .warning)
            if UserDefaults.standard.object(forKey: "openLogOnFailure") as? Bool ?? true {
                requestLogWindow = true
            }
        } else if !stoppedByUser {
            status = "\(request.title) closed after \(duration)."
        }
        writeSession("── \(request.title) ended after \(duration), exit \(codeText)\(gameWindowShown ? "" : ", no game window was seen")", kind: .info)
        // Run with Trace: the run's session log goes into its trace folder too (launch.py names the folder).
        if request.arguments.contains("--trace") || request.arguments.contains("--log-run"),
           let folder = request.arguments.contains("--trace") ? RunPresets.trace.lastFolder : RunPresets.log.lastFolder,
           let sessionURL {
            DispatchQueue.global(qos: .background).async {
                try? FileManager.default.copyItem(at: sessionURL, to: folder.appendingPathComponent("session.log"))
            }
        }
        runningGameID = nil
        sessionStarted = nil
        gameWindowShown = false
        gameProcess = nil
        current = nil
        SetupPreparation.shared.gameShows()
        refreshWineProcessCount()
        let callback = onFinish
        onFinish = nil
        callback?(outcome)
    }

    static func duration(_ seconds: Double) -> String {
        seconds < 90 ? "\(Int(seconds)) s" : "\(Int(seconds / 60)) min"
    }

    private var polling = false

    /// Once a second during a game. The process and window checks (ps, the window list) run on a background queue;
    /// only their result comes back to the main thread, so the app never waits on them.
    private func pollGameWindow() {
        guard !polling, let request = current, let process = gameProcess, process.isRunning else { return }
        if request.watchDoomCrash, doomCrashedSinceLaunch(prefix: request.arguments) {
            status = "\(request.title) crashed while opening."
            writeSession("\(request.title) wrote a crash report; stopping it.", kind: .error)
            stop()
            return
        }
        let pid = process.processIdentifier, shown = gameWindowShown, started = launchedAt
        let announced = announcedPrograms, before = openPrograms, starterFile = starterFile
        polling = true
        DispatchQueue.global(qos: .utility).async {
            let known = Engine.runProcesses(root: pid, prefix: request.prefixPath, exeNames: request.folderExeNames)
            let look = RunWindows.look(known: known, announced: announced, folders: request.gameFolders, before: before,
                                        owners: RunWindows.owners(), running: RunWindows.running())
            let visible = look.visible
            // No window, but the game's exe still runs (loading), or a launcher handed over to the game and quit.
            let alive = visible || !shown || !look.open.isEmpty
                || (!request.exeName.isEmpty && Engine.processRunning(named: request.exeName, under: pid))
                || Engine.windowsProgramRunning(prefix: request.prefixPath) || !Engine.programs(named: request.folderExeNames).isEmpty
            // The starter's word comes first; the looks above are for a start without it, and for a program that left it.
            let report = starterFile.flatMap(StarterReport.read)
            let state = report?.state(seen: visible, inFolder: !look.open.isEmpty,
                                      named: !Engine.programs(named: request.folderExeNames).isEmpty)
            Task { @MainActor in
                let engine = Engine.shared
                engine.polling = false
                guard engine.current?.gameID == request.gameID, engine.launchedAt == started else { return }
                engine.openPrograms = look.open
                engine.take(report, of: request)
                engine.applyPoll(request, visible: state?.visible ?? visible, alive: state?.alive ?? alive)
            }
        }
    }

    /// Wine's word that a program is about to show its first window (WineActivation): it belongs to this run when its setup
    /// is the run's. A launcher's own session is not the run and is left alone.
    func wineProgramAnnounced(pid: Int32, prefix: String) {
        guard let current, RunWindows.sameSetup(prefix, current.prefixPath) else { return }
        announcedPrograms.insert(pid)
    }

    /// What the starter has said since the last look: into the log, and the game's end when its last program has ended.
    private func take(_ report: StarterReport?, of request: LaunchRequest) {
        guard let report, report.follows else { return }
        for line in report.news(since: starter) { writeSession("Starter: \(line)", kind: .info) }
        if starter == nil, !gameWindowShown { status = "\(request.title) has started. Its window can take a minute to appear." }
        starter = report
        gameExeExited = report.done
    }

    private func applyPoll(_ request: LaunchRequest, visible: Bool, alive: Bool) {
        if visible {
            if !gameWindowShown {
                gameWindowShown = true
                SetupPreparation.shared.gameShows()
                status = "\(request.title) is running."
                writeSession("\(request.title) window is open (\(Int(Date().timeIntervalSince(launchedAt))) s)", kind: .info)
            }
            windowGonePolls = 0
            return
        }
        guard gameWindowShown else { return }
        if alive {
            windowGonePolls = 0
            return
        }
        windowGonePolls += 1
        if windowGonePolls >= 6 {
            status = "\(request.title) closed."
            stoppedByUser = true
            endGameProcess()
        }
    }

    /// Processes anywhere whose command is one of these Windows paths (drive letter left out, "…\\falloutnv.exe"). Wine
    /// shows a program's Windows path as its command, so this finds a game that is no child of the run.
    nonisolated static func programs(named exeNames: Set<String>) -> Set<Int32> {
        guard !exeNames.isEmpty else { return [] }
        var found: Set<Int32> = []
        for line in Shell.run("/bin/ps", ["-axww", "-o", "pid=,command="]).output.split(separator: "\n") {
            let trimmed = line.drop { $0 == " " }
            guard let space = trimmed.firstIndex(of: " "), let pid = Int32(trimmed[..<space]) else { continue }
            let command = trimmed[space...].trimmingCharacters(in: .whitespaces).lowercased()
            guard command.contains(":\\") || command.hasPrefix("\\") else { continue }
            if exeNames.contains(where: { command.hasSuffix($0) || command.contains($0 + " ") }) { found.insert(pid) }
        }
        return found
    }

    /// Whether a process running `exeName` (Wine shows the Windows path as its command) is in the run's family.
    nonisolated static func processRunning(named exeName: String, under root: Int32) -> Bool {
        let family = processFamily(of: root)
        let text = Shell.run("/bin/ps", ["-axww", "-o", "pid=,command="]).output
        let needle = exeName.lowercased()
        for line in text.split(separator: "\n") {
            let trimmed = line.drop { $0 == " " }
            guard let space = trimmed.firstIndex(of: " "), let pid = Int32(trimmed[..<space]), family.contains(pid) else { continue }
            if trimmed[space...].lowercased().contains(needle) { return true }
        }
        return false
    }

    /// The processes the run is known to own: its family, and any process in its Wine prefix: a game started by a launcher
    /// that has quit (or re-launched by itself) is no longer a child of this run.
    nonisolated static func runProcesses(root: Int32, prefix: String = "", exeNames: Set<String> = []) -> Set<Int32> {
        var pids = processFamily(of: root)
        if !prefix.isEmpty { pids.formUnion(macVKWineProcesses().filter { $0.prefix == prefix }.map(\.pid)) }
        return pids.union(programs(named: exeNames))
    }

    /// The first game window owned by the run, for screenshots taken by a shell in tests.
    func gameWindowID() -> CGWindowID? {
        guard let process = gameProcess else { return nil }
        let pids = Self.processFamily(of: process.processIdentifier)
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in list {
            guard let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pids.contains(pid),
                  let number = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            return number
        }
        return nil
    }

    nonisolated private static func processFamily(of root: Int32) -> Set<Int32> {
        let text = Shell.run("/bin/ps", ["-ax", "-o", "pid=,ppid="]).output
        var children: [Int32: [Int32]] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int32(fields[0]), let parent = Int32(fields[1]) else { continue }
            children[parent, default: []].append(pid)
        }
        var seen: Set<Int32> = []
        var queue = [root]
        while let pid = queue.popLast() {
            if !seen.insert(pid).inserted { continue }
            queue.append(contentsOf: children[pid] ?? [])
        }
        return seen
    }

    private func doomCrashedSinceLaunch(prefix arguments: [String]) -> Bool {
        guard let index = arguments.firstIndex(of: "--prefix"), index + 1 < arguments.count else { return false }
        let users = URL(fileURLWithPath: arguments[index + 1]).appendingPathComponent("drive_c/users", isDirectory: true)
        let children = (try? FileManager.default.contentsOfDirectory(at: users, includingPropertiesForKeys: nil)) ?? []
        for child in children where child.lastPathComponent != "Public" {
            let folder = child.appendingPathComponent("Saved Games/id Software/DOOM/base", isDirectory: true)
            let files = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files where file.lastPathComponent.hasPrefix("Crash.") && file.pathExtension == "html" {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if modified > launchedAt { return true }
            }
        }
        return false
    }

    // MARK: Engine tasks

    /// Runs launch.py with arguments; lines arrive on the main actor. The process is returned for a task that can
    /// be stopped (terminate() lets the engine stop its Wine programs).
    @discardableResult
    func runTask(_ arguments: [String], environment: [String: String] = [:],
                 onLine: @escaping (String) -> Void, onExit: @escaping (Int32) -> Void) -> Process? {
        let process = Process()
        configurePython(process, arguments: [Paths.engineScript.path] + arguments, extra: environment)
        return run(process, onLine: onLine, onExit: onExit)
    }

    /// Runs any helper (Legendary, gogdl via the engine) and delivers its output line by line.
    @discardableResult
    func run(_ process: Process, onLine: @escaping (String) -> Void, onExit: @escaping (Int32) -> Void) -> Process? {
        let buffer = LineBuffer()
        let runner = ProcessRunner(process) { text in
            let lines = buffer.take(text)
            guard !lines.isEmpty else { return }
            Task { @MainActor in lines.forEach(onLine) }
        } onExit: { code in
            let rest = buffer.take("\n")
            Task { @MainActor in
                rest.forEach(onLine)
                onExit(code)
            }
        }
        do {
            try runner.start()
            return process
        } catch {
            report("Cannot start \(process.executableURL?.lastPathComponent ?? "a helper"): \(error.localizedDescription)")
            onExit(-1)
            return nil
        }
    }

    /// `-B` and PYTHONDONTWRITEBYTECODE keep Python from writing __pycache__ into the signed bundle.
    private func configurePython(_ process: Process, arguments: [String], extra: [String: String] = [:]) {
        process.executableURL = Paths.python
        process.arguments = ["-B"] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["MGT_SUPPORT"] = Paths.support.path
        environment["MGT_LOGS"] = Paths.logs.path
        // The engine stops its Wine by itself when this app is gone (a crash, a force-quit): launch.py's
        // stop_when_app_is_gone.
        environment["MGT_APP_PID"] = "\(getpid())"
        // The variables of the setup this call works on (Battle.net's MGT_BATTLENET_WINE=1), for every Wine it starts;
        // the caller's own values win.
        for (key, value) in WineRuntimes.variables(forArguments: arguments) { environment[key] = value }
        // Never pass the debug OS override on to Wine or the game.
        for (key, value) in extra { environment[key] = value }
        // The Wine of the setup this call works on (WineRuntimes), unless the caller chose one.
        if environment["MGT_WINE_ROOT"]?.isEmpty ?? true {
            let root = WineRuntimes.root(forArguments: arguments)
            if root.standardizedFileURL.path != Paths.wine.standardizedFileURL.path { environment["MGT_WINE_ROOT"] = root.path }
        }
        process.environment = environment
    }

    // MARK: Log

    /// A MGT Launcher message outside the game's own output. Goes to the current session when a game runs,
    /// otherwise to the app log.
    func report(_ text: String) {
        let line = text.hasPrefix("log ") ? String(text.dropFirst(4)) : text
        let kind = Self.kind(of: line)
        if current != nil {
            writeSession(line, kind: kind)
        } else {
            LogStore.shared.appendApp(Self.stamp() + line)
            Self.append(Self.stamp() + line + "\n", to: Paths.appLog)
            if kind == .error { unseenErrors += 1 }
        }
    }

    func clearCurrentLog() {
        LogStore.shared.clearSession()
        LogStore.shared.clearApp()
        unseenErrors = 0
    }

    private func startSession(_ request: LaunchRequest) {
        logFilter.reset()
        gameExeExited = false
        LogStore.shared.clearSession()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        // The chosen Logs folder's disk may have come or gone since the last game: one check.
        if let note = LogFolder.resolve() { report(note) }
        let url = Paths.sessions.appendingPathComponent(LogFolder.safeName("\(formatter.string(from: Date())) \(request.title)") + ".log")
        LogFiles.shared.append("", to: url)   // made on the log writer's thread, never on the main thread
        sessionURL = url
        sessionStarted = Date()
        sessionBytes = 0
        sessionCapped = false
        LogFiles.shared.trim(Paths.appLog, limit: LogLimits.appLogBytes)
        writeSession("── \(request.title) · \(request.driverName) · \(Date().formatted(date: .abbreviated, time: .standard)) · log detail \(LogDetail.current.title)", kind: .info)
        Self.pruneSessions()
    }

    private func writeSession(_ line: String, kind: LogLineKind) {
        LogStore.shared.appendSession(line)
        if kind == .error {
            unseenErrors += 1
            if current != nil { sessionErrors += 1 }
        }
        guard let sessionURL, !sessionCapped else { return }
        sessionBytes += line.utf8.count + 1
        if sessionBytes > LogLimits.sessionBytes {
            // One run's log stops growing here; the Log window still shows the live output.
            sessionCapped = true
            Self.append("── This log reached \(LogLimits.sessionBytes >> 20) MB and stops here (the Log window still shows what follows).\n", to: sessionURL)
            return
        }
        Self.append(line + "\n", to: sessionURL)
    }

    /// Lines the filter kept (or that explain a failure, or set the status), on the main thread.
    private func applyLog(_ items: [GameLogFilter.Item]) {
        for item in items {
            if let text = item.status {
                // A game's own first-start steps: shown in the Preparing window, not the status bar.
                if text == "first-start shaders" { SetupPreparation.shared.preparesShaders(); continue }
                if text.hasPrefix("first-start ") { SetupPreparation.shared.firstStart(text.hasSuffix("begin")); continue }
                status = text; continue
            }
            // launch.py's "<time>s Game.exe exited <code>": from now on, helpers left alone are leftovers.
            // The starter knows better: a small launcher that ends is not the game's end.
            if current != nil, starter == nil, item.line.range(of: #"\.exe exited -?\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                gameExeExited = true
            }
            if item.explains, current != nil {
                problemLines.append(item.line)
                if problemLines.count > 40 { problemLines.removeFirst() }
            }
            if item.write { writeSession(item.line, kind: item.kind) }
        }
    }

    /// Appends on a background queue that keeps the file open (it was opened and closed per line on the main thread,
    /// which kept the app busy when a game logged thousands of lines a second).
    static func append(_ text: String, to url: URL) {
        LogFiles.shared.append(text, to: url)
    }

    /// Keeps the newest 100 session logs, and of those only as many as fit the size limit (Settings › Logging):
    /// the oldest go first; the newest (the run starting now) always stays.
    nonisolated static func pruneSessions() {
        let limit = LogLimits.totalBytes
        DispatchQueue.global(qos: .utility).async {
            let files = ((try? FileManager.default.contentsOfDirectory(at: Paths.sessions, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
                .filter { $0.pathExtension == "log" }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
            var total = 0
            for (index, file) in files.enumerated() {
                total += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if index >= 100 || (index > 0 && total > limit) { try? FileManager.default.removeItem(at: file) }
            }
        }
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss "
        return formatter.string(from: Date())
    }

    nonisolated static func isNoise(_ text: String) -> Bool {
        let folded = text.lowercased()
        return ["chainsawkill", "chroma", "pluginisplaying", "openanimation", "pluginplayanimation",
                "plugin is not initialized", "chromasdkplugin", "libmtlhud", "frame-interval"]
            .contains { folded.contains($0) }
    }

    nonisolated static func isProblem(_ text: String) -> Bool { kind(of: text) == .error }

    nonisolated static func kind(of text: String) -> LogLineKind {
        let folded = text.lowercased()
        if folded.contains(" exited ") || folded.hasSuffix(" exited") {
            if let tail = folded.split(separator: " ").last, let code = Int(tail) { return code == 0 ? .info : .error }
        }
        if folded.contains("mvk-warn") || folded.contains(":warn:") || folded.contains("warning") || folded.contains(":fixme:") {
            return .warning
        }
        if ["cannot", "failed", "not found", "is missing", "were not used", "error", "exception", "not saved", "did not load"]
            .contains(where: { folded.contains($0) }) {
            return .error
        }
        return .info
    }

    /// Lines worth showing in a "the driver did not load" alert.
    nonisolated static func explainsFailure(_ text: String) -> Bool {
        let folded = text.lowercased()
        // Wine's startup messages in every launch, working ones too (Bluetooth and USB services): not a game's failure,
        // although "driver" would match them.
        if folded.contains("winebth") || folded.contains("wineusb") { return false }
        // .NET's optimization service (installed with Unreal's prerequisites) fails to start at every launch: not the game.
        if folded.contains("microsoft.net\\\\framework") || folded.contains("mscorsvw") || folded.contains("clr_optimization") {
            return false
        }
        // Crashes inside Wine or the emulator explain a game that ended without a window.
        if folded.contains("nested exception") || folded.contains("stack overflow") || folded.contains("unhandled exception")
            || folded.contains("page fault") { return true }
        return folded.contains("loader") || folded.contains("vulkan") || folded.contains("icd") || folded.contains("mvk")
            || folded.contains("dlopen") || folded.contains("cannot launch") || folded.contains("driver")
            || folded.contains("shader") || folded.contains("pipeline")
            || folded.contains("image not found") || folded.contains("library not loaded")
    }
}

extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}

final class LineBuffer: @unchecked Sendable {
    private var text = ""
    private let lock = NSLock()

    func take(_ chunk: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        text += chunk.replacingOccurrences(of: "\r", with: "\n")
        var lines: [String] = []
        while let newline = text.firstIndex(of: "\n") {
            let line = text[..<newline].trimmingCharacters(in: .whitespacesAndNewlines)
            text = String(text[text.index(after: newline)...])
            if !line.isEmpty { lines.append(line) }
        }
        return lines
    }
}

/// Runs a process with stdout+stderr on one pipe. `onExit` comes after the process ended and its
/// output was read to the end, so no line is lost.
final class ProcessRunner: @unchecked Sendable {
    private let process: Process
    private let pipe = Pipe()
    private let onData: (String) -> Void
    private let onExit: (Int32) -> Void
    private let lock = NSLock()
    private var reachedEnd = false
    private var exitCode: Int32?
    private var reported = false

    init(_ process: Process, onData: @escaping (String) -> Void, onExit: @escaping (Int32) -> Void) {
        self.process = process
        self.onData = onData
        self.onExit = onExit
    }

    func start() throws {
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                lock.lock(); reachedEnd = true; lock.unlock()
                reportIfDone()
            } else {
                onData(String(decoding: data, as: UTF8.self))
            }
        }
        process.terminationHandler = { [self] ended in
            lock.lock(); exitCode = ended.terminationStatus; lock.unlock()
            // Wine children can keep the pipe open after the engine exits. Do not wait for them forever.
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [self] in
                lock.lock(); reachedEnd = true; lock.unlock()
                reportIfDone()
            }
            reportIfDone()
        }
        try process.run()
    }

    private func reportIfDone() {
        lock.lock()
        guard reachedEnd, let code = exitCode, !reported else {
            lock.unlock()
            return
        }
        reported = true
        lock.unlock()
        onExit(code)
    }
}


/// A game's output, line by line, off the main thread: noise dropped, Log detail applied, repeats folded. A game can
/// write tens of thousands of lines a second (Space Marine: one Wine keyboard warning, 10 million lines in 4 minutes);
/// done on the main thread that froze the app for minutes. Lines that differ only in numbers (timestamps, addresses,
/// key codes) count as one pattern: after `patternLimit` of them the rest are left out of the log, with one note.
final class GameLogFilter: @unchecked Sendable {
    struct Item: Sendable {
        var line: String
        var kind: LogLineKind
        var status: String?
        var explains = false
        var write = false
    }

    static let patternLimit = 50
    private let queue = DispatchQueue(label: "com.mgt.gamelog", qos: .utility)
    private var remainder = ""
    private var seen: [String: Int] = [:]
    private var patterns: [String: Int] = [:]

    func reset() { queue.sync { remainder = ""; seen = [:]; patterns = [:] } }

    func consume(_ text: String, detail: LogDetail, deliver: @escaping @Sendable ([Item]) -> Void) {
        queue.async { [self] in
            let items = filter(text, detail: detail)
            if !items.isEmpty { deliver(items) }
        }
    }

    /// Runs `work` after every chunk handed in before it.
    func afterPending(_ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }

    private func filter(_ text: String, detail: LogDetail) -> [Item] {
        remainder += text
        let ended = text.hasSuffix("\n") || text.hasSuffix("\r")
        var parts = remainder.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        remainder = ended ? "" : (parts.popLast() ?? "")
        var items: [Item] = []
        for raw in parts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !Engine.isNoise(trimmed) else { continue }
            if trimmed.hasPrefix("status ") {
                items.append(Item(line: trimmed, kind: .info, status: String(trimmed.dropFirst("status ".count))))
                continue
            }
            let line = trimmed.hasPrefix("log ") ? String(trimmed.dropFirst(4)) : trimmed
            // Launcher lines ("──", "log ...") are never folded by pattern.
            let pattern = line.hasPrefix("──") || trimmed.hasPrefix("log ") ? nil : Self.pattern(of: line)
            var patternCount = 0
            if let pattern {
                patternCount = (patterns[pattern] ?? 0) + 1
                patterns[pattern] = patternCount
                if patterns.count > 20_000 { patterns.removeAll() }
                if patternCount > Self.patternLimit { continue }
            }
            let kind = Engine.kind(of: line)
            var item = Item(line: line, kind: kind)
            item.explains = kind == .error && Engine.explainsFailure(line)
            var shown = true
            switch detail {
            case .verbose: break
            case .minimal: shown = kind == .error || line.hasPrefix("──") || line.contains("starting ") || line.contains(" exited ")
            case .normal: shown = kind != .info || trimmed.hasPrefix("log ")
            }
            if shown {
                let count = (seen[line] ?? 0) + 1
                seen[line] = count
                if seen.count > 4_000 { seen.removeAll() }
                if count == 1 || (count == 2 && detail == .verbose) {
                    item.write = true
                    if count == 2 { item.line = line + " (repeating)" }
                }
                if item.write, patternCount == Self.patternLimit {
                    item.line += " (repeating: more lines like this are left out of the log)"
                }
            }
            if item.write || item.explains { items.append(item) }
        }
        return items
    }

    /// The line with every run of digits (and hex after 0x) as "#": timestamps, thread ids, addresses, key codes.
    static func pattern(of line: String) -> String {
        var result = ""
        result.reserveCapacity(line.count)
        var inNumber = false
        for character in line.unicodeScalars {
            let digit = ("0"..."9").contains(character) || (inNumber && (("a"..."f").contains(character) || character == "x"))
            if digit {
                if !inNumber { result.append("#"); inNumber = true }
            } else {
                inNumber = false
                result.unicodeScalars.append(character)
            }
        }
        return result
    }
}

/// The log lines the Log window shows, apart from Engine: new lines are collected and published at most 4 times a
/// second, so a game that logs thousands of lines a second doesn't redraw every view that observes Engine.
final class LogStore: ObservableObject {
    static let shared = LogStore()
    @Published private(set) var sessionLines: [String] = []
    @Published private(set) var appLines: [String] = []
    private var pendingSession: [String] = []
    private var pendingApp: [String] = []
    private var scheduled = false

    func appendSession(_ line: String) { pendingSession.append(line); schedule() }
    func appendApp(_ line: String) { pendingApp.append(line); schedule() }
    func clearSession() { pendingSession = []; sessionLines = [] }
    func clearApp() { pendingApp = []; appLines = [] }

    private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.flush() }
    }

    private func flush() {
        scheduled = false
        if !pendingSession.isEmpty {
            var lines = sessionLines
            lines += pendingSession
            pendingSession = []
            if lines.count > 20_000 { lines.removeFirst(lines.count - 15_000) }
            sessionLines = lines
        }
        if !pendingApp.isEmpty {
            var lines = appLines
            lines += pendingApp
            pendingApp = []
            if lines.count > 5_000 { lines.removeFirst(lines.count - 4_000) }
            appLines = lines
        }
    }
}

/// Log files written on one background queue, each kept open while it is written to.
final class LogFiles: @unchecked Sendable {
    static let shared = LogFiles()
    private let queue = DispatchQueue(label: "mgt.logfiles", qos: .utility)
    private var handles: [URL: FileHandle] = [:]

    /// Keeps a log (app.log) under `limit` bytes: when larger, its newest half stays. On the writer's queue, so no
    /// line written meanwhile is lost.
    func trim(_ url: URL, limit: Int) {
        queue.async {
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > limit,
                  let data = try? Data(contentsOf: url) else { return }
            try? self.handles.removeValue(forKey: url)?.close()
            var tail = data.suffix(limit / 2)
            if let newline = tail.firstIndex(of: 10) { tail = tail[tail.index(after: newline)...] }
            let note = Data("… older lines removed: this log is kept under \(limit >> 20) MB\n".utf8)
            try? (note + tail).write(to: url, options: .atomic)
        }
    }

    func append(_ text: String, to url: URL) {
        guard let data = text.data(using: .utf8) else { return }
        queue.async {
            if self.handles[url] == nil {
                if !FileManager.default.fileExists(atPath: url.path) {
                    // The Logs folder may be new, moved, or on a disk that was away: made here, off the main thread.
                    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                }
                guard let handle = try? FileHandle(forWritingTo: url) else { return }
                _ = try? handle.seekToEnd()
                // A few files at a time: the app log and the current session.
                if self.handles.count >= 4 { self.handles.values.forEach { try? $0.close() }; self.handles.removeAll() }
                self.handles[url] = handle
            }
            try? self.handles[url]?.write(contentsOf: data)
        }
    }
}

/// Size limits for logs: the Logs folder is on the main drive and grew to 839 MB once. Debug builds keep
/// more, for testing games.
enum LogLimits {
    /// The launcher's own log (app.log): trimmed to its newest half above this.
    static let appLogBytes = 10 << 20
    /// One run's game log stops growing here.
    static var sessionBytes: Int { (AppUpdate.isDebug ? 500 : 100) << 20 }
    /// Settings › Logging › "Keep game logs up to", in MB.
    static var choicesMB: [Int] { AppUpdate.isDebug ? [250, 500, 1000, 2000] : [250, 500, 1000] }
    static var defaultMB: Int { AppUpdate.isDebug ? 1000 : 500 }
    static let settingKey = "gameLogsLimitMB"
    static var totalMB: Int {
        let stored = UserDefaults.standard.integer(forKey: settingKey)
        return choicesMB.contains(stored) ? stored : defaultMB
    }
    static var totalBytes: Int { totalMB << 20 }
    static func title(_ megabytes: Int) -> String { megabytes >= 1000 ? "\(megabytes / 1000) GB" : "\(megabytes) MB" }

    /// Everything in the Logs folder, for Settings.
    static func folderBytes() -> Int64 {
        guard let items = FileManager.default.enumerator(at: Paths.logs, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in items { total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }
}
