import AppKit
import Foundation

/// A game in a store library (GOG or Epic).
struct StoreGame: Identifiable, Hashable, Codable {
    var store: Store
    var storeID: String            // GOG product id / Epic app name
    var title: String
    var imageURL: URL?
    var pageURL: URL?
    var windows: Bool = true
    var antiCheat: Bool = false
    var namespace: String?
    /// The plan that gives this game when it is not owned ("PC Game Pass"); nil for an owned game.
    var subscription: String?

    var id: String { "\(store.rawValue):\(storeID)" }
}

/// Download progress shown as a ring on the game's tile and in its window.
struct InstallProgress: Equatable {
    var store: Store
    var title: String
    var action: String              // "Installing", "Updating", "Verifying" …
    var percent: Double = 0
    var downloadedMiB: Double = 0
    /// The download's whole size when the store's tool reports it (Xbox); 0 when not known.
    var totalMiB: Double = 0
    var speedMiB: Double = 0
    var eta: String = ""
    var paused = false
    var pid: Int32 = 0
    /// When this download (or update, check) started: the downloads panel and the install window list them in this order.
    var started = Date()

    var text: String {
        // The tools count in MiB; shown in Finder's units (1 GB = 1,000,000,000 bytes), like the free space beside it.
        let toMB = 1_048_576.0 / 1_000_000
        func amount(_ mib: Double) -> String {
            let mb = mib * toMB
            return mb >= 1000 ? String(format: "%.1f GB", mb / 1000) : String(format: "%.0f MB", mb)
        }
        var size = amount(downloadedMiB)
        if totalMiB > 0 {
            // "4.8 of 120.4 GB": one unit for both when the total is in GB.
            size = totalMiB * toMB >= 1000 ? String(format: "%.1f of %.1f GB", downloadedMiB * toMB / 1000, totalMiB * toMB / 1000)
                                           : "\(amount(downloadedMiB)) of \(amount(totalMiB))"
        }
        if paused { return downloadedMiB > 0 ? "Paused · \(Int(percent))%\n\(size)" : "Paused · \(Int(percent))%" }
        // Two lines: "Installing 4% · 4.8 of 120.4 GB", then "52.0 MB/s · 37 min left" when known.
        var first = ["\(action) \(Int(percent))%"]
        if downloadedMiB > 0 { first.append(size) }
        var second: [String] = []
        if speedMiB > 0 { second.append(String(format: "%.1f MB/s", speedMiB * toMB)) }
        let fields = eta.split(separator: ":")
        if fields.count == 3, let hours = Int(fields[0]), let minutes = Int(fields[1]) {
            second.append(hours > 0 ? "\(hours) h \(minutes) min left" : "\(max(1, minutes)) min left")
        }
        let line = first.joined(separator: " · ")
        return second.isEmpty ? line : line + "\n" + second.joined(separator: " · ")
    }

    /// The library card's shorter text (a narrow column): "10% · 12.8 of 122.1 GB", then "13.5 MB/s · 2 h 19 min".
    var cardText: String {
        let lines = text.components(separatedBy: "\n")
        var first = lines[0]
        if let range = first.range(of: "\(action) ") { first.removeSubrange(range) }
        if action != "Installing" && !paused { first = action + " " + first }
        guard lines.count > 1 else { return first }
        return first + "\n" + lines[1].replacingOccurrences(of: " left", with: "")
    }

    /// A first install (not an update, verify or repair): Pause stops it and keeps its files, Cancel removes them.
    var isFirstInstall: Bool { action == "Installing" }

    /// For "Cancel Verify", "Cancel Repair" …
    var verb: String {
        switch action {
        case "Updating": return "Update"
        case "Verifying": return "Verify"
        case "Repairing": return "Repair"
        default: return "Install"
        }
    }
    /// Stopping it can leave replaced files incomplete, so Cancel asks first. GOG's and Amazon's verify repair in
    /// the same run; Epic's only reads, and asks before its separate repair.
    var changesFiles: Bool { action == "Updating" || action == "Repairing" || (action == "Verifying" && store != .epic) }
    /// Downloads can pause; a verify or repair only cancels.
    var canPause: Bool { pid > 0 && !paused && (action == "Installing" || action == "Updating") }
}

/// GOG (gogdl through the engine) and Epic Games (Legendary) accounts, libraries and installs.
@MainActor
final class Stores: ObservableObject {
    static let shared = Stores()

    @Published private(set) var gogUser: String?
    @Published private(set) var epicUser: String?
    @Published private(set) var gogLibrary: [StoreGame] = []
    @Published private(set) var epicLibrary: [StoreGame] = []
    @Published var amazonUser: String?
    @Published var amazonLibrary: [StoreGame] = []
    /// Xbox (experimental, XboxSupport): owned games with names from Microsoft's store catalog.
    @Published var xboxLibrary: [StoreGame] = []
    /// Amazon's login data while its sign-in page is open (nile auth --login --non-interactive). Never logged.
    var amazonLogin: AmazonLogin?
    @Published var loading: Set<Store> = []
    @Published var libraryErrors: [Store: String] = [:]
    @Published var installs: [String: InstallProgress] = [:] {
        didSet { for (id, progress) in installs { lastProgress[id] = progress } }
    }
    /// The last progress of every download, kept after it ends (what it was doing, when it started).
    private var lastProgress: [String: InstallProgress] = [:]

    /// A download that ended (installed or failed; a cancelled one is not kept) for the downloads panel:
    /// it stays until cleared or the app quits.
    struct EndedDownload: Identifiable, Equatable {
        let id: String          // the library game
        let store: Store
        let title: String
        let action: String      // "Installing", "Updating" …
        let ok: Bool
        let reason: String?
        let at: Date
    }
    @Published private(set) var ended: [EndedDownload] = []
    func clearEnded(_ id: String? = nil) {
        if let id { ended.removeAll { $0.id == id } } else { ended.removeAll() }
    }

