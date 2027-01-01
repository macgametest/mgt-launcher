import Foundation

/// Favorites and the user's own lists: games to see together, for example one list per recording session.
/// User data in Application Support/MGT Launcher/lists.json, never in profiles. A list keeps its order (the recording
/// order); a game can be in several lists. A game removed from the library leaves Favorites and every list (forget).
@MainActor
final class LibraryLists: ObservableObject {
    static let shared = LibraryLists()

    struct GameList: Codable, Identifiable, Equatable {
        var id: String
        var name: String
        var games: [String]
    }

    private struct Saved: Codable {
        var favorites: [String] = []
        var lists: [GameList] = []
    }

    /// What the library shows: every game, Favorites, or one list (its id).
    enum Selection: Equatable {
        case everything, favorites, list(String)

        var stored: String {
            switch self {
            case .everything: return ""
            case .favorites: return "favorites"
            case .list(let id): return "list:" + id
            }
        }

        init(stored: String) {
            if stored == "favorites" { self = .favorites }
            else if stored.hasPrefix("list:") { self = .list(String(stored.dropFirst(5))) }
            else { self = .everything }
        }
    }

    @Published private var saved = Saved()
    private let file = Paths.libraryFile("Lists.json")

    private init() {
        if let data = try? Data(contentsOf: file), let state = try? JSONDecoder().decode(Saved.self, from: data) { saved = state }
    }

    private func save() {
        let snapshot = saved
        let file = self.file
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) { try? DataFolderPath.write(data, to: file) }
        }
    }

    var lists: [GameList] { saved.lists }

    func list(_ id: String) -> GameList? { saved.lists.first { $0.id == id } }

    func title(_ selection: Selection) -> String {
        switch selection {
        case .everything: return "All Games"
        case .favorites: return "Favorites"
        case .list(let id): return list(id)?.name ?? "All Games"
        }
    }

    // MARK: Favorites

    func isFavorite(_ id: String) -> Bool { saved.favorites.contains(id) }

    /// The user put the game into Favorites or a list.
    func holds(_ id: String) -> Bool { isFavorite(id) || saved.lists.contains { $0.games.contains(id) } }

    func toggleFavorite(_ id: String) {
        if let index = saved.favorites.firstIndex(of: id) { saved.favorites.remove(at: index) } else { saved.favorites.append(id) }
        save()
    }

    /// A game that left the library: out of Favorites and every list.
    func forget(_ id: String) {
        let before = saved
        saved.favorites.removeAll { $0 == id }
        for index in saved.lists.indices { saved.lists[index].games.removeAll { $0 == id } }
        if saved.favorites != before.favorites || saved.lists.map(\.games) != before.lists.map(\.games) { save() }
    }

    /// A game that got another id (a self-added copy became its bundled profile): it keeps its place in Favorites and every list.
    func replace(_ id: String, with new: String) {
        guard id != new, holds(id) else { return }
        func renamed(_ games: [String]) -> [String] {
            games.contains(new) ? games.filter { $0 != id } : games.map { $0 == id ? new : $0 }
        }
        saved.favorites = renamed(saved.favorites)
        for index in saved.lists.indices { saved.lists[index].games = renamed(saved.lists[index].games) }
        save()
    }

    // MARK: Lists

    /// A new list; returns its id. Names are trimmed; an empty name becomes "New List".
    @discardableResult
    func createList(named name: String, with gameID: String? = nil) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = GameList(id: UUID().uuidString, name: trimmed.isEmpty ? "New List" : trimmed, games: gameID.map { [$0] } ?? [])
        saved.lists.append(list)
        save()
        return list.id
    }

    func rename(_ listID: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = saved.lists.firstIndex(where: { $0.id == listID }) else { return }
        saved.lists[index].name = trimmed
        save()
    }

    /// Deletes the list only; its games stay in the library.
    func delete(_ listID: String) {
        saved.lists.removeAll { $0.id == listID }
        save()
    }

    func contains(_ listID: String, _ gameID: String) -> Bool { list(listID)?.games.contains(gameID) ?? false }

    func add(_ gameID: String, to listID: String) {
        guard let index = saved.lists.firstIndex(where: { $0.id == listID }), !saved.lists[index].games.contains(gameID) else { return }
        saved.lists[index].games.append(gameID)
        save()
    }

    func remove(_ gameID: String, from listID: String) {
        guard let index = saved.lists.firstIndex(where: { $0.id == listID }) else { return }
        saved.lists[index].games.removeAll { $0 == gameID }
        save()
    }

    /// Moves a game one place up (-1) or down (+1) in a list: the recording order.
    func move(_ gameID: String, in listID: String, by offset: Int) {
        guard let index = saved.lists.firstIndex(where: { $0.id == listID }),
              let from = saved.lists[index].games.firstIndex(of: gameID) else { return }
        let to = from + offset
        guard saved.lists[index].games.indices.contains(to) else { return }
        saved.lists[index].games.swapAt(from, to)
        save()
    }

    func canMove(_ gameID: String, in listID: String, by offset: Int) -> Bool {
        guard let games = list(listID)?.games, let from = games.firstIndex(of: gameID) else { return false }
        return games.indices.contains(from + offset)
    }

    /// The games a selection shows, in its order (a list's own order; Favorites in the order they were added).
    func games(_ selection: Selection, from all: [Game]) -> [Game]? {
        let ids: [String]
        switch selection {
        case .everything: return nil
        case .favorites: ids = saved.favorites
        case .list(let id): ids = list(id)?.games ?? []
        }
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }
}
