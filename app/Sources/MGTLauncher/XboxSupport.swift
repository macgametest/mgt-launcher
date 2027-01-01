import Foundation

/// Xbox (experimental): Xbox PC games (GDK, MSIXVC packages) through Xodus, on the app's one Wine.
///
/// Offered only when the app carries Xodus (build_app.sh MGT_XBOX=1: Resources/xbox with xodus-cli and xodus-service).
/// Nothing else in the app changes without it.
/// - Xodus keeps its files in Application Support/MGT Launcher/Xbox/Xodus (HOME for Xodus; the sign-in in
///   .xodus-keyring.ron, mode 600; Microsoft's package-signing key in xvd-key). Nothing in the Keychain, never logged.
/// - A launch: xodus-service (Xbox sign-in for the game, /tmp/xodus.sock) runs while an Xbox game runs; `xodus-cli
///   run <game folder> Resources/xbox/xbox-launch.sh` fetches the licence, decrypts the game's program to a RAM disk
///   and starts launch.py with the planned arguments (MGT_XBOX_LAUNCH_ARGS), on the one Wine.
@MainActor
final class XboxSupport: ObservableObject {
    static let shared = XboxSupport()

    @Published private(set) var gamertag: String?
    private var service: Process?

    nonisolated static var pack: URL { Paths.resources.appendingPathComponent("xbox", isDirectory: true) }
    nonisolated static var available: Bool { FileManager.default.fileExists(atPath: pack.appendingPathComponent("bin/xodus-cli").path) }
    nonisolated static var base: URL { Paths.xbox }
    nonisolated static var home: URL { base.appendingPathComponent("Xodus", isDirectory: true) }
    nonisolated static var cli: URL { pack.appendingPathComponent("bin/xodus-cli") }
    nonisolated static var serviceBinary: URL { pack.appendingPathComponent("bin/xodus-service") }
    nonisolated static var launchScript: URL {
        pack.appendingPathComponent("xbox-launch.sh")
    }
    nonisolated private static var keyring: URL { home.appendingPathComponent(".xodus-keyring.ron") }
    /// On macOS xodus-service always listens here (it ignores XODUS_RUNTIME_DIR).
    nonisolated static let socket = "/tmp/xodus.sock"

    /// Signed in = an account is saved in Xodus's keyring (its "user-DA" entry). The file alone is not enough: Xodus
    /// creates it with this Mac's device identity as soon as any command starts, before anyone signs in, and logout
    /// removes only the account entries. Only the entry name is looked for; no value is read or kept.
    var signedIn: Bool {
        let date = (try? FileManager.default.attributesOfItem(atPath: Self.keyring.path))?[.modificationDate] as? Date
        guard let date else { return false }
        if let cached = signInCache, cached.date == date { return cached.value }
        let value = (try? Data(contentsOf: Self.keyring))?.range(of: Data("user-DA\"".utf8)) != nil
        signInCache = (date, value)
        return value
    }
    private var signInCache: (date: Date, value: Bool)?
    /// The running `xodus-cli login` (Microsoft's sign-in window), so Cancel and the time limit can stop it.
    private var loginProcess: Process?
    private var loginTimer: Timer?
    /// A sign-in left open longer than this is stopped (background work always ends by itself).
    private static let signInLimit: TimeInterval = 10 * 60

    // MARK: Wine setup

    /// The Wine setup Xbox games share: Wine Setups/Xbox games (64-bit games, Windows 10). Made by the first launch;
    /// listed in Settings like any other setup.
    nonisolated static let setupName = "Xbox games"

    nonisolated static var setupFolder: String {
        Paths.wineSetups.appendingPathComponent(setupName, isDirectory: true).standardizedFileURL.path
    }
    nonisolated static func isXboxSetup(_ setup: WineSetup?) -> Bool {
        setup.map { $0.url.standardizedFileURL.path == setupFolder } ?? false
    }

    /// The Xbox games setup, listed in Wine Setups.json the first time it is needed (its folder is made at the
    /// first launch).
    static func xboxSetup() -> WineSetup {
        let store = WineSetupStore.shared
        if let known = store.all().first(where: { isXboxSetup($0) }) { return known }
        var name = setupName
        var n = 2
        while store.nameTaken(name) { name = "\(setupName) \(n)"; n += 1 }
        let setup = WineSetup(name: name, folder: setupFolder, type: .games64, windowsVersion: .win10)
        store.add(setup)
        return setup
    }