    /// Bytes still to come for the downloads running or paused on the drive of `url` (their total less what they
    /// have; Epic's size when the tool gave no total; a store without a known size counts 0). The free-space check of a
    /// new install takes these off (two downloads at once could fill a drive both checks said was enough).
    func pendingBytes(onVolumeOf url: URL) -> Int64 {
        func volume(_ url: URL) -> NSObject? {
            (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        }
        guard let target = volume(url) else { return 0 }
        let toBytes = 1_048_576.0
        var total: Int64 = 0
        for (id, progress) in installs {
            let folder = downloads[id].map { URL(fileURLWithPath: $0.folder) }
                ?? GameLibrary.shared.game(id)?.installFolder.map { URL(fileURLWithPath: $0) }
            guard let folder, let other = volume(folder), other.isEqual(target) else { continue }
            var whole = Int64(progress.totalMiB * toBytes)
            if whole == 0, progress.store == .epic, let app = downloads[id]?.storeID ?? GameLibrary.shared.game(id)?.epicAppName {
                whole = epicSizes[app] ?? 0
            }
            total += max(0, whole - Int64(progress.downloadedMiB * toBytes))
        }
        return total
    }
    /// Store games being imported from a folder ("<store>:<id>", as StoreGame.id), with what is happening; shown on
    /// the game's row in the install window until the import ends.
    @Published var imports: [String: String] = [:]
    /// Legendary's own words when its last import refused a folder (shown in the import's alert).
    var epicImportReason: String?
    /// nile's own words when its last import refused a folder.
    var amazonImportReason: String?
    @Published var signInRequest: Store?
    var antiCheat: [String: Bool] = [:]       // namespace / slug / title → broken under Wine
    var installProcesses: [String: Process] = [:]

    /// A first install's request, so Pause can stop it and Resume start it again, also after a restart
    /// (UserDefaults "downloads"), and Cancel knows which folders the download made.
    struct DownloadRecord: Codable {
        var store: Store
        var storeID: String
        var title: String
        var folder: String
        var includeDLC: Bool
        /// The chosen folder's sub-folders before the download: any other one there now is the download's.
        var before: [String]
        var paused = false
        var percent: Double = 0
        var downloadedMiB: Double = 0
        var totalMiB: Double = 0
    }
    private(set) var downloads: [String: DownloadRecord] = [:]
    /// Games whose tool is being stopped for a pause: its exit keeps the entry as paused.
    private var pausing: Set<String> = []

    private let engine = Engine.shared

    init() {
        refreshAccounts()
        loadAntiCheatList()
        restoreDownloads()
    }

    private static let downloadsKey = "downloads"

    private func saveDownloads() {
        if let data = try? JSONEncoder().encode(downloads) { UserDefaults.standard.set(data, forKey: Self.downloadsKey) }
    }

    /// Paused downloads come back as paused entries; a record of one that was running when the app ended (a crash)
    /// comes back paused too: its tool kept what it had.
    private func restoreDownloads() {
        guard let data = UserDefaults.standard.data(forKey: Self.downloadsKey),
              let saved = try? JSONDecoder().decode([String: DownloadRecord].self, from: data) else { return }
        for (id, var record) in saved where GameLibrary.shared.game(id) != nil {
            record.paused = true
            downloads[id] = record
            var progress = InstallProgress(store: record.store, title: record.title, action: "Installing")
            progress.paused = true
            progress.percent = record.percent
            progress.downloadedMiB = record.downloadedMiB
            progress.totalMiB = record.totalMiB
            installs[id] = progress
        }
        saveDownloads()
    }

    /// The download's own folders inside the chosen one (what Cancel moves to the Trash).
    private func createdFolders(_ record: DownloadRecord) -> [URL] {
        let folder = URL(fileURLWithPath: record.folder, isDirectory: true)
        let now = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let before = Set(record.before)
        return now.filter { !before.contains($0) && !$0.hasPrefix(".") }.map { folder.appendingPathComponent($0, isDirectory: true) }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
    }

    /// Called first by every install's exit: true when the tool was stopped for a pause (the entry stays, paused).
    /// Otherwise the download's record ends with it.
    func installExited(_ gameID: String) -> Bool {
        installProcesses.removeValue(forKey: gameID)
        if pausing.remove(gameID) != nil, var progress = installs[gameID] {
            progress.pid = 0
            progress.speedMiB = 0
            progress.eta = ""
            installs[gameID] = progress
            downloads[gameID]?.paused = true
            downloads[gameID]?.percent = progress.percent
            downloads[gameID]?.downloadedMiB = progress.downloadedMiB
            downloads[gameID]?.totalMiB = progress.totalMiB
            saveDownloads()
            engine.status = "\(progress.title) is paused. Resume continues where it stopped."
            engine.report("\(progress.store.title): \(engine.status)")
            return true
        }
        if downloads.removeValue(forKey: gameID) != nil { saveDownloads() }
        // An install, update or repair ended: the folder's size is measured again (in the background).
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            MainActor.assumeIsolated { if let game = GameLibrary.shared.game(gameID) { GameSizes.shared.measure(game) } }
        }
        return false
    }

    /// Quitting the app: first installs become paused (their tools keep what they have), updates and checks stop.
    func pauseAllForQuit() {
        for (id, progress) in installs {
            if progress.isFirstInstall, downloads[id] != nil {
                downloads[id]?.paused = true
                downloads[id]?.percent = progress.percent
                downloads[id]?.downloadedMiB = progress.downloadedMiB
                downloads[id]?.totalMiB = progress.totalMiB
                if progress.pid > 0 { signal(progress, SIGCONT); signal(progress, SIGTERM) }
                installProcesses[id]?.terminate()
            } else {
                cancelInstall(id)
            }
        }
        saveDownloads()
    }

    var gogSignedIn: Bool { FileManager.default.isReadableFile(atPath: Paths.gogAuth.path) }
    var epicSignedIn: Bool { FileManager.default.isReadableFile(atPath: Paths.legendaryConfig.appendingPathComponent("user.json").path) }

    func isSignedIn(_ store: Store) -> Bool {
        switch store {
        case .gog: return gogSignedIn
        case .epic: return epicSignedIn
        case .amazon: return amazonSignedIn
        case .xbox: return XboxSupport.available && XboxSupport.shared.signedIn
        }
    }
    func user(_ store: Store) -> String? {
        switch store {
        case .gog: return gogUser
        case .epic: return epicUser
        case .amazon: return amazonUser
        case .xbox: return XboxSupport.shared.gamertag
        }
    }
    func library(_ store: Store) -> [StoreGame] {
        switch store {
        case .gog: return gogLibrary
        case .epic: return epicLibrary
        case .amazon: return amazonLibrary
        case .xbox: return xboxLibrary
        }
    }

    // MARK: Library cache

    /// When each store's list was last loaded from the store (shown as "Updated 5 min ago").
    @Published private(set) var libraryUpdated: [Store: Date] = [:]
    /// A list older than this is refreshed in the background when the install window opens.
    static let libraryMaxAge: TimeInterval = 3600

    private struct CachedLibrary: Codable { var updated: Date; var games: [StoreGame] }

    static func libraryCacheURL(_ store: Store) -> URL {
        Paths.storeCache.appendingPathComponent("\(store.rawValue)-library.json")
    }

    /// Store thumbnails (Install windows), by URL hash; cleared with the list at Sign Out.
    static var storeImages: URL { Paths.storeCache.appendingPathComponent("store-images", isDirectory: true) }

    func setLibrary(_ store: Store, _ games: [StoreGame]) {
        switch store {
        case .gog: gogLibrary = games
        case .epic: epicLibrary = games
        case .amazon: amazonLibrary = games
        case .xbox: xboxLibrary = games
        }
    }

