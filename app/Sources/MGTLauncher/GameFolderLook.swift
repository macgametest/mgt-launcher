import Foundation

/// A game's folder that is added as it is (Add a Game): which of its programs is the game, and the store ids its files name.
enum GameFolderLook {
    /// What a folder holds: the program when it is clear, else the ones to choose from.
    struct Found: Sendable {
        var program: URL?
        var choices: [URL] = []
    }

    /// First a profile whose main program is at its place in the folder, then the program the store's own file names, then
    /// what GameAnalyzer takes for the game.
    @MainActor static func look(_ folder: URL) async -> Found {
        let library = GameLibrary.shared
        let places = library.bundled.compactMap { profile in
            profile.installer == nil ? profile.mainProgram.map { (id: profile.id, place: $0) } : nil
        }
        let inPlace = await GameAnalyzer.timed(folder, seconds: 2) { _ in
            places.filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.place).path) }
        }
        if case .done(let hits) = inPlace {
            let programs = hits.map { (id: $0.id, program: folder.appendingPathComponent($0.place)) }
            let sure = programs.filter { hit in
                var game = Game()
                game.exePath = hit.program.path
                game.name = Launcher.suggestedName(for: hit.program)
                return library.match(game).sureID == hit.id
            }
            if let first = sure.first, sure.count == 1 { return Found(program: first.program) }
        }
        let byStore = await GameAnalyzer.timed(folder, seconds: 2) { _ in storeProgram(folder) }
        if case .done(let program?) = byStore { return Found(program: program) }

        var lookup = GameLookup()
        lookup.folder = folder
        lookup.known = library.knownPrograms
        let facts = await GameAnalyzer.look(lookup)
        let programs = facts.programs.map { URL(fileURLWithPath: $0.path) }
        return programs.count == 1 ? Found(program: programs[0]) : Found(choices: programs)
    }

    /// The program GOG's record or the Xbox game's own file names.
    nonisolated static func storeProgram(_ folder: URL) -> URL? {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        if names.contains(where: { $0.hasPrefix("goggame-") && $0.hasSuffix(".info") }),
           let id = Launcher.gogInfo(near: folder.appendingPathComponent("game.exe"))?.id,
           let program = Launcher.gogGameExe(id: id, under: folder), fm.fileExists(atPath: program.path) { return program }
        if let program = XboxSupport.config(folder)?.exe, fm.fileExists(atPath: program.path) { return program }
        return nil
    }

    /// The developers' own name for the game: Unreal's project folder (<project>/Content/Paks), else the product in Unity's
    /// app.info. Looked for beside the program and up to three folders above it, one folder deep.
    nonisolated static func projectName(near program: URL) -> String? {
        let fm = FileManager.default
        func has(_ path: URL) -> Bool { fm.fileExists(atPath: path.path) }
        var folder = program.deletingLastPathComponent()
        for step in 0...3 {
            let name = folder.lastPathComponent
            if step > 0, has(folder.appendingPathComponent("Content/Paks")), name.lowercased() != "engine" { return name }
            let inside = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
            // Only beside the program: above the game's own folder other games lie side by side.
            if step == 0 {
                let projects = inside.filter { $0.lowercased() != "engine" && has(folder.appendingPathComponent("\($0)/Content/Paks")) }
                if projects.count == 1 { return projects[0] }
            }
            if step == 0, let data = inside.first(where: { $0.lowercased() == program.deletingPathExtension().lastPathComponent.lowercased() + "_data" }),
               let text = try? String(contentsOf: folder.appendingPathComponent("\(data)/app.info"), encoding: .utf8) {
                let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                if lines.count > 1, !lines[1].isEmpty { return lines[1] }
            }
            let parent = folder.deletingLastPathComponent()
            if parent.path == folder.path { break }
            folder = parent
        }
        return nil
    }

    /// Store ids written in the files around a program, up to three folders above it: Epic's .egstore, the Xbox game's
    /// MicrosoftGame.config. (GOG's is read with the game's name: Launcher.gogInfo.) By Store's name.
    nonisolated static func storeIDs(near program: URL) -> [String: String] {
        let fm = FileManager.default
        var found: [String: String] = [:]
        var folder = program.deletingLastPathComponent()
        for _ in 0...3 {
            let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            if found[Store.xbox.rawValue] == nil, let file = names.first(where: { $0.lowercased() == "microsoftgame.config" }),
               let text = try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8),
               let range = text.range(of: #"(?<=<StoreId>)\s*[A-Za-z0-9]+\s*(?=</StoreId>)"#, options: .regularExpression) {
                found[Store.xbox.rawValue] = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if found[Store.epic.rawValue] == nil, names.contains(".egstore") {
                let own = folder.appendingPathComponent(".egstore")
                for file in ((try? fm.contentsOfDirectory(atPath: own.path)) ?? []).sorted() where file.hasSuffix(".mancpn") {
                    guard let data = try? Data(contentsOf: own.appendingPathComponent(file)),
                          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let id = object["AppName"] as? String, !id.isEmpty else { continue }
                    found[Store.epic.rawValue] = id
                    break
                }
            }
            let parent = folder.deletingLastPathComponent()
            if parent.path == folder.path { break }
            folder = parent
        }
        return found
    }
}
