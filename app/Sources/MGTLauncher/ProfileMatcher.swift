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
        /// Its titles without the words of an edition (editionTitle), as keys.
        var editions: Set<String> = []
        /// Titles another game has too ("Need for Speed"): alone they only offer the profile.
        var shared: Set<String> = []
        /// The developers' own names for it (Unreal's project folder, Unity's product), as keys.
        var projects: Set<String> = []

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
        /// The title without the words of an edition, as a key.
        var edition: String?
        /// The title is the store's own, not one that was typed or made from a folder's name: enough by itself.
        var storeTitle = false
        /// The project's name in the game's files, as a key.
        var project: String?
        /// A demo, test or beta by its title: other settings may fit it, so its project's name is not enough.
        var isTrial = false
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

        // A game sold under this title; else the one game it is an edition of.
        let title = question.title.flatMap { $0.isEmpty ? nil : $0 }
        var byTitle = entries.filter { entry in title.map { entry.titles.contains($0) || entry.shared.contains($0) } == true }
        if byTitle.isEmpty, let edition = question.edition, !edition.isEmpty {
            byTitle = entries.filter { $0.editions.contains(edition) }
            if byTitle.count > 1 { byTitle = [] }
        }
        func hasTitle(_ entry: Entry) -> Bool { byTitle.contains { $0.id == entry.id } }
        func isShared(_ entry: Entry) -> Bool { title.map(entry.shared.contains) == true }
        func names(_ entry: Entry, _ role: ProfileProgram.Role) -> [ProfileProgram] {
            guard let program = question.program else { return [] }
            return entry.programs.filter { $0.role == role && $0.fits(program) }
        }
        /// The same program under another store's name ("SandFallGOG.exe"): only together with the title or the folder.
        func likeNames(_ entry: Entry) -> Bool {
            guard let name = question.program.flatMap({ plainProgram($0.lastPathComponent) }) else { return false }
            return entry.programs.contains { $0.role == .game && plainProgram($0.name) == name }
        }
        /// A store id or a title that belongs to another game. (The store's own title says more than another id of the same
        /// store: an edition has one of its own.)
        func isAnother(_ entry: Entry) -> Bool {
            if !(question.storeTitle && hasTitle(entry) && !isShared(entry)), question.stores.contains(where: { store, id in
                guard let known = entry.stores[store], !known.isEmpty else { return false }
                return !known.contains(id)
            }) { return true }
            return !byTitle.isEmpty && !hasTitle(entry)
        }

        let possible = entries.filter { !isAnother($0) }
        // Each step by itself: a weaker sign never makes a stronger one unsure.
        // 0. The developers' name in the game's own files; the title the store gives it.
        if !question.isTrial, let project = question.project, !GameAnalyzer.isCommonName(project) {
            let byProject = possible.filter { $0.projects.contains(project) }
            if !byProject.isEmpty { return answer(byProject, sure: true) }
        }
        if question.storeTitle {
            let byStore = possible.filter { hasTitle($0) && !isShared($0) }
            if !byStore.isEmpty { return answer(byStore, sure: true) }
        }
        // 1. The game's folder and its program.
        let byFolder = possible.filter { entry in
            guard !names(entry, .game).isEmpty || likeNames(entry) else { return false }
            if !entry.folders.isDisjoint(with: question.folders) { return true }
            return question.program.flatMap(entry.mainFolder).map { entry.folders.contains(folderKey($0)) } ?? false
        }
        if !byFolder.isEmpty { return answer(byFolder, sure: true) }
        // 2. Its title and its program; a program in a place only this game has; a starter with the game beside it.
        let byProgram = possible.filter { entry in
            let games = names(entry, .game)
            if !games.isEmpty || likeNames(entry), hasTitle(entry) { return true }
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
            hasTitle(entry)
                || names(entry, .game).contains { !GameAnalyzer.isCommonName($0.name) }
                || question.near.contains(entry.id)
                || question.project.map(entry.projects.contains) == true
        }
        return answer(offered, sure: false)
    }

    /// A folder's name as matching compares it (Stores.key).
    static func folderKey(_ name: String) -> String {
        name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    /// A title without the words of an edition at its end ("… Digital Deluxe Edition", "… Game of the Year", "… for
    /// Windows"): the same game. Never Remastered, Redux, Enhanced, Definitive, Anniversary, a year or a number: those can be
    /// another game.
    static func editionTitle(_ title: String) -> String {
        let kind = "(?:standard|(?:digital |super )?deluxe|digital|ultimate|gold|premium|complete|goty|game of the year|windows)"
        let end = "[\\s:,\\-–—(\\[]*\\b(?:\(kind) edition|digital deluxe|game of the year|goty|for windows(?: pc| 10| 11)?)[)\\]]?\\s*$"
        var text = title
        while let range = text.range(of: end, options: [.regularExpression, .caseInsensitive]), range.lowerBound > text.startIndex {
            text.removeSubrange(range)
        }
        return text
    }

    /// "… Demo", "… Playtest", "… Beta", "… Trial".
    static func isTrialTitle(_ title: String) -> Bool {
        title.range(of: "\\b(?:demo|playtest|open beta|closed beta|beta|trial)\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A program's name without what a store or an engine adds to its end: "SandFallGOG-Win64-Shipping.exe" and
    /// "SandFallSteam.exe" are both "sandfall". Nil when too little is left to say anything.
    static func plainProgram(_ name: String) -> String? {
        var text = name.lowercased()
        if text.hasSuffix(".exe") { text.removeLast(4) }
        while let range = text.range(of: "[-_. ]*(?:gog|egs|epic|steam|gamepass|wingdk|win64|shipping)$", options: .regularExpression) {
            text.removeSubrange(range)
        }
        return text.count < 3 || GameAnalyzer.isCommonName(text + ".exe") ? nil : text
    }

    private static func answer(_ entries: [Entry], sure: Bool) -> Answer {
        guard let first = entries.first else { return .none }
        guard entries.count == 1 else { return .several(entries.map(\.id)) }
        return sure ? .sure(first.id) : .offered(first.id)
    }
}
