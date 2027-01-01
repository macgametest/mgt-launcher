import Foundation

/// The Windows user of a Wine setup (C:\users\<name>). New setups use "mgt" whatever the Mac user is called, so a
/// setup works for any Mac user and on any Mac; older ones keep the user they were made with. engine/launch.py records it
/// in the setup's .mgt-windows-user (windows_user) and starts Wine with it.
enum WindowsUser {
    static let fixed = "mgt"
    static let recordName = ".mgt-windows-user"

    nonisolated static func name(in prefix: URL) -> String? {
        if let text = try? String(contentsOf: prefix.appendingPathComponent(recordName), encoding: .utf8) {
            let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !name.contains("/") { return name }
        }
        let users = prefix.appendingPathComponent("drive_c/users", isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: users.path)) ?? [])
            .filter { $0 != "Public" && $0 != "Default" && !$0.hasPrefix(".") }
        if names.contains(fixed) { return fixed }
        if names.contains(NSUserName()) { return NSUserName() }
        return names.first
    }

    nonisolated static func folder(in prefix: URL) -> URL {
        prefix.appendingPathComponent("drive_c/users", isDirectory: true)
            .appendingPathComponent(name(in: prefix) ?? fixed, isDirectory: true)
    }

    struct SwitchError: LocalizedError {
        var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// A setup made before the fixed user switches to "mgt": its registry files are copied to `backup` first, then
    /// every path to the old user folder (C:\users\<old>\…), the USERNAME and InstalledBy values and Wine's key
    /// store for the user are changed, the user folder is renamed (saves in AppData and Saved Games go with it) and
    /// the setup records "mgt". The links to the Mac's folders stay as they are. Returns the number of registry
    /// changes. The setup must not be in use.
    nonisolated static func switchToFixed(_ prefix: URL, backup: URL) throws -> Int {
        let fm = FileManager.default
        guard let old = name(in: prefix), old != fixed else { throw SwitchError("This Wine setup already uses “\(fixed)”.") }
        let users = prefix.appendingPathComponent("drive_c/users", isDirectory: true)
        let from = users.appendingPathComponent(old, isDirectory: true), to = users.appendingPathComponent(fixed, isDirectory: true)
        guard fm.fileExists(atPath: from.path) else { throw SwitchError("The user folder \(from.path) is not there.") }
        guard !fm.fileExists(atPath: to.path) else { throw SwitchError("The setup already has a folder for “\(fixed)”: \(to.path).") }
        let files = ["system.reg", "user.reg", "userdef.reg"].map { prefix.appendingPathComponent($0) }
            .filter { fm.fileExists(atPath: $0.path) }
        // Read everything first: nothing is changed unless every file can be read and rewritten.
        var texts: [(URL, String)] = []
        for file in files {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else {
                throw SwitchError("\(file.lastPathComponent) could not be read; nothing was changed.")
            }
            texts.append((file, text))
        }
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        for file in files { try fm.copyItem(at: file, to: backup.appendingPathComponent(file.lastPathComponent)) }
        let name = NSRegularExpression.escapedPattern(for: old)
        // In Wine's registry files a backslash is written twice: C:\\users\\<user>\\Documents.
        let rules: [(String, String)] = [
            (#"(?i)(\\\\users\\\\)"# + name + #"(?=\\\\|")"#, "$1" + fixed),
            (#"(?i)(\[Software\\\\Wine\\\\Crypto\\\\RSA\\\\)"# + name + #"\]"#, "$1" + fixed + "]"),
            (#"(?i)("(?:USERNAME|InstalledBy)"=")"# + name + "\"", "$1" + fixed + "\""),
        ]
        var count = 0
        var changed: [(URL, String)] = []
        for (file, text) in texts {
            var result = text
            for (pattern, template) in rules {
                let regex = try NSRegularExpression(pattern: pattern)
                let range = NSRange(result.startIndex..., in: result)
                count += regex.numberOfMatches(in: result, range: range)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
            }
            changed.append((file, result))
        }
        for (file, text) in changed { try Data(text.utf8).write(to: file, options: .atomic) }
        try fm.moveItem(at: from, to: to)
        try Data("\(fixed)\n".utf8).write(to: prefix.appendingPathComponent(recordName), options: .atomic)
        return count
    }
}

/// Save games inside the shared Wine prefix: detection, backups, restore, Epic cloud sync.
/// Backups live in Application Support/MGT Launcher/Backups/<game id>/<date>.zip (the newest 5 are kept).
@MainActor
enum Saves {
    static let keep = 5

    /// drive_c/users/<user> inside the game's prefix (WindowsUser).
    static func userFolder(_ game: Game) -> URL {
        WindowsUser.folder(in: game.prefixURL)
    }

    /// Folders that hold this game's saves, relative to the user folder.
    /// Profile hints and the user's overrides first; otherwise, in a Windows setup only this game uses, everything a
    /// game typically writes. In a shared setup that would take other games' folders (Fallout 2's backup before
    /// removing took 2.9 GB of other games, 2026-11-26), so there it is nothing.
    static func saveFolders(_ game: Game, profile: BundledProfile?) -> [String] {
        let user = userFolder(game)
        let hints = (profile?.saveHints ?? []) + game.saveOverrides
        let existing = hints.filter { FileManager.default.fileExists(atPath: user.appendingPathComponent($0).path) }
        if !existing.isEmpty { return existing }
        let library = GameLibrary.shared
        let setup = game.prefixURL.standardizedFileURL.path
        if library.profiles.contains(where: { $0.id != game.id && $0.prefixURL.standardizedFileURL.path == setup }) { return [] }
        // No hint matched, and the setup is this game's own: anything inside the usual places that is not Wine's own
        // and not another game's.
        let claimed = Set(library.bundled.flatMap(\.saveHints)
                          + library.profiles.filter { $0.id != game.id }.flatMap(\.saveOverrides))
        var found: [String] = []
        let skip: Set<String> = ["Microsoft", "Temp", "wine", "Wine", "Microsoft Games", "desktop.ini", "Desktop", "Downloads",
                                 "Music", "Pictures", "Videos", "Templates", "Favorites", "Contacts", "Links", "Searches"]
        for area in ["Saved Games", "Documents", "Documents/My Games", "AppData/Roaming", "AppData/Local", "AppData/LocalLow"] {
            let url = user.appendingPathComponent(area)
            let children = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            for child in children where !skip.contains(child) && !child.hasPrefix(".") && child != "My Games"
                && !claimed.contains("\(area)/\(child)") {
                var isDirectory = ObjCBool(false)
                if FileManager.default.fileExists(atPath: url.appendingPathComponent(child).path, isDirectory: &isDirectory), isDirectory.boolValue {
                    found.append("\(area)/\(child)")
                }
            }
        }
        return found
    }

    static func backupFolder(_ game: Game) -> URL {
        Paths.backups.appendingPathComponent(game.id, isDirectory: true)
    }

    static func backups(_ game: Game) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: backupFolder(game), includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "zip" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Zips the save folders. Returns nil (and logs why) when there is nothing to back up.
    /// `started` gets the running zip (Remove's backup window stops it on Cancel).
    nonisolated static func makeBackup(user: URL, folders: [String], into folder: URL, label: String,
                                       started: (@Sendable (Process) -> Void)? = nil) -> Result<URL, Error> {
        guard !folders.isEmpty else { return .failure(DriverError("No saves found yet.")) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let url = folder.appendingPathComponent("\(formatter.string(from: Date()))\(label.isEmpty ? "" : " " + label).zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = user
        process.arguments = ["-r", "-q", "-y", url.path] + folders
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            started?(process)
            process.waitUntilExit()
        } catch {
            return .failure(error)
        }
        guard process.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: url)   // a stopped zip leaves a partial file
            return .failure(DriverError(process.terminationReason == .uncaughtSignal ? "Stopped." : "zip exited \(process.terminationStatus)."))
        }
        // Keep the newest few; older automatic backups go.
        let all = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "zip" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in all.dropFirst(keep) { try? FileManager.default.removeItem(at: old) }
        return .success(url)
    }

    /// Backs up in the background and records the time on the game.
    static func backUp(_ game: Game, label: String = "", completion: ((Bool) -> Void)? = nil) {
        let library = GameLibrary.shared
        let user = userFolder(game)
        let folders = saveFolders(game, profile: library.profile(for: game))
        let target = backupFolder(game)
        DispatchQueue.global(qos: .utility).async {
            let result = makeBackup(user: user, folders: folders, into: target, label: label)
            Task { @MainActor in
                switch result {
                case .success(let url):
                    Engine.shared.report("Saves: backed up \(game.name) (\(folders.joined(separator: ", "))) to \(url.lastPathComponent)")
                    if var saved = library.game(game.id) {
                        saved.lastBackup = Date()
                        library.save(saved)
                    }
                    completion?(true)
                case .failure(let error):
                    Engine.shared.report("Saves: \(game.name) was not backed up: \(error.localizedDescription)")
                    completion?(false)
                }
            }
        }
    }

    /// Restores a backup over the current saves. The current saves are backed up first.
    static func restore(_ game: Game, from backup: URL, completion: @escaping (Bool) -> Void) {
        let user = userFolder(game)
        let folders = saveFolders(game, profile: GameLibrary.shared.profile(for: game))
        let target = backupFolder(game)
        DispatchQueue.global(qos: .userInitiated).async {
            if !folders.isEmpty { _ = makeBackup(user: user, folders: folders, into: target, label: "before restore") }
            try? FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
            let result = Shell.run("/usr/bin/ditto", ["-x", "-k", backup.path, user.path])
            Task { @MainActor in
                let ok = result.status == 0
                Engine.shared.report("Saves: \(ok ? "restored" : "could not restore") \(game.name) from \(backup.lastPathComponent)\(ok ? "" : " (\(result.output))")")
                completion(ok)
            }
        }
    }

    // MARK: Epic cloud saves

    enum CloudState { case upToDate, localNewer, cloudNewer, none, unsupported, unknown }

    static var syncEnabled: Bool { UserDefaults.standard.object(forKey: "syncCloudSaves") as? Bool ?? true }

    /// This game's choice (game window > Saves), else the Settings switch.
    static func syncEnabled(for game: Game) -> Bool { game.cloudSync ?? syncEnabled }

    /// Resolves Epic's cloud save folder template inside the game's prefix.
    static func epicSavePath(_ game: Game, completion: @escaping (URL?) -> Void) {
        guard let app = game.epicAppName else { return completion(nil) }
        var output = ""
        Stores.shared.runLegendary(["info", app, "--json", "--offline"], logged: false) { line in output += line + "\n" } onExit: { _ in
            guard let start = output.firstIndex(of: "{"),
                  let object = try? JSONSerialization.jsonObject(with: Data(output[start...].utf8)) as? [String: Any],
                  let info = object["game"] as? [String: Any],
                  let template = info["cloud_save_folder"] as? String, !template.isEmpty else {
                completion(nil)
                return
            }
            let user = userFolder(game)
            var path = template.replacingOccurrences(of: "\\", with: "/")
            let install = game.exeURL?.deletingLastPathComponent().path ?? ""
            let replacements: [(String, String)] = [
                ("{appdata}", user.appendingPathComponent("AppData/Local").path),
                ("{userdir}", user.appendingPathComponent("Documents").path),
                ("{userprofile}", user.path),
                ("{usersavedgames}", user.appendingPathComponent("Saved Games").path),
                ("{installdir}", install),
                ("{epicid}", Stores.epicAccountID() ?? ""),
            ]
            for (token, value) in replacements {
                path = path.replacingOccurrences(of: token, with: value, options: .caseInsensitive)
            }
            completion(URL(fileURLWithPath: path))
        }
    }

    /// Syncs Epic cloud saves. Before launch: download when the cloud is newer (asks on a conflict);
    /// after quitting: upload when this Mac is newer.
    static func syncEpic(_ game: Game, beforeLaunch: Bool, completion: @escaping () -> Void) {
        guard syncEnabled(for: game), game.source == .epic, let app = game.epicAppName, Stores.shared.epicSignedIn else {
            return completion()
        }
        let started = Date()
        let completion = {
            Engine.shared.report("Cloud saves: \(game.name) \(beforeLaunch ? "before launch" : "after quitting") took \(Int(Date().timeIntervalSince(started))) s")
            completion()
        }
        epicSavePath(game) { path in
            guard let path else {
                Engine.shared.report("Cloud saves: \(game.name) has no Epic cloud saves.")
                return completion()
            }
            try? FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            state(app: app, path: path) { state in
                var action: [String]?
                switch (state, beforeLaunch) {
                case (.cloudNewer, true):
                    let localSaves = !((try? FileManager.default.contentsOfDirectory(atPath: path.path)) ?? []).isEmpty
                    if !localSaves {
                        action = ["--force-download"]
                    } else {
                        switch Alerts.show("Saves for \(game.name) differ from the Epic cloud",
                                           "The cloud saves are newer than the ones on this Mac.",
                                           buttons: ["Cloud is newer", "This Mac is newer", "Keep both"]) {
                        case 0: action = ["--force-download"]
                        case 1: action = ["--force-upload"]
                        default:
                            backUp(game, label: "kept before cloud download")
                            action = ["--force-download"]
                        }
                    }
                case (.localNewer, false):
                    action = ["--force-upload"]
                case (.cloudNewer, false):
                    switch Alerts.show("Saves for \(game.name) differ from the Epic cloud",
                                       "The cloud has newer saves than the ones you just played with.",
                                       buttons: ["This Mac is newer", "Cloud is newer", "Keep both"]) {
                    case 0: action = ["--force-upload"]
                    case 1: action = ["--force-download"]
                    default:
                        backUp(game, label: "kept before cloud download")
                        action = ["--force-download"]
                    }
                default:
                    action = nil
                }
                guard let action else { return completion() }
                Stores.shared.runLegendary(["sync-saves", app, "--save-path", path.path, "-y"] + action) { code in
                    Engine.shared.report("Cloud saves: \(game.name) \(action.first == "--force-upload" ? "uploaded" : "downloaded")\(code == 0 ? "" : " — failed (exit \(code))")")
                    completion()
                }
            }
        }
    }

    private static func state(app: String, path: URL, completion: @escaping (CloudState) -> Void) {
        var output = ""
        Stores.shared.runLegendary(["sync-saves", app, "--save-path", path.path, "--skip-upload", "--skip-download", "-y"],
                                   logged: false) { line in output += line + "\n" } onExit: { _ in
            let text = output.lowercased()
            if text.contains("cloud save") && text.contains("is newer") { completion(.cloudNewer) }
            else if text.contains("local save") && text.contains("is newer") { completion(.localNewer) }
            else if text.contains("up to date") || text.contains("same age") { completion(.upToDate) }
            else if text.contains("no cloud or local") { completion(.none) }
            else if text.contains("does not support") { completion(.unsupported) }
            else { completion(.unknown) }
        }
    }
}