    /// For now Xbox and other games never share a Wine setup (Xbox must not affect other
    /// games while it is experimental).
    /// True when `setup` may hold a game of this kind (`xbox`) next to the games already in it.
    static func setupAllowed(_ setup: WineSetup, xbox: Bool, except id: String) -> Bool {
        if isXboxSetup(setup) { return xbox }
        return !GameLibrary.shared.profiles.contains {
            $0.id != id && ($0.source == .xbox) != xbox && $0.prefixChoice == .custom && $0.wineSetupID == setup.id
        }
    }

    /// The setup `game` must move to before it runs, or nil when it may keep its own: never the shared setups
    /// (MGTShared64/32) or a custom setup other (non-Xbox) games use.
    static func wineSetup(for game: Game) -> WineSetup? {
        if let own = game.wineSetup, setupAllowed(own, xbox: true, except: game.id) { return nil }
        let setup = xboxSetup()
        return game.wineSetupID == setup.id && game.prefixChoice == .custom ? nil : setup
    }

    /// Settings: asks before an Xbox game goes into a custom setup of its own (one no other game uses).
    static func confirmCustomSetup(_ setup: WineSetup) -> Bool {
        Alerts.show("Use “\(setup.displayName)” for an Xbox game?",
                    "Other games can't use this setup after that.",
                    buttons: ["Use It", "Cancel"], style: .informational) == 0
    }

    // MARK: Processes

