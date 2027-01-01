import Foundation

/// Amazon's login data from `nile auth --login --non-interactive`: the sign-in page and what `nile register` needs.
struct AmazonLogin: Decodable {
    var url: String
    var clientID: String
    var codeVerifier: String
    var serial: String

    enum CodingKeys: String, CodingKey {
        case url, clientID = "client_id", codeVerifier = "code_verifier", serial
    }
}

/// Amazon Games through nile (Resources/nile, run on the bundled Python): sign-in, library, install, update, verify, launch settings.
/// nile keeps its tokens and records in Application Support/MGT Launcher/nile (NILE_CONFIG_PATH), mode 600.
extension Stores {
    private static var nileFolder: URL { Paths.nileConfig.appendingPathComponent("nile", isDirectory: true) }

    private static func nileJSON(_ name: String) -> Any? {
        guard let data = try? Data(contentsOf: nileFolder.appendingPathComponent("\(name).json")) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    var amazonSignedIn: Bool {
        guard let user = Self.nileJSON("current_user") as? [String: Any] else { return false }
        return !((user["user_id"] as? String) ?? "").isEmpty
    }

    func refreshAmazonAccount() {
        let user = Self.nileJSON("current_user") as? [String: Any]
        amazonUser = amazonSignedIn ? ((user?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Amazon account") : nil
    }

    static func lockDownNileFiles() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: nileFolder.path)) ?? [] where name.hasSuffix(".json") {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: nileFolder.appendingPathComponent(name).path)
        }
    }

    /// Runs nile with MGT's config folder. Lines with tokens, codes or JSON are never logged.
    @discardableResult
    func runNile(_ arguments: [String], logged: Bool = true,
                 onLine: @escaping (String) -> Void = { _ in }, onExit: @escaping (Int32) -> Void) -> Process? {
        let process = Process()
        process.executableURL = Paths.python
        // -B and PYTHONDONTWRITEBYTECODE: no __pycache__ inside the signed bundle (as Engine does for launch.py).
        process.arguments = ["-I", "-B", Paths.nileRunner.path] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["NILE_CONFIG_PATH"] = Paths.nileConfig.path
        process.environment = environment
        let command = arguments.first ?? ""
        return Engine.shared.run(process, onLine: { line in
            let folded = line.lowercased()
            if logged && !folded.contains("token") && !folded.contains("code") && !line.hasPrefix("{") && !line.hasPrefix("[")
                && Engine.isProblem(line) {
                Engine.shared.report("nile \(command): \(line)")
            }
            onLine(line)
        }, onExit: { code in
            Self.lockDownNileFiles()
            onExit(code)
        })
    }

    /// Makes nile know a copy installed elsewhere (`nile import --path`, as Heroic does). nile checks every file
    /// against Amazon's manifest first and refuses a copy with missing or damaged files; it exits 0 either way, so
    /// its ERROR lines decide.
    @discardableResult
    func amazonImport(id: String, folder: URL, onLine: ((String) -> Void)? = nil, completion: @escaping (Bool) -> Void) -> Process? {
        var error = false
        var reason: String?
        amazonImportReason = nil
        return runNile(["import", "--path", folder.path, id], onLine: { line in
            if line.contains("ERROR") || line.contains("Failed import") {
                error = true
                let folded = line.lowercased()
                if !folded.contains("token"), !folded.contains("code=") {
                    reason = line.range(of: "ERROR: ").map { String(line[$0.upperBound...]) } ?? line
                }
            }
            onLine?(line)
        }) { [weak self] code in
            let ok = code == 0 && !error && Self.amazonInstalled(id) != nil
            if !ok { self?.amazonImportReason = reason }
            completion(ok)
        }
    }

    // MARK: Sign-in

    /// Step 1: nile makes the sign-in link (and the device data it registers afterwards).
    func amazonStartLogin(completion: @escaping (AmazonLogin?) -> Void) {
        var json = ""
        runNile(["auth", "--login", "--non-interactive"], logged: false, onLine: { line in
            if line.hasPrefix("{") { json = line }
        }) { [weak self] _ in
            let login = try? JSONDecoder().decode(AmazonLogin.self, from: Data(json.utf8))
            self?.amazonLogin = login
            completion(login)
        }
    }

    /// Step 2: the code from Amazon's final redirect registers this Mac as a device with nile. Never logged.
    func amazonSignIn(code: String, completion: @escaping (Bool) -> Void) {
        guard let login = amazonLogin else { return completion(false) }
        let engine = Engine.shared
        engine.taskTitle = "Signing in to Amazon"
        runNile(["register", "--code", code, "--client-id", login.clientID, "--code-verifier", login.codeVerifier,
                 "--serial", login.serial], logged: false) { [weak self] code in
            engine.taskTitle = nil
            self?.amazonLogin = nil
            self?.refreshAmazonAccount()
            let ok = code == 0 && (self?.amazonSignedIn ?? false)
            engine.report(ok ? "Amazon: signed in" : "Amazon: sign-in did not finish (exit \(code))")
            completion(ok)
        }
    }

    func amazonSignOut() {
        runNile(["auth", "--logout"]) { [weak self] _ in self?.refreshAmazonAccount() }
        amazonLibrary = []
    }

    // MARK: Library

    /// `library sync` (Amazon's list of entitlements), then `library list --json`.
    func loadAmazonLibrary() {
        runNile(["library", "sync"]) { [weak self] syncCode in
            guard let self else { return }
            var output = ""
            self.runNile(["library", "list", "--json"], logged: false, onLine: { output += $0 + "\n" }) { [weak self] code in
                guard let self else { return }
                self.loading.remove(.amazon)
                let list = output.split(separator: "\n").first { $0.hasPrefix("[") }
                guard code == 0, let list,
                      let array = try? JSONSerialization.jsonObject(with: Data(list.utf8)) as? [[String: Any]] else {
                    self.failedLibrary(.amazon, syncCode == 0 ? "The Amazon library could not be loaded." : "Amazon did not answer. Sign in again if this stays.")
                    return
                }
                var seen = Set<String>()
                self.amazonLibrary = array.compactMap { item -> StoreGame? in
                    guard let product = item["product"] as? [String: Any], let id = product["id"] as? String,
                          let title = product["title"] as? String, seen.insert(id).inserted else { return nil }
                    let detail = product["productDetail"] as? [String: Any]
                    let details = detail?["details"] as? [String: Any]
                    let image = (detail?["iconUrl"] as? String) ?? (details?["logoUrl"] as? String)
                    return StoreGame(store: .amazon, storeID: id, title: title, imageURL: image.flatMap(URL.init(string:)),
                                     pageURL: nil, antiCheat: self.antiCheat[Self.key(title)] ?? false)
                }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                self.saveLibraryCache(.amazon, self.amazonLibrary)
            }
        }
    }

    // MARK: Install, update, verify

    /// nile's record of an installed game: its folder and version.
    static func amazonInstalled(_ id: String) -> (path: URL, version: String)? {
        guard let list = nileJSON("installed") as? [[String: Any]],
              let entry = list.first(where: { ($0["id"] as? String) == id }),
              let path = entry["path"] as? String else { return nil }
        return (URL(fileURLWithPath: path, isDirectory: true), (entry["version"] as? String) ?? "")
    }

    /// The game's launch settings, from the fuel.json Amazon ships in the game folder.
    static func amazonFuel(_ folder: URL) -> (exe: URL, arguments: [String], workingDirectory: URL)? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("fuel.json")),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any],
              let main = object["Main"] as? [String: Any], let command = main["Command"] as? String else { return nil }
        let exe = folder.appendingPathComponent(command.replacingOccurrences(of: "\\", with: "/"))
        var working = folder
        if let sub = main["WorkingSubdirOverride"] as? String, !sub.isEmpty {
            working = folder.appendingPathComponent(sub.replacingOccurrences(of: "\\", with: "/"), isDirectory: true)
        }
        return (exe, (main["Args"] as? [String]) ?? [], working)
    }

    /// Install (into a sub-folder of `folder`), update or verify. Completion: the game's exe, or nil.
    func amazonRun(_ action: String, gameID: String, title: String, id: String, into folder: URL?,
                   onLine: @escaping (String) -> Void, completion: @escaping (URL?) -> Void) {
        // nile keeps its record when the game's folder is deleted, then answers "already installed" at once: a record
        // whose folder is gone is dropped first, so the install really downloads.
        if action == "install", let record = Self.amazonInstalled(id), !FileManager.default.fileExists(atPath: record.path.path) {
            Engine.shared.report("Amazon: \(title): nile's record points to a folder that is gone; installing anew")
            Self.forgetRecord(id)
        }
        var arguments = [action, id]
        if action == "install", let folder { arguments += ["--base-path", folder.path] }
        var failed = false
        let process = runNile(arguments, onLine: { line in
            if line.contains("ERROR") { failed = true }
            // nile's own messages (size, warnings, errors) go to the log; progress lines don't.
            if !line.contains("[PROGRESS]"), line.contains("INFO [DOWNLOAD]") || line.contains("WARNING") || line.contains("ERROR"),
               !line.lowercased().contains("token") {
                Engine.shared.report("nile \(action): \(line)")
            }
            onLine(line)
        }) { [weak self] code in
            guard let self else { return }
            if self.installExited(gameID) { return }
            let cancelled = self.installs[gameID] == nil
            self.installs.removeValue(forKey: gameID)
            let ok = code == 0 && !failed && Self.amazonInstalled(id) != nil
            if cancelled && action != "install" {
                self.reportCancelled(action == "update" ? "Updating" : "Repairing", gameID: gameID, title: title)
                return completion(nil)
            } else if action == "verify" {
                Engine.shared.status = ok ? "\(title): all files are fine." : "Verifying \(title) did not finish."
                if ok { Engine.shared.failureNote.removeValue(forKey: gameID) }
            } else {
                self.finishInstall(gameID: gameID, title: title, store: .amazon, ok: ok, cancelled: cancelled)
            }
            guard ok, let installed = Self.amazonInstalled(id) else { return completion(nil) }
            // nile can end an install early and still record it as done (seen 2026-11-04: 42 s for 11.6 GB, the large
            // files missing). The game's exe must be there; if not, nile's repair downloads what is missing, once.
            let exe = Self.amazonFuel(installed.path)?.exe
            if exe.map({ !FileManager.default.fileExists(atPath: $0.path) }) ?? true {
                let missing = exe?.lastPathComponent ?? "fuel.json"
                if action == "verify" {
                    Engine.shared.status = "\(title): the download didn't finish (\(missing) is missing). Try Verify and Repair Files again."
                    Engine.shared.report("Amazon: \(title): \(missing) still missing after repair")
                    return completion(nil)
                }
                Engine.shared.report("Amazon: \(title): \(missing) is missing after the download; repairing")
                self.installs[gameID] = InstallProgress(store: .amazon, title: title, action: "Repairing")
                return self.amazonRun("verify", gameID: gameID, title: title, id: id, into: nil, onLine: onLine, completion: completion)
            }
            completion(exe ?? installed.path)
        }
        if let process {
            installProcesses[gameID] = process
            installs[gameID]?.pid = process.processIdentifier
        }
    }

    func amazonVerify(_ game: Game, completion: @escaping (Bool) -> Void) {
        guard let id = game.amazonID else { return completion(false) }
        installs[game.id] = InstallProgress(store: .amazon, title: game.name, action: "Verifying")
        amazonRun("verify", gameID: game.id, title: game.name, id: id, into: nil,
                  onLine: { [weak self] in self?.progressLine($0, gameID: game.id) }) { completion($0 != nil) }
    }

    /// `list-updates --json`: the ids of installed games with a newer version.
    func amazonUpdateCheck(_ game: Game, completion: @escaping (UpdateCheck) -> Void) {
        guard let id = game.amazonID else { return completion(.failed("This game has no Amazon id.")) }
        let installed = Self.amazonInstalled(id)?.version ?? ""
        var output = ""
        runNile(["list-updates", "--json"], logged: false, onLine: { output += $0 + "\n" }) { code in
            guard code == 0, let line = output.split(separator: "\n").first(where: { $0.hasPrefix("[") }),
                  let ids = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String] else {
                return completion(.failed("Amazon did not answer, or nile doesn't know this game."))
            }
            completion(ids.contains(id) ? .available(installed: installed, latest: "") : .upToDate(installed))
        }
    }

    /// Remove with uninstall: the files go to the Trash (the Remove window does that); here nile forgets the game.
    func amazonForget(_ game: Game) {
        guard let id = game.amazonID else { return }
        Self.forgetRecord(id)
    }

    /// Drops one game from nile's installed.json, and its saved file list (manifests/<id>.raw), as nile's own uninstall
    /// does (nile has no command that keeps the files). With the file list left behind, nile compares the new download
    /// with it, finds nothing new, answers "Game is up to date" and records the game again without downloading.
    static func forgetRecord(_ id: String) {
        try? FileManager.default.removeItem(at: nileFolder.appendingPathComponent("manifests/\(id).raw"))
        let url = nileFolder.appendingPathComponent("installed.json")
        guard var list = nileJSON("installed") as? [[String: Any]] else { return }
        list.removeAll { ($0["id"] as? String) == id }
        if let data = try? JSONSerialization.data(withJSONObject: list) {
            try? data.write(to: url, options: .atomic)
            lockDownNileFiles()
        }
    }

    // MARK: Launch

    /// The variables Amazon's DRM stand-in reads, from `nile launch --json` (a dry run; it also fetches Amazon's SDK
    /// once). The account's display name is left out so it never reaches the log.
    func amazonLaunchParameters(_ game: Game, completion: @escaping (EpicLaunch?) -> Void) {
        guard let id = game.amazonID, let installed = Self.amazonInstalled(id), let fuel = Self.amazonFuel(installed.path) else {
            return completion(nil)
        }
        var output = ""
        runNile(["launch", id, "--json"], logged: false, onLine: { output += $0 + "\n" }) { code in
            var environment: [String: String] = [:]
            if code == 0, let line = output.split(separator: "\n").first(where: { $0.hasPrefix("{") }),
               let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
               let env = object["env"] as? [String: String] {
                environment = env.filter { $0.key != "AMAZON_GAMES_FUEL_DISPLAY_NAME" }
            }
            completion(EpicLaunch(exe: fuel.exe, arguments: fuel.arguments, workingDirectory: fuel.workingDirectory,
                                  environment: environment))
        }
    }
}