    /// Ids, titles, image and page links and the time, no tokens; only the user can read it.
    func saveLibraryCache(_ store: Store, _ games: [StoreGame]) {
        let now = Date()
        libraryUpdated[store] = now
        let url = Self.libraryCacheURL(store)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(CachedLibrary(updated: now, games: games)) else { return }
        try? DataFolderPath.write(data, to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Shows the saved list at once (anti-cheat flags applied fresh), then refreshes it when it is old or missing.
    func openLibrary(_ store: Store) {
        guard isSignedIn(store) else { return }
        if library(store).isEmpty, let data = try? Data(contentsOf: Self.libraryCacheURL(store)),
           let cached = try? JSONDecoder().decode(CachedLibrary.self, from: data) {
            setLibrary(store, cached.games.map { game in
                var game = game
                game.antiCheat = antiCheat[game.namespace ?? ""] ?? antiCheat[Self.key(game.title)] ?? false
                return game
            })
            libraryUpdated[store] = cached.updated
        }
        let updated = libraryUpdated[store] ?? .distantPast
        if library(store).isEmpty || Date().timeIntervalSince(updated) > Self.libraryMaxAge { loadLibrary(store) }
    }

    /// A new purchase or install should show the next time the window opens.
    func libraryIsStale(_ store: Store) { libraryUpdated[store] = .distantPast }

    func failedLibrary(_ store: Store, _ message: String) {
        if let updated = libraryUpdated[store], !library(store).isEmpty, updated > .distantPast {
            let time = updated.formatted(date: .abbreviated, time: .shortened)
            libraryErrors[store] = "Couldn't update. Showing the list from \(time)."
        } else {
            libraryErrors[store] = message
        }
    }

    private func removeLibraryCache(_ store: Store) {
        try? FileManager.default.removeItem(at: Self.libraryCacheURL(store))
        libraryUpdated.removeValue(forKey: store)
        // Thumbnails are shared by both stores' windows; with no list left they go too.
        if !Store.allCases.contains(where: { $0 != store && isSignedIn($0) }) { try? FileManager.default.removeItem(at: Self.storeImages) }
    }

    func owns(_ store: Store, _ storeID: String) -> Bool {
        library(store).contains { $0.storeID == storeID }
    }

    // MARK: Accounts

    func refreshAccounts() {
        if gogSignedIn {
            gogUser = UserDefaults.standard.string(forKey: "gogUserName") ?? "GOG account"
            engine.runTask(["--gog-user"]) { [weak self] line in
                if line.hasPrefix("gog-user ") {
                    let name = String(line.dropFirst("gog-user ".count))
                    self?.gogUser = name
                    UserDefaults.standard.set(name, forKey: "gogUserName")
                }
            } onExit: { _ in }
        } else {
            gogUser = nil
        }
        if epicSignedIn {
            epicUser = Self.epicAccountName() ?? "Epic account"
        } else {
            epicUser = nil
        }
        refreshAmazonAccount()
        XboxSupport.shared.refreshAccount()
    }

    /// GOG: the code from GOG's sign-in page is exchanged by gogdl. Never logged.
    func gogSignIn(code: String, completion: @escaping (Bool) -> Void) {
        engine.taskTitle = "Signing in to GOG"
        var reason = ""
        engine.runTask(["--gog-auth", code]) { line in
            // The engine's own error line says why, and carries no code or token.
            if line.hasPrefix("Cannot continue:") { reason = line }
        } onExit: { [weak self] code in
            guard let self else { return }
            self.engine.taskTitle = nil
            self.engine.status = code == 0 ? "Signed in to GOG." : "GOG sign-in did not finish."
            self.engine.report("GOG: \(self.engine.status)\(reason.isEmpty ? "" : " \(reason)")")
            self.refreshAccounts()
            if code == 0 { self.loadLibrary(.gog) }
            completion(code == 0)
        }
    }

    /// Epic: the authorization code from Epic's sign-in page goes to Legendary, which stores the
    /// tokens in Application Support/MGT Launcher/legendary. MGT Launcher never sees the password.
    func epicSignIn(code: String, completion: @escaping (Bool) -> Void) {
        engine.taskTitle = "Signing in to Epic Games"
        runLegendary(["auth", "--code", code], logged: false) { _ in } onExit: { [weak self] status in
            guard let self else { return }
            self.engine.taskTitle = nil
            Self.lockDownLegendaryFiles()
            let ok = status == 0 && self.epicSignedIn
            self.engine.status = ok ? "Signed in to Epic Games." : "Epic sign-in did not finish."
            self.engine.report("Epic: \(self.engine.status)")
            self.refreshAccounts()
            if ok { self.loadLibrary(.epic) }
            completion(ok)
        }
    }

    func signOut(_ store: Store) {
        let answer = Alerts.show("Sign out of \(store.title)?",
                                 "Installed games stay. You need to sign in again to install, update or sync cloud saves.",
                                 buttons: ["Sign Out", "Cancel"])
        guard answer == 0 else { return }
        switch store {
        case .gog:
            try? FileManager.default.removeItem(at: Paths.gogAuth)
            UserDefaults.standard.removeObject(forKey: "gogUserName")
            gogLibrary = []
        case .epic:
            runLegendary(["auth", "--delete"]) { _ in } onExit: { [weak self] _ in self?.refreshAccounts() }
            epicLibrary = []
        case .amazon:
            amazonSignOut()
        case .xbox:
            XboxSupport.shared.signOut()
            xboxLibrary = []
        }
        removeLibraryCache(store)
        engine.report("\(store.title): signed out")
        refreshAccounts()
    }

    private static func epicAccountName() -> String? {
        let url = Paths.legendaryConfig.appendingPathComponent("user.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["displayName"] as? String
    }

    /// Epic account id for cloud-save paths ({EpicID}). Read only that key from Legendary's file.
    static func epicAccountID() -> String? {
        let url = Paths.legendaryConfig.appendingPathComponent("user.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["account_id"] as? String
    }

    /// Tokens: owner-only.
    static func lockDownLegendaryFiles() {
        for name in ["user.json", "config.ini"] {
            let path = Paths.legendaryConfig.appendingPathComponent(name).path
            if FileManager.default.fileExists(atPath: path) {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            }
        }
    }

    // MARK: Libraries

    func loadLibrary(_ store: Store) {
        guard isSignedIn(store), !loading.contains(store) else { return }
        loading.insert(store)
        libraryErrors.removeValue(forKey: store)
        switch store {
        case .xbox:
            XboxSupport.shared.loadLibrary { [weak self] result in
                guard let self else { return }
                self.loading.remove(.xbox)
                switch result {
                case .success(let games):
                    // Xbox titles carry " (PC)", "- Windows" and ®/™; the anti-cheat list knows the plain name.
                    self.xboxLibrary = games.map { game in
                        var game = game
                        let plain = game.title.replacingOccurrences(of: "®", with: "").replacingOccurrences(of: "™", with: "")
                            .replacingOccurrences(of: " (PC)", with: "").replacingOccurrences(of: " - Windows", with: "")
                        game.antiCheat = self.antiCheat[Self.key(plain)] ?? self.antiCheat[Self.key(game.title)] ?? false
                        return game
                    }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                    self.saveLibraryCache(.xbox, self.xboxLibrary)
                case .failure(let error):
                    self.failedLibrary(.xbox, error.localizedDescription)
                }
            }
        case .amazon:
            loadAmazonLibrary()
        case .gog:
            var json = ""
            engine.runTask(["--gog-library"]) { line in
                if line.hasPrefix("gog-library ") { json = String(line.dropFirst("gog-library ".count)) }
            } onExit: { [weak self] code in
                guard let self else { return }
                self.loading.remove(.gog)
                struct Entry: Decodable { var id: String; var title: String; var image: String?; var url: String?; var windows: Bool? }
                guard code == 0, let entries = try? JSONDecoder().decode([Entry].self, from: Data(json.utf8)) else {
                    self.failedLibrary(.gog, "The GOG library could not be loaded.")
                    return
                }
                self.gogLibrary = entries.filter { $0.windows ?? true }.map {
                    StoreGame(store: .gog, storeID: $0.id, title: $0.title, imageURL: $0.image.flatMap(URL.init(string:)),
                              pageURL: $0.url.flatMap(URL.init(string:)), antiCheat: self.antiCheat[Self.key($0.title)] ?? false)
                }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                self.saveLibraryCache(.gog, self.gogLibrary)
            }
        case .epic:
            var output = ""
            runLegendary(["list", "--json", "--platform", "Windows"], logged: false) { line in
                output += line + "\n"
            } onExit: { [weak self] code in
                guard let self else { return }
                self.loading.remove(.epic)
                Self.lockDownLegendaryFiles()
                // Legendary's status lines ("[cli] INFO: …") arrive on the same pipe; the list is the line that is JSON.
                let list = output.split(separator: "\n").first { $0.hasPrefix("[{") || $0 == "[]" }
                guard code == 0, let list,
                      let array = try? JSONSerialization.jsonObject(with: Data(list.utf8)) as? [[String: Any]] else {
                    self.failedLibrary(.epic, "The Epic library could not be loaded.")
                    return
                }
                self.epicLibrary = array.compactMap { item -> StoreGame? in
                    guard let app = item["app_name"] as? String, let title = item["app_title"] as? String else { return nil }
                    let metadata = item["metadata"] as? [String: Any] ?? [:]
                    let images = metadata["keyImages"] as? [[String: Any]] ?? []
                    let tall = images.first { ($0["type"] as? String) == "DieselGameBoxTall" } ?? images.first
                    let namespace = metadata["namespace"] as? String
                    let broken = self.antiCheat[namespace ?? ""] ?? self.antiCheat[Self.key(title)] ?? false
                    return StoreGame(store: .epic, storeID: app, title: title,
                                     imageURL: (tall?["url"] as? String).flatMap(URL.init(string:)),
                                     pageURL: nil, antiCheat: broken, namespace: namespace)
                }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                self.saveLibraryCache(.epic, self.epicLibrary)
            }
        }
    }

    // MARK: Anti-cheat (AreWeAntiCheatYet list)

    /// Games whose anti-cheat (EAC, BattlEye …) is known not to work under Wine/Proton.
    private func loadAntiCheatList() {
        let cache = Paths.storeCache.appendingPathComponent("areweanticheatyet.json")
        let fresh = ((try? cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            > Date().addingTimeInterval(-7 * 86_400)
        if let data = try? Data(contentsOf: cache) { parseAntiCheat(data) }
        guard !fresh, let url = URL(string: "https://raw.githubusercontent.com/AreWeAntiCheatYet/AreWeAntiCheatYet/HEAD/games.json") else { return }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url), !data.isEmpty else { return }
            try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cache)
            parseAntiCheat(data)
        }
    }

    private func parseAntiCheat(_ data: Data) {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        var map: [String: Bool] = [:]
        for entry in list {
            let status = (entry["status"] as? String ?? "").lowercased()
            let broken = ["broken", "denied", "planned"].contains(status)
            guard broken else { continue }
            if let name = entry["name"] as? String { map[Self.key(name)] = true }
            if let stores = entry["storeIds"] as? [String: Any], let epic = stores["epic"] as? [String: Any],
               let namespace = epic["namespace"] as? String {
                map[namespace] = true
            }
        }
        antiCheat = map
    }

    func usesBrokenAntiCheat(_ game: Game, profile: BundledProfile?) -> Bool {
        if profile?.antiCheat == true { return true }
        if let namespace = profile?.store(.epic)?.namespace, antiCheat[namespace] == true { return true }
        return antiCheat[Self.key(game.name)] ?? false
    }

    static func key(_ title: String) -> String {
        title.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    // MARK: Installs

    /// Installs (or with `update` updates) a store game into `folder`. Progress lands in `installs[gameID]`.
    func install(gameID: String, title: String, store: Store, storeID: String, into folder: URL,
                 update: Bool = false, includeDLC: Bool = false, completion: @escaping (URL?) -> Void) {
        guard installs[gameID] == nil else { return }
        clearEnded(gameID)
        installs[gameID] = InstallProgress(store: store, title: title, action: update ? "Updating" : "Installing")
        if !update {
            let before = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            // A resumed download keeps the first start's list, so its folder still counts as the download's.
            let earlier = downloads[gameID].map { Set($0.before) } ?? Set(before)
            downloads[gameID] = DownloadRecord(store: store, storeID: storeID, title: title, folder: folder.path,
                                               includeDLC: includeDLC, before: before.filter { earlier.contains($0) })
            saveDownloads()
        }
        if !update, store != .xbox {
            // The total of a first install: the download size, found before or now (GOG takes a few seconds).
            if downloadSize(store: store, id: storeID) != nil { applyDownloadSize(store: store, id: storeID) }
            else { installSize(store: store, id: storeID) { _ in } }
        }
        engine.report("\(store.title): \(update ? "updating" : "installing") \(title) (\(storeID)) into \(folder.path)")
        libraryIsStale(store)
        let onLine: (String) -> Void = { [weak self] line in self?.progressLine(line, gameID: gameID) }
        switch store {
        case .gog:
            engine.runTask(["--gog-download", folder.path, "--gog-id", storeID, "--gog-title", title] + (includeDLC ? ["--with-dlc"] : []), onLine: onLine) { [weak self] code in
                guard let self else { return }
                if self.installExited(gameID) { return }
                let cancelled = self.installs[gameID] == nil
                self.installs.removeValue(forKey: gameID)
                self.finishInstall(gameID: gameID, title: title, store: store, ok: code == 0, cancelled: cancelled)
                completion(code == 0 ? folder : nil)
            }
        case .epic:
            var arguments = ["install", storeID, "--base-path", folder.path, "--platform", "Windows", "-y", "--skip-sdl"]
            if !includeDLC { arguments.append("--skip-dlcs") }
            if update { arguments = ["install", storeID, "--update-only", "-y", "--skip-sdl", "--skip-dlcs"] }
            let start = { [weak self] in
                guard let self else { return }
                // Cancelled while Legendary's old record was being removed.
                guard self.installs[gameID] != nil else { return completion(nil) }
                var reason: String?
                let process = self.runLegendary(arguments, onLine: { line in
                    onLine(line)
                    if let found = Self.legendaryReason(line) { reason = found }
                }) { [weak self] code in
                    guard let self else { return }
                    if self.installExited(gameID) { return }
                    let cancelled = self.installs[gameID] == nil
                    self.installs.removeValue(forKey: gameID)
                    if update && cancelled {
                        self.reportCancelled("Updating", gameID: gameID, title: title)
                    } else {
                        self.finishInstall(gameID: gameID, title: title, store: store, ok: code == 0, cancelled: cancelled, reason: reason)
                    }
                    guard code == 0 else { return completion(nil) }
                    self.epicInstalledExe(storeID) { exe in completion(exe ?? folder) }
                }
                if let process {
                    self.installProcesses[gameID] = process
                    self.installs[gameID]?.pid = process.processIdentifier
                }
            }
            // A new install goes where the user chose: Legendary's earlier record of the game (another folder, a drive
            // that is gone) would make it work on that folder instead, so it is removed first.
            if update { start() } else { epicDropRecord(app: storeID, title: title) { _ in start() } }
        case .amazon:
            amazonRun(update ? "update" : "install", gameID: gameID, title: title, id: storeID, into: folder,
                      onLine: onLine, completion: completion)
        case .xbox:
            XboxSupport.shared.install(gameID: gameID, title: title, productID: storeID, into: folder, update: update, completion: completion)
        }
    }

    /// `reason`: the store tool's own words when it refused (Legendary's error line); shown to the user.
    func finishInstall(gameID: String? = nil, title: String, store: Store, ok: Bool, cancelled: Bool, reason: String? = nil) {
        // A new game's files are complete (or not): its DLSS default is decided once the install is off the list.
        defer { Task { GameNotes.shared.checkOpenDefaults() } }
        if let gameID, !cancelled {
            ended.removeAll { $0.id == gameID }
            ended.append(EndedDownload(id: gameID, store: store, title: title, action: lastProgress[gameID]?.action ?? "Installing",
                                       ok: ok, reason: reason, at: Date()))
        }
        // Every store's tool keeps what it has (Xbox: Xodus's saved partial files, checked 2026-11-17).
        let stopped = "The download of \(title) was cancelled."
        engine.status = ok ? "\(title) is installed." : (cancelled ? stopped : "The \(store.title) download of \(title) did not finish.")
        engine.report("\(store.title): \(engine.status)")
        if !ok, !cancelled, let reason {
            Alerts.notify("The \(store.title) download of \(title) did not finish", "\(store.short) said: \(reason)")
        }
    }

    /// The store tool's own reason in one of its output lines: Legendary's "[cli] ERROR: …" or a Python error
    /// ("PermissionError: No write access to …"). Lines that could carry sign-in data are never taken.
    nonisolated static func legendaryReason(_ line: String) -> String? {
        let folded = line.lowercased()
        guard !line.hasPrefix("[PYI"), !folded.contains("token"), !folded.contains("code=") else { return nil }
        if let range = line.range(of: "] ERROR: ") { return String(line[range.upperBound...]) }
        if line.range(of: #"^[A-Za-z]+Error: \S"#, options: .regularExpression) != nil { return line }
        return nil
    }

    /// Removes Legendary's record of a game (its entry in installed.json; no file is touched), so Install and Import
    /// from Folder work on the folder the user chose (our game record is the truth, the launcher
    /// does not second-guess it). Completion: true when Legendary has no record of the game any more.
    func epicDropRecord(app: String, title: String, completion: @escaping (Bool) -> Void) {
        guard let old = epicRegisteredFolder(app) else { return completion(true) }
        runLegendary(["uninstall", app, "--keep-files", "-y"]) { [weak self] code in
            guard let self else { return }
            let gone = self.epicRegisteredFolder(app) == nil
            self.engine.report(gone ? "Epic: Legendary's old record of \(title) (\(old.path)) removed; no files touched"
                                    : "Epic: Legendary kept its old record of \(title) (\(old.path)); exit \(code)")
            completion(gone)
        }
    }

    func progressLine(_ line: String, gameID: String) {
        guard var progress = installs[gameID] else { return }
        if line.hasPrefix("gog-pid ") {
            progress.pid = Int32(line.dropFirst("gog-pid ".count)) ?? 0
        } else if line.hasPrefix("gog-progress ") {
            let fields = line.split(separator: " ")
            if fields.count >= 5 {
                progress.percent = Double(fields[1]) ?? progress.percent
                progress.downloadedMiB = Double(fields[2]) ?? progress.downloadedMiB
                progress.speedMiB = Double(fields[3]) ?? progress.speedMiB
                progress.eta = fields[4] == "-" ? "" : String(fields[4])
            }
        } else if let match = line.range(of: #"Progress:\s*([0-9.]+)%?"#, options: .regularExpression) {
            // Legendary: "= Progress: 3.11% (91/2928), Running for 00:00:10, ETA: 00:05:18";
            // nile: "= Progress: 3.11 91/2928, Running for: 00:00:10, ETA: 00:05:18"
            let number = line[match].filter { $0.isNumber || $0 == "." }
            progress.percent = Double(number) ?? progress.percent
            if let eta = line.range(of: #"ETA: [0-9:]+"#, options: .regularExpression) {
                progress.eta = String(line[eta].dropFirst(5))
            }
        } else if let match = line.range(of: #"Downloaded: [0-9.]+ MiB"#, options: .regularExpression) {
            progress.downloadedMiB = Double(line[match].dropFirst(12).dropLast(4)) ?? progress.downloadedMiB
        } else if let match = line.range(of: #"Download\s+-\s*[0-9.]+ MiB/s"#, options: .regularExpression) {
            let text = line[match]
            if let number = text.range(of: #"[0-9.]+"#, options: .regularExpression) {
                progress.speedMiB = Double(text[number]) ?? progress.speedMiB
            }
        } else if !line.lowercased().contains("token") && Engine.isProblem(line) {
            engine.report("\(progress.store.title): \(line)")
        }
        installs[gameID] = progress
    }

    /// Pause: a first install's tool is stopped and its files kept (Resume starts it again, also after a restart);
    /// an update is frozen in place (SIGSTOP) as before.
    func pauseInstall(_ gameID: String) {
        guard var progress = installs[gameID], progress.pid > 0, !progress.paused else { return }
        progress.paused = true
        installs[gameID] = progress
        if progress.isFirstInstall, downloads[gameID] != nil {
            pausing.insert(gameID)
            signal(progress, SIGCONT)
            signal(progress, SIGTERM)
            installProcesses[gameID]?.terminate()
        } else {
            signal(progress, SIGSTOP)
        }
    }

    func resumeInstall(_ gameID: String) {
        guard var progress = installs[gameID], progress.paused else { return }
        if progress.pid > 0 {
            signal(progress, SIGCONT)
            progress.paused = false
            installs[gameID] = progress
            return
        }
        guard let record = downloads[gameID], let game = GameLibrary.shared.game(gameID) else {
            installs.removeValue(forKey: gameID)
            return
        }
        let folder = URL(fileURLWithPath: record.folder, isDirectory: true)
        if !FileManager.default.fileExists(atPath: folder.path) {
            Alerts.show("\(record.title) can't resume", "Its folder \(record.folder) is not there. If it is on an external drive, connect it, then press Resume again.")
            return
        }
        installs.removeValue(forKey: gameID)
        Launcher.shared.install(game, from: record.store, into: folder, includeDLC: record.includeDLC)
        // The new run starts at 0; show what was there until its first progress line.
        if var fresh = installs[gameID], fresh.downloadedMiB == 0 {
            fresh.percent = record.percent
            fresh.downloadedMiB = record.downloadedMiB
            fresh.totalMiB = record.totalMiB
            installs[gameID] = fresh
        }
    }

    /// Cancel from a button or menu. A first install asks and then moves what it downloaded to the Trash; a repair
    /// or update asks first (files being replaced may be left incomplete) and keeps everything.
    func requestCancel(_ gameID: String) {
        guard let progress = installs[gameID] else { return }
        if progress.isFirstInstall, let record = downloads[gameID] {
            let folders = createdFolders(record)
            let size = folders.reduce(Int64(0)) { $0 + XboxSupport.folderSize($1) }
            let amount = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
            let detail = folders.isEmpty
                ? "Nothing it downloaded is found in \(record.folder) as its own folder, so nothing is deleted."
                : "The \(amount) downloaded so far (\(folders.map(\.lastPathComponent).joined(separator: ", "))) moves to the Trash."
            let answer = Alerts.show("Cancel the download of \(progress.title)?", detail,
                                     buttons: ["Cancel Download", "Keep Downloading"])
            guard answer == 0, installs[gameID] != nil else { return }
            discard(gameID, folders: folders)
            return
        }
        if progress.changesFiles {
            let answer = Alerts.show("Stop \(progress.action.lowercased()) \(progress.title)?",
                                     "Files that were being replaced may be incomplete until you run Verify and Repair Files again.",
                                     buttons: ["Stop", "Keep Going"])
            guard answer == 0, installs[gameID] != nil else { return }
        }
        cancelInstall(gameID)
    }

    /// Stops a first install and, once its tool has ended (at most 20 s), moves its folders to the Trash.
    private func discard(_ gameID: String, folders: [URL]) {
        let progress = installs[gameID]
        let process = installProcesses[gameID]
        cancelInstall(gameID)
        if let record = downloads.removeValue(forKey: gameID) {
            saveDownloads()
            // Legendary's resume file would make a later install skip files that went to the Trash.
            if record.store == .epic {
                try? FileManager.default.removeItem(at: Paths.legendaryConfig.appendingPathComponent("tmp/\(record.storeID).resume"))
            }
        }
        let title = progress?.title ?? "The game"
        Task { @MainActor in
            for _ in 0..<40 {
                let running = (process?.isRunning ?? false) || ((progress?.pid ?? 0) > 0 && kill(progress!.pid, 0) == 0)
                if !running { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            var moved = 0
            for folder in folders where (try? FileManager.default.trashItem(at: folder, resultingItemURL: nil)) != nil { moved += 1 }
            self.engine.status = moved > 0 ? "The download of \(title) was cancelled; its files are in the Trash." : "The download of \(title) was cancelled."
            self.engine.report("\(progress?.store.title ?? "Store"): \(self.engine.status) \(folders.map(\.path).joined(separator: ", "))")
        }
    }

    /// The status line and note after a cancelled verify, repair or update (a cancelled install has its own).
    func reportCancelled(_ progress: String, gameID: String, title: String) {
        if progress == "Repairing" || progress == "Updating" {
            let what = progress == "Repairing" ? "repair" : "update"
            engine.status = "The \(what) of \(title) was stopped. Run Verify and Repair Files before playing."
            engine.failureNote[gameID] = "The \(what) was stopped; some files may be incomplete. Run Verify and Repair Files."
        } else {
            engine.status = "Verifying \(title) was cancelled."
        }
        engine.report("\(title): \(engine.status)")
    }

    /// Keeps the store tool's process, so Cancel can stop it.
    func track(_ process: Process?, gameID: String) {
        guard let process else { return }
        installProcesses[gameID] = process
        installs[gameID]?.pid = process.processIdentifier
    }

    func cancelInstall(_ gameID: String) {
        guard let progress = installs[gameID] else { return }
        installs.removeValue(forKey: gameID)
        pausing.remove(gameID)
        if progress.pid > 0 {
            signal(progress, SIGCONT)
            signal(progress, SIGTERM)
        }
        installProcesses[gameID]?.terminate()
    }

    private func signal(_ progress: InstallProgress, _ value: Int32) {
        // gogdl runs in its own process group; Legendary is a single process with workers.
        if progress.store == .gog { kill(-progress.pid, value) } else { kill(progress.pid, value) }
    }

    // MARK: Epic specifics

    /// The installed exe of an Epic game, from Legendary's database.
    func epicInstalledExe(_ app: String, completion: @escaping (URL?) -> Void) {
        var output = ""
        runLegendary(["list-installed", "--json"], logged: false) { line in output += line + "\n" } onExit: { _ in
            // Status lines ("[cli] INFO: …") share the pipe; the list is the line that is JSON.
            guard let list = output.split(separator: "\n").first(where: { $0.hasPrefix("[{") || $0 == "[]" }),
                  let array = try? JSONSerialization.jsonObject(with: Data(list.utf8)) as? [[String: Any]],
                  let item = array.first(where: { ($0["app_name"] as? String) == app }),
                  let path = item["install_path"] as? String, let exe = item["executable"] as? String else {
                completion(nil)
                return
            }
            completion(URL(fileURLWithPath: path).appendingPathComponent(exe.replacingOccurrences(of: "\\", with: "/")))
        }
    }

    func epicVerify(_ game: Game, completion: @escaping (Bool) -> Void) {
        guard let app = game.epicAppName else { return completion(false) }
        installs[game.id] = InstallProgress(store: .epic, title: game.name, action: "Verifying")
        var failed = false
        let verify = runLegendary(["verify", app], onLine: { [weak self] line in
            if line.contains("Verification failed") { failed = true }
            self?.progressLine(line, gameID: game.id)
        }) { [weak self] code in
            guard let self else { return }
            let cancelled = self.installs[game.id] == nil
            self.installs.removeValue(forKey: game.id)
            self.installProcesses.removeValue(forKey: game.id)
            if cancelled {
                self.reportCancelled("Verifying", gameID: game.id, title: game.name)
                return completion(false)
            }
            if code == 0 && !failed {
                self.engine.status = "\(game.name): all files are fine."
                self.engine.failureNote.removeValue(forKey: game.id)
                completion(true)
                return
            }
            // Asked from the run loop: this runs in Legendary's completion (see Alerts.ask).
            Alerts.ask("Some files of \(game.name) are missing or damaged",
                       "Repair downloads the damaged files again.", buttons: ["Repair", "Cancel"]) { answer in
                guard answer == 0 else { return completion(false) }
                self.installs[game.id] = InstallProgress(store: .epic, title: game.name, action: "Repairing")
                let repair = self.runLegendary(["repair", app, "-y"], onLine: { [weak self] line in self?.progressLine(line, gameID: game.id) }) { [weak self] code in
                    guard let self else { return }
                    let cancelled = self.installs[game.id] == nil
                    self.installs.removeValue(forKey: game.id)
                    self.installProcesses.removeValue(forKey: game.id)
                    if cancelled {
                        self.reportCancelled("Repairing", gameID: game.id, title: game.name)
                    } else {
                        self.engine.status = code == 0 ? "\(game.name) was repaired." : "The repair of \(game.name) did not finish."
                        if code == 0 { self.engine.failureNote.removeValue(forKey: game.id) }
                    }
                    completion(code == 0 && !cancelled)
                }
                self.track(repair, gameID: game.id)
            }
        }
        track(verify, gameID: game.id)
    }

    /// A GOG game's top folder: where MGT Launcher installed it, or the folder above the exe holding goggame-<id>.info.
    /// An install folder that doesn't hold the .exe is an old one: Verify and Update would fill it with a second copy.
    static func gogRoot(_ game: Game) -> URL? {
        if let folder = game.installFolder, InstallFolderRecord.old(folder: folder, exe: game.exePath) == nil { return URL(fileURLWithPath: folder, isDirectory: true) }
        guard let id = game.gogID, var folder = game.exeURL?.deletingLastPathComponent() else { return nil }
        for _ in 0..<4 {
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent("goggame-\(id).info").path) { return folder }
            folder.deleteLastPathComponent()
        }
        return game.exeURL?.deletingLastPathComponent()
    }

    enum UpdateCheck { case upToDate(String), available(installed: String, latest: String), failed(String) }

    /// Asks the store whether a newer version than the installed one exists.
    func checkUpdate(_ game: Game, completion: @escaping (UpdateCheck) -> Void) {
        if game.source == .amazon { return amazonUpdateCheck(game, completion: completion) }
        if game.source == .xbox { return XboxSupport.shared.checkUpdate(game, completion: completion) }
        if game.source == .epic, let app = game.epicAppName {
            var lines: [String] = []
            _ = runLegendary(["list-installed", "--check-updates", "--csv"], logged: false) { lines.append($0) } onExit: { code in
                completion(Self.epicUpdateCheck(lines, app: app, exit: code))
            }
            return
        }
        guard let id = game.gogID, let folder = Self.gogRoot(game) else {
            return completion(.failed("This game's GOG folder was not found."))
        }
        var json = ""
        engine.runTask(["--gog-check-update", folder.path, "--gog-id", id]) { line in
            if line.hasPrefix("gog-update ") { json = String(line.dropFirst("gog-update ".count)) }
        } onExit: { code in
            struct Answer: Decodable { var installedVersion: String; var latestVersion: String; var available: Bool }
            guard code == 0, let answer = try? JSONDecoder().decode(Answer.self, from: Data(json.utf8)) else {
                return completion(.failed("GOG did not answer."))
            }
            completion(answer.available ? .available(installed: answer.installedVersion, latest: answer.latestVersion)
                                        : .upToDate(answer.installedVersion))
        }
    }

    // MARK: Update checks in the install window

    /// The last answer to an update check, by library game id, for this run of the app (the install window's rows
    /// and Check for Update both fill it). Not saved: a new run asks again.
    @Published private(set) var updateChecks: [String: UpdateCheck] = [:]
    @Published private(set) var checkingUpdates: Set<String> = []
    private var pendingUpdateChecks: [String] = []

    /// Stores whose install window checks the installed games for updates: those with no other way to see one.
    nonisolated static func windowChecksUpdates(_ store: Store) -> Bool { store == .xbox }

    /// Checks this store's installed library games in the background, three at a time; a game already answered this
    /// run is not asked again unless `again` (the window's reload button).
    func checkInstalledForUpdates(_ store: Store, again: Bool = false) {
        guard Self.windowChecksUpdates(store), isSignedIn(store) else { return }
        let games = GameLibrary.shared.games.filter { $0.source.store == store && Launcher.shared.canUpdate($0) }
        if again { for game in games { updateChecks.removeValue(forKey: game.id) } }
        for game in games where updateChecks[game.id] == nil && !checkingUpdates.contains(game.id)
            && !pendingUpdateChecks.contains(game.id) {
            pendingUpdateChecks.append(game.id)
        }
        startUpdateChecks()
    }

    private func startUpdateChecks() {
        while checkingUpdates.count < 3, !pendingUpdateChecks.isEmpty {
            let id = pendingUpdateChecks.removeFirst()
            guard let game = GameLibrary.shared.game(id), installs[id] == nil else { continue }
            checkingUpdates.insert(id)
            checkUpdate(game) { [weak self] result in
                guard let self else { return }
                self.checkingUpdates.remove(id)
                self.updateChecks[id] = result
                self.startUpdateChecks()
            }
        }
    }

    func recordUpdateCheck(_ gameID: String, _ result: UpdateCheck?) {
        updateChecks[gameID] = result
    }

    /// Legendary's CSV: a header row, then one row per installed game; columns found by name.
    private static func epicUpdateCheck(_ lines: [String], app: String, exit: Int32) -> UpdateCheck {
        let rows = lines.filter { !$0.hasPrefix("[") }.map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
        guard exit == 0, let header = rows.first(where: { $0.first == "App name" }),
              let row = rows.first(where: { $0.first == app }) else {
            return .failed("Epic did not answer, or the game is not in Legendary's list.")
        }
        func column(_ name: String) -> String? {
            header.firstIndex { $0.caseInsensitiveCompare(name) == .orderedSame }.flatMap { $0 < row.count ? row[$0] : nil }
        }
        let installed = column("Installed version") ?? ""
        let latest = column("Available version") ?? ""
        if let flag = column("Update available") {
            return flag.lowercased() == "true" ? .available(installed: installed, latest: latest) : .upToDate(installed)
        }
        guard !latest.isEmpty else { return .failed("Epic gave no version for this game.") }
        return installed == latest ? .upToDate(installed) : .available(installed: installed, latest: latest)
    }

    /// Updates a GOG game in its own folder; only what changed is downloaded.
    func gogUpdate(_ game: Game, completion: @escaping (Bool) -> Void) {
        guard let id = game.gogID, let folder = Self.gogRoot(game) else { return completion(false) }
        installs[game.id] = InstallProgress(store: .gog, title: game.name, action: "Updating")
        engine.report("GOG: updating \(game.name) (\(id)) in \(folder.path)")
        engine.runTask(["--gog-update", folder.path, "--gog-id", id, "--gog-title", game.name],
                       onLine: { [weak self] line in self?.progressLine(line, gameID: game.id) }) { [weak self] code in
            guard let self else { return }
            let cancelled = self.installs[game.id] == nil
            self.installs.removeValue(forKey: game.id)
            if cancelled { self.reportCancelled("Updating", gameID: game.id, title: game.name); return completion(false) }
            self.engine.status = code == 0 ? "\(game.name) is up to date." : "Updating \(game.name) did not finish."
            completion(code == 0)
        }
    }

    func gogVerify(_ game: Game, completion: @escaping (Bool) -> Void) {
        guard let id = game.gogID, let folder = Self.gogRoot(game) else { return completion(false) }
        installs[game.id] = InstallProgress(store: .gog, title: game.name, action: "Verifying")
        engine.runTask(["--gog-repair", folder.path, "--gog-id", id, "--gog-title", game.name],
                       onLine: { [weak self] line in self?.progressLine(line, gameID: game.id) }) { [weak self] code in
            guard let self else { return }
            let cancelled = self.installs[game.id] == nil
            self.installs.removeValue(forKey: game.id)
            // GOG's repair verifies and downloads in one run, so a stop can leave a file half-replaced.
            if cancelled { self.reportCancelled("Repairing", gameID: game.id, title: game.name); return completion(false) }
            self.engine.status = code == 0 ? "\(game.name): files verified." : "Verifying \(game.name) did not finish."
            if code == 0 { self.engine.failureNote.removeValue(forKey: game.id) }
            completion(code == 0)
        }
    }

    /// Removes an Epic game's files through Legendary (asks first). The Wine prefix and saves stay.
    func epicUninstall(_ game: Game, completion: @escaping (Bool) -> Void) {
        guard let app = game.epicAppName else { return completion(false) }
        let answer = Alerts.show("Uninstall \(game.name)?",
                                 "The game files are deleted from disk. Saves and the game's Wine environment stay.",
                                 buttons: ["Uninstall", "Cancel"])
        guard answer == 0 else { return completion(false) }
        runLegendary(["uninstall", app, "-y"]) { _ in } onExit: { [weak self] code in
            self?.engine.status = code == 0 ? "\(game.name) was uninstalled." : "Uninstalling \(game.name) did not finish."
            completion(code == 0)
        }
    }

    /// Legendary forgets the game but keeps its files: MGT Launcher moves them to the Trash itself.
    func epicForget(_ game: Game) {
        guard let app = game.epicAppName else { return }
        runLegendary(["uninstall", app, "--keep-files", "-y"]) { _ in } onExit: { [weak self] code in
            if code != 0 { self?.engine.report("Epic: Legendary could not forget \(game.name) (exit \(code))") }
        }
    }

    /// The folder Legendary has this game registered at (its installed.json), or nil.
    func epicRegisteredFolder(_ app: String) -> URL? {
        let url = Paths.legendaryConfig.appendingPathComponent("installed.json")
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]],
              let path = list[app]?["install_path"] as? String else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The game's top folder for a copy whose .exe is `exe`: Legendary's record names the .exe's place inside the game
    /// ("Binaries/Win64/Game.exe"), so the top folder is the .exe's path without it; else the .exe's own folder.
    func epicCopyRoot(_ app: String, exe: URL) -> URL {
        epicRecordRoot(app, exe: exe) ?? exe.deletingLastPathComponent()
    }

    /// The .exe's place inside the game in Legendary's record ("Bin/Game.exe"), or nil.
    func epicRecordExe(_ app: String) -> String? {
        let url = Paths.legendaryConfig.appendingPathComponent("installed.json")
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]],
              let relative = (list[app]?["executable"] as? String)?.replacingOccurrences(of: "\\", with: "/"), !relative.isEmpty
        else { return nil }
        return relative
    }

    /// The top folder of the copy holding `exe`, from the .exe's place inside the game in Legendary's record; nil
    /// when Legendary has no record of the game or its .exe is not at that place under `exe`.
    func epicRecordRoot(_ app: String, exe: URL) -> URL? {
        guard let relative = epicRecordExe(app) else { return nil }
        let path = exe.standardizedFileURL.path
        guard path.lowercased().hasSuffix("/" + relative.lowercased()) else { return nil }
        return URL(fileURLWithPath: String(path.dropLast(relative.count + 1)), isDirectory: true)
    }

    /// The folder a store's record should name for this game: our record's install folder when it holds the .exe,
    /// else (Epic) the top folder from Legendary's record of the .exe's place, (Amazon) the folder with fuel.json.
    func storeRoot(of game: Game, store: Store) -> URL? {
        guard let exe = game.exeURL else { return nil }
        if let folder = game.installFolder {
            let path = URL(fileURLWithPath: folder).standardizedFileURL.path
            if exe.standardizedFileURL.path.hasPrefix(path + "/") { return URL(fileURLWithPath: path, isDirectory: true) }
        }
        switch store {
        case .epic: return game.epicAppName.map { epicCopyRoot($0, exe: exe) }
        case .amazon: return Launcher.storeRoot(marker: "fuel.json", from: exe.deletingLastPathComponent()) ?? exe.deletingLastPathComponent()
        default: return nil
        }
    }

    /// The folder the store's own record names for the game (Legendary's or nile's), or nil.
    func storeRecordFolder(_ store: Store, id: String) -> URL? {
        switch store {
        case .epic: return epicRegisteredFolder(id)
        case .amazon: return Self.amazonInstalled(id)?.path
        default: return nil
        }
    }

    /// Whether the store's record names `root` (same place and name).
    func storeRecordMatches(_ store: Store, id: String, root: URL) -> Bool {
        guard let registered = storeRecordFolder(store, id: id) else { return false }
        let path = { (url: URL) in url.resolvingSymlinksInPath().standardizedFileURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        return path(registered) == path(root)
    }

    /// Points Legendary at another copy: it forgets the registered one (its files stay), then imports this one.
    func epicReimport(app: String, folder: URL, completion: @escaping (Bool) -> Void) {
        runLegendary(["uninstall", app, "--keep-files", "-y"]) { [weak self] code in
            guard let self, code == 0 else { return completion(false) }
            self.epicImport(app: app, folder: folder, completion: completion)
        }
    }

    /// Makes Legendary know a copy installed elsewhere (e.g. by Heroic), so launches can log in. With the DLCs the
    /// account owns, as Heroic imports.
    @discardableResult
    func epicImport(app: String, folder: URL, onLine: ((String) -> Void)? = nil, completion: @escaping (Bool) -> Void) -> Process? {
        // As Heroic: Legendary can exit 0 after an ERROR line, so either one counts as a failure.
        var error = false
        var reason: String?
        epicImportReason = nil
        return runLegendary(["import", "--with-dlcs", app, folder.path, "--platform", "Windows"], onLine: { line in
            if line.contains("ERROR:") { error = true }
            if let found = Self.legendaryReason(line) { reason = found }
            onLine?(line)
        }) { [weak self] code in
            let ok = code == 0 && !error
            if !ok { self?.epicImportReason = reason }
            completion(ok)
        }
    }

    /// A store's launch information (Epic through Legendary, Amazon through nile and fuel.json).
    struct EpicLaunch {
        var exe: URL
        var arguments: [String]    // secret: contain the login exchange code
        var workingDirectory: URL?
        /// Variables the store's DRM reads (Amazon); passed per launch.
        var environment: [String: String] = [:]
        /// The game's top folder (Epic's game_directory): an exe the user chose inside it is kept.
        var gameDirectory: URL?
    }

    /// Launch information from Legendary (online: includes the Epic login token). Never logged.
    func epicLaunchParameters(app: String, offline: Bool, completion: @escaping (Result<EpicLaunch, Error>) -> Void) {
        var output = ""
        var arguments = ["launch", app, "--json", "--skip-version-check"]
        if offline { arguments.append("--offline") }
        runLegendary(arguments, logged: false) { line in output += line + "\n" } onExit: { code in
            guard code == 0, let start = output.firstIndex(of: "{"),
                  let object = try? JSONSerialization.jsonObject(with: Data(output[start...].utf8)) as? [String: Any],
                  let directory = object["game_directory"] as? String, let executable = object["game_executable"] as? String else {
                completion(.failure(DriverError("Epic did not provide launch information. Sign in again, or turn off “Launch with Epic login”.")))
                return
            }
            var args: [String] = []
            for key in ["game_parameters", "egl_parameters", "user_parameters"] {
                args += (object[key] as? [String]) ?? []
            }
            let exe = URL(fileURLWithPath: directory).appendingPathComponent(executable.replacingOccurrences(of: "\\", with: "/"))
            let working = (object["working_directory"] as? String).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            completion(.success(EpicLaunch(exe: exe, arguments: args, workingDirectory: working,
                                           gameDirectory: URL(fileURLWithPath: directory, isDirectory: true))))
        }
    }

    /// Free games cannot be claimed through Legendary; this opens the store page instead.
    func openStorePage(_ ref: StoreRef) {
        guard let string = ref.url, let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }

    /// A first install of this store game that has no total yet gets the download size (Xbox's tool gives its own).
    private func applyDownloadSize(store: Store, id: String) {
        guard store != .xbox, let bytes = downloadSizes["\(store.rawValue):\(id)"] else { return }
        for (gameID, record) in downloads where record.store == store && record.storeID == id {
            guard var progress = installs[gameID], progress.totalMiB == 0 else { continue }
            progress.totalMiB = Double(bytes) / 1_048_576
            installs[gameID] = progress
        }
    }

    // MARK: Legendary

    /// Epic install sizes (bytes on disk) from Legendary's manifest info, by app name.
    private var epicSizes: [String: Int64] = [:]

    /// The size on disk of an Epic game, or nil while it is not known yet (then it is fetched in the background).
    private var sizes: [String: Int64] = [:]
    /// The download's size where the store's tool gives one ("<store>:<id>"): the total a first install shows.
    private var downloadSizes: [String: Int64] = [:]

    /// The download size of a store game, when installSize found it.
    func downloadSize(store: Store, id: String) -> Int64? { downloadSizes["\(store.rawValue):\(id)"] }

    /// The game's size before installing, from each store's tool: Epic (Legendary info for the Windows version: on a
    /// Mac, Legendary looks up the Mac version unless told, and most games have none; disk size), GOG (gogdl info:
    /// en-US disk size; takes about 9 seconds), Amazon (nile install --info: download size), Xbox (the store's listed
    /// download size). Cached per store and id; nil when the store does not say (logged). A first install of the game
    /// that is already running gets the download size as its total.
    func installSize(store: Store, id: String, completion: @escaping (Int64?) -> Void) {
        let key = "\(store.rawValue):\(id)"
        if let known = sizes[key] { return completion(known) }
        let done: (Int64?, Int64?) -> Void = { [weak self] size, download in
            Task { @MainActor in
                guard let self else { return completion(size) }
                if let size, size > 0 { self.sizes[key] = size }
                if let total = download ?? size, total > 0 {
                    self.downloadSizes[key] = total
                    self.applyDownloadSize(store: store, id: id)
                }
                if size == nil { self.engine.report("log \(store.title): no install size for \(id)") }
                completion(size)
            }
        }
        func number(_ pattern: String, in text: String) -> Int64? {
            guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
            return Int64(text[range].split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "")
        }
        switch store {
        case .epic:
            guard epicSignedIn else { return completion(nil) }
            var output = ""
            runLegendary(["info", id, "--json", "--platform", "Windows"], logged: false, onLine: { output += $0 + "\n" }, onExit: { [weak self] _ in
                let size = number(#""disk_size":\s*(\d+)"#, in: output)
                if let size { self?.epicSizes[id] = size }
                done(size, number(#""download_size":\s*(\d+)"#, in: output))
            })
        case .gog:
            let tool = Paths.tools.appendingPathComponent("gogdl_macos_arm64")
            guard gogSignedIn, FileManager.default.isExecutableFile(atPath: tool.path) else { return completion(nil) }
            let process = Process()
            process.executableURL = tool
            process.arguments = ["--auth-config-path", Paths.gogAuth.path, "info", id, "--platform", "windows", "--skip-dlcs"]
            var output = ""
            Engine.shared.run(process, onLine: { output += $0 + "\n" }) { _ in
                // {"size": {"en-US": {"download_size": …, "disk_size": …}, …}}: the language MGT installs.
                guard let start = output.range(of: #""en-US":\s*\{[^}]*\}"#, options: .regularExpression) else { return done(nil, nil) }
                let part = String(output[start])
                done(number(#""disk_size":\s*(\d+)"#, in: part), number(#""download_size":\s*(\d+)"#, in: part))
            }
        case .amazon:
            guard amazonSignedIn else { return completion(nil) }
            var output = ""
            _ = runNile(["install", id, "--info", "--json"], logged: false, onLine: { output += $0 + "\n" }) { _ in
                let size = number(#""download_size":\s*(\d+)"#, in: output)
                done(size, size)
            }
        case .xbox:
            Task { let size = await XboxSupport.downloadSize(id); done(size, nil) }
        }
    }

    /// Runs the bundled Legendary with MGT Launcher's own config folder. Output lines that mention tokens
    /// are never forwarded to the log.
    @discardableResult
    func runLegendary(_ arguments: [String], logged: Bool = true,
                      onLine: @escaping (String) -> Void, onExit: @escaping (Int32) -> Void) -> Process? {
        let process = Process()
        process.executableURL = Paths.legendary
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LEGENDARY_CONFIG_PATH"] = Paths.legendaryConfig.path
        process.environment = environment
        let command = arguments.first ?? ""
        return engine.run(process, onLine: { [weak self] line in
            let folded = line.lowercased()
            // Legendary's own messages ("[cli] ERROR: Game is already installed!") start with "[": kept. The
            // PyInstaller lines after a failed command (_socket, pyi_rth_multiprocessing) are noise: left out.
            let ownMessage = line.hasPrefix("[") && line.contains("] ") && !line.hasPrefix("[{") && !line.hasPrefix("[PYI")
            let noise = folded.contains("_socket") || folded.contains("pyi_rth") || folded.contains("pyimod")
            if logged && !noise && !folded.contains("token") && !folded.contains("code") && !line.hasPrefix("{")
                && (!line.hasPrefix("[") || ownMessage) {
                if Engine.isProblem(line) || folded.contains("error:") || folded.contains("info: ") && !folded.contains("progress:") {
                    self?.engine.report("Legendary \(command): \(line)")
                }
            }
            onLine(line)
        }, onExit: { code in
            Self.lockDownLegendaryFiles()
            onExit(code)
        })
    }

    func runLegendary(_ arguments: [String], logged: Bool = true, onExit: @escaping (Int32) -> Void) {
        runLegendary(arguments, logged: logged, onLine: { _ in }, onExit: onExit)
    }
}
