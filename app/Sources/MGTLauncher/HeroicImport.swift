import Foundation

/// Games Heroic Games Launcher installed (GOG and Epic). Importing uses the existing files in place;
/// nothing is copied or moved. Heroic's own settings and tokens are not read.
@MainActor
enum HeroicImport {
    struct Candidate: Identifiable, Hashable {
        var store: Store
        var storeID: String
        var title: String
        var exe: URL
        var installPath: URL
        var id: String { "\(store.rawValue):\(storeID)" }
    }

    static var heroicFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/heroic", isDirectory: true)
    }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: heroicFolder.path) }

    static func candidates() -> [Candidate] {
        gogCandidates() + epicCandidates()
    }

    /// heroic/gog_store/installed.json: {"installed": [{appName, install_path, platform, …}]}
    private static func gogCandidates() -> [Candidate] {
        let url = heroicFolder.appendingPathComponent("gog_store/installed.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let installed = object["installed"] as? [[String: Any]] else { return [] }
        return installed.compactMap { item in
            guard let id = item["appName"] as? String, let path = item["install_path"] as? String,
                  (item["platform"] as? String ?? "windows").lowercased() == "windows" else { return nil }
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            guard let (title, exe) = gogPlayTask(folder: folder, id: id) else { return nil }
            return Candidate(store: .gog, storeID: id, title: title, exe: exe, installPath: folder)
        }
    }

    /// The primary play task from the game's goggame-<id>.info.
    static func gogPlayTask(folder: URL, id: String) -> (String, URL)? {
        let info = folder.appendingPathComponent("goggame-\(id).info")
        guard let data = try? Data(contentsOf: info),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let title = object["name"] as? String ?? folder.lastPathComponent
        let tasks = (object["playTasks"] as? [[String: Any]] ?? []).filter { ($0["category"] as? String) == "game" && $0["path"] != nil }
        // Prefer a Vulkan executable, then the primary task.
        let vulkan = tasks.first { ($0["path"] as? String ?? "").lowercased().contains("vk.exe") }
        guard let task = vulkan ?? tasks.first(where: { $0["isPrimary"] as? Bool == true }) ?? tasks.first,
              let path = task["path"] as? String else { return nil }
        return (title, folder.appendingPathComponent(path.replacingOccurrences(of: "\\", with: "/")))
    }

    /// heroic/legendaryConfig/legendary/installed.json: {"<app>": {app_name, title, install_path, executable, platform}}
    private static func epicCandidates() -> [Candidate] {
        let url = heroicFolder.appendingPathComponent("legendaryConfig/legendary/installed.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return [] }
        return object.values.compactMap { item in
            guard let app = item["app_name"] as? String, let title = item["title"] as? String,
                  let path = item["install_path"] as? String, let executable = item["executable"] as? String,
                  (item["platform"] as? String ?? "").lowercased() == "windows" else { return nil }
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            return Candidate(store: .epic, storeID: app, title: title,
                             exe: folder.appendingPathComponent(executable.replacingOccurrences(of: "\\", with: "/")),
                             installPath: folder)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// The library game that already uses this install, if any.
    static func existing(_ candidate: Candidate) -> Game? {
        let library = GameLibrary.shared
        return library.profiles.first { game in
            library.isChecked(game.id) && (game.exePath == candidate.exe.path
                || (candidate.store == .epic && game.epicAppName == candidate.storeID && game.isInstalled)
                || (candidate.store == .gog && game.gogID == candidate.storeID && game.isInstalled))
        }
    }

    /// Imports candidates: each is a game of its own, linked to its profile when there is one; a game that was in the library before gets its settings back.
    static func importGames(_ candidates: [Candidate]) -> Int {
        let library = GameLibrary.shared
        var count = 0
        for candidate in candidates where existing(candidate) == nil {
            let bundled = library.bundledProfile(title: candidate.title, exe: candidate.exe,
                                                 store: candidate.store, storeID: candidate.storeID)
            if let bundled, var game = library.game(bundled.id), library.isUsed(game), game.exePath.isEmpty {
                game.exePath = candidate.exe.path
                game.source = candidate.store == .gog ? .gog : .epic
                game.setStoreID(candidate.store, candidate.storeID)
                library.save(game)
                library.setChecked(bundled.id, true)
            } else {
                var game = Game()
                game.name = candidate.title
                game.exePath = candidate.exe.path
                game.source = candidate.store == .gog ? .gog : .epic
                if candidate.store == .gog { game.gogID = candidate.storeID } else { game.epicAppName = candidate.storeID }
                game.driver = .automatic
                if let bundled { library.link(bundled.id, to: &game) }
                library.addCustom(game)
            }
            count += 1
        }
        Engine.shared.report("Import from Heroic: added \(count) game\(count == 1 ? "" : "s") (files used in place)")
        return count
    }
}