    /// Xodus's environment: every file of its own under Xbox/Xodus.
    static func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let home = home.path
        environment["MGT_REAL_HOME"] = environment["HOME"] ?? NSHomeDirectory()
        environment["HOME"] = home
        environment["XDG_STATE_HOME"] = home + "/state"
        environment["XDG_DATA_HOME"] = home + "/data"
        environment["XDG_CACHE_HOME"] = home + "/cache"
        environment["XDG_CONFIG_HOME"] = home + "/config"
        environment["XODUS_XVD_KEY_DIR"] = home + "/xvd-key"
        environment["XODUS_RUNTIME_DIR"] = "/tmp"
        return environment
    }

    /// An Xodus command. Runs through /bin/sh for umask 077: Xodus's files are readable only by the user.
    static func process(_ binary: URL, _ arguments: [String], extra: [String: String] = [:]) -> Process {
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "umask 077; exec \"$0\" \"$@\"", binary.path] + arguments
        var environment = environment()
        for (key, value) in extra { environment[key] = value }
        process.environment = environment
        process.currentDirectoryURL = home
        return process
    }

    /// Runs an Xodus command and collects its output.
    private func collect(_ arguments: [String], completion: @escaping (Int32, String) -> Void) {
        var output = ""
        Engine.shared.run(Self.process(Self.cli, arguments)) { line in output += line + "\n" } onExit: { code in
            completion(code, output)
        }
    }

    // MARK: Account

    func refreshAccount() {
        guard Self.available, signedIn else { gamertag = nil; return }
        if gamertag == nil { gamertag = UserDefaults.standard.string(forKey: "xboxGamertag") ?? "Xbox account" }
        collect(["account"]) { [weak self] code, output in
            guard code == 0, let name = output.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { !$0.isEmpty && !$0.contains(" ") }) else { return }
            self?.gamertag = name
            UserDefaults.standard.set(name, forKey: "xboxGamertag")
        }
    }

    /// Xodus opens Microsoft's own sign-in window; MGT Launcher never sees the password.
    /// The caller is told when it ends; views that show the sign-in state are told too (Stores and this object
    /// publish a change), so an open Install from Xbox window loads the library at once.
    func signIn(completion: @escaping (Bool) -> Void) {
        cancelSignIn()
        Engine.shared.report("Xbox: signing in (Microsoft's sign-in window)")
        let process = Engine.shared.run(Self.process(Self.cli, ["login"])) { _ in } onExit: { [weak self] code in
            guard let self else { return }
            self.loginProcess = nil
            self.loginTimer?.invalidate()
            self.loginTimer = nil
            let ok = code == 0 && self.signedIn
            Engine.shared.report(ok ? "Xbox: signed in" : "Xbox: sign-in did not finish (exit \(code))")
            self.objectWillChange.send()
            Stores.shared.objectWillChange.send()
            self.refreshAccount()
            completion(ok)
        }
        loginProcess = process
        loginTimer = Timer.scheduledTimer(withTimeInterval: Self.signInLimit, repeats: false) { _ in
            Task { @MainActor in
                guard let running = XboxSupport.shared.loginProcess, running.isRunning else { return }
                Engine.shared.report("Xbox: sign-in window open for 10 minutes; stopped")
                running.terminate()
            }
        }
    }

    /// Closes Microsoft's sign-in window (stops `xodus-cli login`) when the sign-in sheet is cancelled or closed.
    func cancelSignIn() {
        loginTimer?.invalidate()
        loginTimer = nil
        guard let running = loginProcess, running.isRunning else { loginProcess = nil; return }
        Engine.shared.report("Xbox: sign-in cancelled")
        running.terminate()
    }

    func signOut() {
        Engine.shared.run(Self.process(Self.cli, ["logout"])) { _ in } onExit: { [weak self] _ in
            try? FileManager.default.removeItem(at: Self.keyring)
            UserDefaults.standard.removeObject(forKey: "xboxGamertag")
            self?.gamertag = nil
        }
    }

    // MARK: Service

    /// xodus-service answers the game's Xbox token requests. Started before an Xbox game, stopped after it.
    /// Each start has a log of its own (Logs/Xbox, the newest 50 are kept): a failed sign-in of an earlier start can
    /// still be read. The service writes no token into it.
    func startService(for title: String) {
        if let service, service.isRunning { return }
        try? FileManager.default.removeItem(atPath: Self.socket)   // a stopped service leaves its socket behind
        let process = Self.process(Self.serviceBinary, [], extra: ["XODUS_LOG": "info", "NO_COLOR": "1"])
        let folder = Paths.logs.appendingPathComponent("Xbox", isDirectory: true)
        LogFolder.make(folder)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let log = LogFolder.freeURL(in: folder, name: LogFolder.safeName("\(formatter.string(from: Date())) \(title)"), ext: "log")
        FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        Self.pruneServiceLogs(in: folder)
        if let handle = try? FileHandle(forWritingTo: log) {
            process.standardOutput = handle
            process.standardError = handle
        }
        do {
            try process.run()
            service = process
            Engine.shared.report("Xbox: xodus-service started (log: \(log.path))")
        } catch {
            Engine.shared.report("Xbox: xodus-service could not start: \(error.localizedDescription)")
        }
    }

    /// Keeps the newest 50 of the service's logs (their names begin with the time).
    nonisolated private static func pruneServiceLogs(in folder: URL) {
        DispatchQueue.global(qos: .utility).async {
            let logs = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "log" && !$0.lastPathComponent.hasPrefix(".") }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
            for old in logs.dropFirst(50) { try? FileManager.default.removeItem(at: old) }
        }
    }

    func stopService() {
        guard let service, service.isRunning else { return }
        service.terminate()
        self.service = nil
        try? FileManager.default.removeItem(atPath: Self.socket)
    }

    // MARK: Library

    /// The account's games: ids from Xodus, names, covers and package type from Microsoft's public store catalog.
    /// Only MSIXVC packages for PC can be installed (older app packages and MSIXVC2 cannot).
    ///
    /// The account's list holds what was bought, and a plan as one entry of its own (type Pass) with none of the plan's
    /// games. With an active plan that covers PC games, the games of Microsoft's public list for it are added, marked
    /// with the plan's name; a game that is also owned stays an owned game.
    func loadLibrary(completion: @escaping (Result<[StoreGame], Error>) -> Void) {
        // --all keeps the plans in the answer; what Xodus leaves out without it (ended items, add-ons) is left out here.
        collect(["library", "--json", "--all"]) { code, output in
            guard code == 0, let start = output.firstIndex(of: "{"),
                  let data = String(output[start...]).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = object["items"] as? [[String: Any]] else {
                return completion(.failure(XboxError("Xbox did not return the library (exit \(code)).")))
            }
            var ids: [String] = []
            var plan: String?
            for item in items where (item["status"] as? String) == "Active" {
                guard let id = item["productId"] as? String else { continue }
                switch item["productType"] as? String {
                case "Game": if !ids.contains(id) { ids.append(id) }
                case "Pass": plan = plan ?? Self.pcPlans[id]
                default: break
                }
            }
            Task {
                do {
                    var games = try await Self.catalog(ids)
                    // The plan's list is an extra: without it the owned games still show.
                    if let plan, let included = try? await Self.planGames() {
                        // Owned by its entry or as the game an owned edition holds.
                        let owned = Set(ids).union(games.map(\.storeID))
                        let extra = ((try? await Self.catalog(included.filter { !owned.contains($0) })) ?? [])
                            .filter { !owned.contains($0.storeID) }
                        games += extra.map { game in
                            var game = game
                            game.subscription = plan
                            return game
                        }
                    }
                    completion(.success(games))
                } catch { completion(.failure(error)) }
            }
        }
    }

    /// The plans that cover Microsoft's whole list of PC games, by the plan's store id.
    nonisolated static let pcPlans = ["CFQ7TTC0KGQ8": "PC Game Pass", "CFQ7TTC0KHS0": "Game Pass Ultimate"]

    /// The store ids of Microsoft's public "All PC Games" list for Game Pass (catalog.gamepass.com; no sign-in, only
    /// the country is sent). The list differs by country: the Mac's region first, then the United States.
    nonisolated static func planGames() async throws -> [String] {
        let region = Locale.current.region?.identifier ?? "US"
        for market in region == "US" ? ["US"] : [region, "US"] {
            guard let url = URL(string: "https://catalog.gamepass.com/sigls/v2?id=fdd9e2a7-0fee-49f6-ad69-4354098401ff&language=en-us&market=\(market)") else { continue }
            let (data, _) = try await URLSession.shared.data(from: url)
            let entries = (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
            let ids = entries.compactMap { $0["id"] as? String }
            if !ids.isEmpty { return ids }
        }
        return []
    }

    /// Product details from displaycatalog.mp.microsoft.com (public, no sign-in; only product ids are sent).
    ///
    /// An edition ("Forza Horizon 6 Standard Edition") is a bundle with no package of its own: it stands for the games
    /// it holds, which are what Xodus installs and what an install's MicrosoftGame.config names. So an entry that
    /// cannot be installed is replaced by the installable games in its bundle; one that holds none stays as it is.
    /// Each game comes out once; the result is not in the order of `ids`.
    nonisolated static func catalog(_ ids: [String]) async throws -> [StoreGame] {
        let entries = try await catalogEntries(ids)
        let listed = Set(entries.map(\.game.storeID))
        var inside: [String] = []
        for entry in entries where !entry.game.windows {
            for id in entry.bundled where !listed.contains(id) && !inside.contains(id) { inside.append(id) }
        }
        // The games inside are an extra: without them the editions show as before.
        let held = inside.isEmpty ? [] : ((try? await catalogEntries(inside)) ?? [])
        var byID: [String: CatalogEntry] = [:]
        for entry in held + entries { byID[entry.game.storeID] = entry }
        var games: [StoreGame] = []
        var seen = Set<String>()
        for entry in entries where entry.game.windows && seen.insert(entry.game.storeID).inserted { games.append(entry.game) }
        for entry in entries where !entry.game.windows {
            let playable = entry.bundled.compactMap { byID[$0] }.filter { $0.isGame && $0.game.windows }.map(\.game)
            for game in playable.isEmpty ? [entry.game] : playable where seen.insert(game.storeID).inserted {
                games.append(game)
            }
        }
        return games
    }

    /// A store product as the catalog describes it: the game, whether it is a game (not an add-on), and for an
    /// edition the store ids it bundles (the main one first).
    private struct CatalogEntry {
        var game: StoreGame
        var isGame: Bool
        var bundled: [String]
    }

    /// Twenty ids a request, six requests at a time (a plan's list is some 500 games).
    nonisolated private static func catalogEntries(_ ids: [String]) async throws -> [CatalogEntry] {
        let chunks = stride(from: 0, to: ids.count, by: 20).map { Array(ids[$0..<min($0 + 20, ids.count)]) }
        var entries: [CatalogEntry] = []
        for first in stride(from: 0, to: chunks.count, by: 6) {
            entries += try await withThrowingTaskGroup(of: (Int, [CatalogEntry]).self) { group in
                for (offset, chunk) in chunks[first..<min(first + 6, chunks.count)].enumerated() {
                    group.addTask { (offset, try await catalogChunk(chunk)) }
                }
                var parts: [(Int, [CatalogEntry])] = []
                for try await part in group { parts.append(part) }
                return parts.sorted { $0.0 < $1.0 }.flatMap(\.1)
            }
        }
        return entries
    }

    nonisolated private static func catalogChunk(_ ids: [String]) async throws -> [CatalogEntry] {
        var games: [CatalogEntry] = []
        let chunk = ids.joined(separator: ",")
        guard let url = URL(string: "https://displaycatalog.mp.microsoft.com/v7.0/products?bigIds=\(chunk)&market=US&languages=en-US") else { return [] }
        let (data, _) = try await URLSession.shared.data(from: url)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let products = object["Products"] as? [[String: Any]] else { return [] }
        for product in products {
            guard let id = product["ProductId"] as? String,
                  let local = (product["LocalizedProperties"] as? [[String: Any]])?.first else { continue }
            let title = (local["ProductTitle"] as? String) ?? id
            let images = (local["Images"] as? [[String: Any]]) ?? []
            let poster = images.first { ($0["ImagePurpose"] as? String) == "Poster" }
                ?? images.first { ($0["ImagePurpose"] as? String) == "BoxArt" }
            var imageURL: URL?
            if var uri = poster?["Uri"] as? String {
                if uri.hasPrefix("//") { uri = "https:" + uri }
                imageURL = URL(string: uri)
            }
            var installable = false
            var bundled: [String] = []
            for sku in (product["DisplaySkuAvailabilities"] as? [[String: Any]]) ?? [] {
                let properties = (sku["Sku"] as? [String: Any])?["Properties"] as? [String: Any]
                let inBundle = (properties?["BundledSkus"] as? [[String: Any]]) ?? []
                for item in inBundle.filter({ ($0["IsPrimary"] as? Bool) == true }) + inBundle {
                    if let id = item["BigId"] as? String, !bundled.contains(id) { bundled.append(id) }
                }
                let packages = properties?["Packages"] as? [[String: Any]] ?? []
                for package in packages where (package["PackageFormat"] as? String) == "MSIXVC" {
                    let platforms = (package["PlatformDependencies"] as? [[String: Any]] ?? []).compactMap { $0["PlatformName"] as? String }
                    if platforms.contains("Windows.Desktop") { installable = true }
                }
            }
            let game = StoreGame(store: .xbox, storeID: id, title: title, imageURL: imageURL,
                                 pageURL: URL(string: "https://www.xbox.com/games/store/p/\(id)"), windows: installable)
            games.append(CatalogEntry(game: game, isGame: (product["ProductType"] as? String) == "Game", bundled: bundled))
        }
        return games
    }

    /// The portrait poster of one product (the same public list: no key, no sign-in, only the id is sent).
    nonisolated static func poster(_ id: String) async throws -> (title: String, url: URL)? {
        guard let url = URL(string: "https://displaycatalog.mp.microsoft.com/v7.0/products?bigIds=\(id)&market=US&languages=en-US") else { return nil }
        let (data, _) = try await URLSession.shared.data(from: url)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let product = (object?["Products"] as? [[String: Any]])?.first(where: { ($0["ProductId"] as? String) == id }),
              let local = (product["LocalizedProperties"] as? [[String: Any]])?.first,
              let image = (local["Images"] as? [[String: Any]])?.first(where: { ($0["ImagePurpose"] as? String) == "Poster" }),
              let uri = image["Uri"] as? String,
              let address = URL(string: uri.hasPrefix("//") ? "https:" + uri : uri), address.scheme == "https" else { return nil }
        return ((local["ProductTitle"] as? String) ?? id, address)
    }

    /// The package's download size (MaxDownloadSizeInBytes of its MSIXVC package), for progress and free space.
    nonisolated static func downloadSize(_ id: String) async -> Int64? {
        guard let url = URL(string: "https://displaycatalog.mp.microsoft.com/v7.0/products?bigIds=\(id)&market=US&languages=en-US"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let product = (object["Products"] as? [[String: Any]])?.first else { return nil }
        for sku in (product["DisplaySkuAvailabilities"] as? [[String: Any]]) ?? [] {
            let packages = ((sku["Sku"] as? [String: Any])?["Properties"] as? [String: Any])?["Packages"] as? [[String: Any]] ?? []
            for package in packages where (package["PackageFormat"] as? String) == "MSIXVC" {
                if let size = package["MaxDownloadSizeInBytes"] as? NSNumber { return size.int64Value }
            }
        }
        return nil
    }

    // MARK: Install

    /// Downloads and unpacks a game into <folder>/<title> (`xodus-cli streaming`). Progress is the folder's size
    /// against the package size. Returns the game's program.
    ///
    /// `update`: `folder` is the installed game's own folder. The same command reads Xodus's install record there
    /// (.xodus-streaming.msixvc) and fetches only the files whose hashes changed; an interrupted update is resumed by
    /// the next run, and until then Xodus does not start the game. Progress is Xodus's own count, since the folder is
    /// already full.
    func install(gameID: String, title: String, productID: String, into folder: URL, update: Bool = false,
                 completion: @escaping (URL?) -> Void) {
        let stores = Stores.shared
        let target = update ? folder : folder.appendingPathComponent(Self.folderName(title), isDirectory: true)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        // Progress from the folder itself: its size against the store's listed size, measured every 3 s off the main
        // thread. Xodus's own counter also counts files it skips or re-checks after a resume (seen: 400-512 MB/s on a
        // gigabit line, and a total that sometimes covers only what is left), so it is used only when the store's size
        // is unknown.
        let meter = DownloadMeter()
        var total: Int64?
        if !update { Task { total = await Self.downloadSize(productID) } }
        var measuring = false
        let timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in
                guard !measuring, stores.installs[gameID] != nil, let total, total > 0 else { return }
                measuring = true
                let done = await Task.detached(priority: .utility) { Self.folderSize(target) }.value
                measuring = false
                guard var progress = stores.installs[gameID] else { return }
                meter.add(done: done, total: total, paused: progress.paused)
                progress.percent = min(99.9, Double(done) / Double(total) * 100)
                progress.downloadedMiB = Double(done) / 1_048_576
                progress.totalMiB = Double(total) / 1_048_576
                progress.speedMiB = meter.speed / 1_048_576
                progress.eta = meter.eta
                stores.installs[gameID] = progress
            }
        }
        // At most 16 connections: Xodus starts with 8 and goes by the measured speed (16 from 25 MB/s, 4 below 5 MB/s).
        // MGT_XBOX_PARALLEL=<n> sets another limit for testing.
        let parallel = ProcessInfo.processInfo.environment["MGT_XBOX_PARALLEL"].flatMap(Int.init) ?? 16
        let process = Self.process(Self.cli, ["streaming", "--parallel", String(parallel), productID, target.path],
                                   extra: ["XODUS_PROGRESS": "json"])
        let started = Engine.shared.run(process) { line in
            if let (done, all) = Self.progress(line) {
                // Only without the store's size (and always for an update): Xodus's figures as they are.
                guard total == nil, all > 0, var progress = stores.installs[gameID] else { return }
                meter.add(done: done, total: all, paused: progress.paused)
                progress.downloadedMiB = Double(done) / 1_048_576
                progress.totalMiB = Double(all) / 1_048_576
                progress.percent = min(99.9, Double(done) / Double(all) * 100)
                progress.speedMiB = meter.speed / 1_048_576
                progress.eta = meter.eta
                stores.installs[gameID] = progress
            } else if line.contains("rror") {
                Engine.shared.report("Xbox: \(line)")
            }
        } onExit: { code in
            timer.invalidate()
            if stores.installExited(gameID) { return }
            let cancelled = stores.installs[gameID] == nil
            stores.installs.removeValue(forKey: gameID)
            stores.finishInstall(gameID: gameID, title: title, store: .xbox, ok: code == 0, cancelled: cancelled)
            // A finished first install whose config names no program: the game's folder, so the launcher looks for the
            // profile's program names and else asks for the .exe (as for the other stores) instead of keeping nothing.
            // An update keeps the program it has (its caller takes only a program).
            let exe = code == 0 ? Self.config(target).flatMap {
                Self.program($0, names: Self.programNames(gameID: gameID, storeID: $0.storeID ?? productID))
            } : nil
            completion(code == 0 && !update ? (exe ?? target) : exe)
        }
        stores.track(started, gameID: gameID)
    }

    /// `{"progress":{"done":<bytes>,"total":<bytes>}}`, Xodus's progress line.
    nonisolated static func progress(_ line: String) -> (Int64, Int64)? {
        guard line.hasPrefix("{\"progress\""), let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let progress = object["progress"] as? [String: Any],
              let done = (progress["done"] as? NSNumber)?.int64Value else { return nil }
        return (done, (progress["total"] as? NSNumber)?.int64Value ?? 0)
    }

    /// Speed over the last ~15 s (the folder's growth) and the time left from it. A pause, a gap over 10 s or a smaller
    /// folder starts the window again, so none of them skews the average. Time left only once 8 s of samples exist.
    @MainActor final class DownloadMeter {
        private(set) var reporting = false
        private var samples: [(time: Date, done: Int64)] = []
        private var total: Int64 = 0

        func add(done: Int64, total: Int64, paused: Bool) {
            reporting = true
            self.total = total
            let now = Date()
            if paused || (samples.last.map { now.timeIntervalSince($0.time) > 10 } ?? false) || (samples.last.map { done < $0.done } ?? false) {
                samples.removeAll()
            }
            samples.append((now, done))
            samples.removeAll { now.timeIntervalSince($0.time) > 15 }
        }

        var speed: Double {
            guard let first = samples.first, let last = samples.last else { return 0 }
            let span = last.time.timeIntervalSince(first.time)
            return span >= 2 ? Double(last.done - first.done) / span : 0
        }

        /// "H:MM:SS", as the other stores' tools print it (InstallProgress.text shows it as "1 h 5 min left").
        var eta: String {
            guard let first = samples.first, let last = samples.last, last.time.timeIntervalSince(first.time) >= 8,
                  speed > 0, total > last.done else { return "" }
            let seconds = Int(Double(total - last.done) / speed)
            return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
    }

    static func folderName(_ title: String) -> String {
        let cleaned = title.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" ? String($0) : " " }
            .joined().split(separator: " ").joined(separator: " ")
        return cleaned.isEmpty ? "Xbox Game" : cleaned
    }

    nonisolated static func folderSize(_ folder: URL) -> Int64 {
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        if let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) {
            for case let file as URL in files {
                total += Int64((try? file.resourceValues(forKeys: Set(keys)))?.totalFileAllocatedSize ?? 0)
            }
        }
        return total
    }

    // MARK: Installed games

    struct GameConfig {
        var folder: URL
        var storeID: String?
        var titleID: String?
        var msaAppID: String?
        var exe: URL?
        var name: String?
    }

    /// An installed Xbox game: its folder holds Xodus's package (.xodus-streaming.msixvc) and the game's own
    /// MicrosoftGame.config, which names the store id, title id, Microsoft app id and program.
    nonisolated static func config(_ folder: URL) -> GameConfig? {
        let fm = FileManager.default
        // The file's name in any case ("MicrosoftGame.Config" in DOOM 3), also on a drive that tells case apart.
        let configName = "MicrosoftGame.config"
        let found = fm.fileExists(atPath: folder.appendingPathComponent(configName).path) ? configName
            : (try? fm.contentsOfDirectory(atPath: folder.path))?.first { $0.lowercased() == configName.lowercased() }
        guard fm.fileExists(atPath: folder.appendingPathComponent(".xodus-streaming.msixvc").path), let found,
              let text = try? String(contentsOf: folder.appendingPathComponent(found), encoding: .utf8) else { return nil }
        func element(_ name: String) -> String? {
            guard let open = text.range(of: "<\(name)>"), let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex) else { return nil }
            return String(text[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // XML lets a tag's attributes follow on the next lines: DOOM 3's file has "<Executable\n      Name=…", most have
        // "<Executable Name=…". So the tag's name is followed by any white space (not "<ExecutableList>"), and the
        // attribute's name stands after white space (not "Name" inside "OverrideDisplayName").
        func attribute(_ tag: String, _ name: String) -> String? {
            let pattern = "<\(NSRegularExpression.escapedPattern(for: tag))\\s[^>]*?(?<=\\s)\(NSRegularExpression.escapedPattern(for: name))\\s*=\\s*\"([^\"]*)\""
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let value = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[value])
        }
        var config = GameConfig(folder: folder)
        config.storeID = element("StoreId")
        config.titleID = element("TitleId")
        config.msaAppID = element("MSAAppId")
        if let exe = attribute("Executable", "Name") { config.exe = folder.appendingPathComponent(exe.replacingOccurrences(of: "\\", with: "/")) }
        config.name = attribute("ShellVisuals", "DefaultDisplayName")
        return config
    }

    /// The program an installed game starts with: the profile's (`names`) when the config names another one and the
    /// profile's is in the game's folder, else the config's. DOOM: The Dark Ages' config names id's launcher, which only
    /// starts the game's own program.
    nonisolated static func program(_ config: GameConfig, names: [String]) -> URL? {
        if let exe = config.exe, names.contains(where: { $0.lowercased() == exe.lastPathComponent.lowercased() }) { return exe }
        return names.lazy.map { config.folder.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) } ?? config.exe
    }

    /// The names a profile gives the game's program, by the profile the game has or the store id in its config.
    static func programNames(gameID: String?, storeID: String?) -> [String] {
        let library = GameLibrary.shared
        return (gameID.flatMap { library.bundledProfile(id: $0) }
            ?? storeID.flatMap { library.bundledProfile(store: .xbox, id: $0) })?.exeNames ?? []
    }

    // MARK: Updates

    /// The installed game's folder: the one with Xodus's install record, found from the program (or the folder the
    /// launcher installed it into).
    nonisolated static func installRoot(exe: URL?, installFolder: String?) -> URL? {
        if let exe, let folder = gameFolder(for: exe) { return folder }
        guard let installFolder, !installFolder.isEmpty else { return nil }
        let folder = URL(fileURLWithPath: installFolder, isDirectory: true)
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent(".xodus-streaming.msixvc").path) ? folder : nil
    }

    /// What Xodus's install record says is installed: the package header it committed last (the record's first
    /// 4 KB). The package's ContentId is the header's VDUID (offset 0x220, a GUID), its version the four 16-bit fields
    /// at 0x3BC (build, patch, minor, major). Layout as Xodus's own parser reads it (msixvc, XvdHeader).
    nonisolated static func installedPackage(_ folder: URL) -> (contentID: String, version: String)? {
        guard let handle = try? FileHandle(forReadingFrom: folder.appendingPathComponent(".xodus-streaming.msixvc")) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 0x3C4) else { return nil }
        let bytes = [UInt8](data)
        guard bytes.count == 0x3C4, Array(bytes[0x200..<0x208]) == Array("msft-xvd".utf8) else { return nil }
        func u16(_ at: Int) -> UInt16 { UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 }
        // A GUID's first three fields are little-endian; its last eight bytes are as they are.
        let guid = Array(bytes[0x220..<0x230])
        let hex = [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15].map { String(format: "%02x", guid[$0]) }
        let contentID = [hex[0..<4], hex[4..<6], hex[6..<8], hex[8..<10], hex[10..<16]].map { $0.joined() }.joined(separator: "-")
        guard contentID != "00000000-0000-0000-0000-000000000000" else { return nil }
        return (contentID, "\(u16(0x3C2)).\(u16(0x3C0)).\(u16(0x3BE)).\(u16(0x3BC))")
    }

    /// Whether version `a` ("1.26.4600.0") is newer than `b`, field by field.
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        func fields(_ text: String) -> [Int] {
            let numbers = text.split(separator: ".").prefix(4).map { Int($0) ?? 0 }
            return numbers + Array(repeating: 0, count: 4 - numbers.count)
        }
        return fields(b).lexicographicallyPrecedes(fields(a))
    }

    /// Check for Update: the installed version from Xodus's record, the newest from Microsoft's update service
    /// (`xodus-cli update <ContentId>`, signed in; the public catalogue lists every package as version 0).
    func checkUpdate(_ game: Game, completion: @escaping (Stores.UpdateCheck) -> Void) {
        let exe = game.exeURL, installFolder = game.installFolder
        Task {
            let installed = await Task.detached(priority: .utility) { () -> (contentID: String, version: String)? in
                Self.installRoot(exe: exe, installFolder: installFolder).flatMap(Self.installedPackage)
            }.value
            guard let installed else {
                return completion(.failed("Xodus's install record was not found in this game's folder, so the installed version is unknown. Is its drive connected?"))
            }
            self.collect(["update", installed.contentID, "--json"]) { code, output in
                let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                var latest: String?
                for line in lines where line.hasPrefix("{") {
                    if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                       let version = object["version"] as? String { latest = version }
                }
                guard code == 0, let latest else {
                    // Xodus's own words, never a line that could carry sign-in data.
                    let reason = lines.last { !$0.isEmpty && !$0.lowercased().contains("token") }.map { String($0.prefix(200)) }
                    return completion(.failed(reason ?? "Microsoft's update service did not answer."))
                }
                completion(Self.isNewer(latest, than: installed.version)
                           ? .available(installed: installed.version, latest: latest) : .upToDate(installed.version))
            }
        }
    }

    /// The Xbox game folder a program belongs to (the program's folder or one above it).
    nonisolated static func gameFolder(for exe: URL) -> URL? {
        var folder = exe.deletingLastPathComponent()
        for _ in 0..<4 {
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(".xodus-streaming.msixvc").path) { return folder }
            folder = folder.deletingLastPathComponent()
        }
        return nil
    }
}

struct XboxError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
