import Foundation

/// Which profile a game fits: one rule for every way a game is added, and for Analyze. It only compares; whoever asks
/// decides what to do with the answer. Titles and folder names come as keys (GameLibrary.titleKey, Stores.key).
enum ProfileMatcher {
    struct Entry: Sendable {
        var id: String
        var titles: Set<String>
        var folders: Set<String>
        var programs: [ProfileProgram]
        /// Store name → the ids it has there.
        var stores: [String: Set<String>]
        /// "<launcher's profile>/<the launcher's id for the game>".
        var launcherGames: Set<String>
        /// The program MGT Launcher starts, with its place in the game's folder ("bin/x64/game.exe").
        var mainProgram: String? = nil
        /// Names of its programs that no other game has, in small letters.
        var clear: Set<String> = []

        /// The game's own folder when `program` is its main program in its place: the folder the place begins in.
        func mainFolder(of program: URL) -> String? {
            guard let parts = mainProgram?.split(separator: "/").map({ $0.lowercased() }), !parts.isEmpty else { return nil }
            let path = program.standardizedFileURL.pathComponents
            guard path.count > parts.count + 1, path.suffix(parts.count).map({ $0.lowercased() }) == parts else { return nil }
            return path[path.count - parts.count - 1]
        }
    }

    struct Question: Sendable {
        var title: String?
        var program: URL?
        /// The key of the program's folder, and of the game's folder above it.
        var folders: Set<String> = []
        var stores: [String: String] = [:]
        var launcherGame: String?
        /// Profiles whose game program was found near the program (GameFacts.profiles).
        var near: [String] = []
    }

    enum Answer: Equatable, Sendable {
        case none
        /// Safe to use.
        case sure(String)
        /// Only to ask about or suggest.
        case offered(String)
        /// They fit equally well: nothing is chosen.
        case several([String])

        var sureID: String? { if case .sure(let id) = self { return id } else { return nil } }
        var anyID: String? {
            switch self {
            case .sure(let id), .offered(let id): return id
            case .none, .several: return nil
            }
        }
    }

    static func match(_ question: Question, in entries: [Entry]) -> Answer {
        // An exact id is the strongest, whatever the title or program says.
        let byID = entries.filter { entry in
            question.launcherGame.map(entry.launcherGames.contains) == true
                || question.stores.contains { entry.stores[$0.key]?.contains($0.value) == true }
        }
        if !byID.isEmpty { return answer(byID, sure: true) }

        let title = question.title.flatMap { $0.isEmpty ? nil : $0 }
        let byTitle = entries.filter { entry in title.map(entry.titles.contains) == true }
        func names(_ entry: Entry, _ role: ProfileProgram.Role) -> [ProfileProgram] {
            guard let program = question.program else { return [] }
            return entry.programs.filter { $0.role == role && $0.fits(program) }
        }
        /// A store id or a title that belongs to another game.
        func isAnother(_ entry: Entry) -> Bool {
            if question.stores.contains(where: { store, id in
                guard let known = entry.stores[store], !known.isEmpty else { return false }
                return !known.contains(id)
            }) { return true }
            return !byTitle.isEmpty && !byTitle.contains { $0.id == entry.id }
        }

        let possible = entries.filter { !isAnother($0) }
        // Each step by itself: a weaker sign never makes a stronger one unsure.
        // 1. The game's folder and its program.
        let byFolder = possible.filter { entry in
            guard !names(entry, .game).isEmpty else { return false }
            if !entry.folders.isDisjoint(with: question.folders) { return true }
            return question.program.flatMap(entry.mainFolder).map { entry.folders.contains(folderKey($0)) } ?? false
        }
        if !byFolder.isEmpty { return answer(byFolder, sure: true) }
        // 2. Its title and its program; a program in a place only this game has; a starter with the game beside it.
        let byProgram = possible.filter { entry in
            let games = names(entry, .game)
            if !games.isEmpty, byTitle.contains(where: { $0.id == entry.id }) { return true }
            if games.contains(where: { $0.folder != nil && !GameAnalyzer.isCommonName($0.name) }) { return true }
            return !names(entry, .starter).isEmpty && question.near.contains(entry.id)
        }
        if !byProgram.isEmpty { return answer(byProgram, sure: true) }
        // 3. A program whose name no other game has.
        if let name = question.program?.lastPathComponent.lowercased() {
            let byName = possible.filter { $0.clear.contains(name) }
            if !byName.isEmpty { return answer(byName, sure: true) }
        }

        let offered = possible.filter { entry in
            byTitle.contains { $0.id == entry.id }
                || names(entry, .game).contains { !GameAnalyzer.isCommonName($0.name) }
                || question.near.contains(entry.id)
        }
        return answer(offered, sure: false)
    }

    /// A folder's name as matching compares it (Stores.key).
    static func folderKey(_ name: String) -> String {
        name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    private static func answer(_ entries: [Entry], sure: Bool) -> Answer {
        guard let first = entries.first else { return .none }
        guard entries.count == 1 else { return .several(entries.map(\.id)) }
        return sure ? .sure(first.id) : .offered(first.id)
    }
}
