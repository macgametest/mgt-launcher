import Foundation

/// What the toolbar's search finds: a game by its name, its profile's name and the other titles stores sell
/// it under, the names its profile gives for search (`searchNames`), or the initials of any of those titles
/// ("gta" finds Grand Theft Auto V Enhanced, "tlou" The Last of Us). Several words find a title that holds every one
/// of them, in any order ("doom dark" finds DOOM: The Dark Ages). The store install windows search the same way.
@MainActor
enum GameSearch {
    static func matches(_ game: Game, _ text: String) -> Bool {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        let names = self.names(of: game)
        if names.contains(where: { titleMatches($0, query) }) { return true }
        // Initials: two letters or more, no spaces, the start of a title's initials.
        let short = query.lowercased().filter { $0.isLetter || $0.isNumber }
        guard short.count >= 2, !query.contains(" ") else { return false }
        return names.contains { initials(of: $0).hasPrefix(short) }
    }

    /// Every word of `query` is in `title`: case, accents and punctuation don't count, apostrophes are dropped
    /// ("assassins" finds Assassin's Creed), and a query with no letters or digits matches as typed.
    nonisolated static func titleMatches(_ title: String, _ query: String) -> Bool {
        let words = self.words(query)
        guard !words.isEmpty else { return title.localizedCaseInsensitiveContains(query.trimmingCharacters(in: .whitespaces)) }
        let folded = self.words(title).joined(separator: " ")
        return words.allSatisfy { folded.contains($0) }
    }

    /// Lowercased words without accents; apostrophes are dropped, any other mark ends a word.
    nonisolated static func words(_ text: String) -> [String] {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased().filter { $0 != "'" && $0 != "’" }
        return folded.split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    /// The game's names: its own, its profile's, the stores' other titles and the profile's search names.
    static func names(of game: Game) -> [String] {
        var names = [game.name]
        if let profile = GameLibrary.shared.profile(for: game) {
            names.append(profile.name)
            names += profile.titles ?? []
            names += profile.searchNames ?? []
        }
        return names.filter { !$0.isEmpty }
    }

    /// The first letter or digit of each word, lowercased ("Grand Theft Auto V Enhanced" → "gtave").
    static func initials(of title: String) -> String {
        let words = title.lowercased().split { !($0.isLetter || $0.isNumber) }
        return String(words.compactMap(\.first))
    }
}
