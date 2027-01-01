import Foundation

/// The library's sort orders (toolbar Sort menu). Recently Played and Name need no state; Date Added and Custom keep
/// theirs in Application Support/MGT Launcher/library-order.json: the date each game joined the library, and the
/// user's own order (a list of ids; games not in it go to the end in Date Added order).
enum LibrarySort: String, CaseIterable {
    case recent, name, added, custom, location, size

    var title: String {
        switch self {
        case .recent: return "Recently Played"
        case .name: return "Name"
        case .added: return "Date Added"
        case .custom: return "Custom"
        case .location: return "Location"
        case .size: return "Size"
        }
    }
    /// Name and Date Added can be reversed.
    var hasDirection: Bool { self == .name || self == .added || self == .location || self == .size }
}

@MainActor
final class LibraryOrder: ObservableObject {
    static let shared = LibraryOrder()

    private struct Saved: Codable {
        var order: [String] = []
        var added: [String: Date] = [:]
    }

    @Published private var saved = Saved()
    private let file = Paths.libraryFile("Order.json")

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

    /// When the game joined the library: recorded the first time it is seen; a custom game's own creation date, a
    /// bundled one's settings file date, else now.
    func dateAdded(_ game: Game) -> Date {
        if let date = saved.added[game.id] { return date }
        let file = Paths.customProfiles.appendingPathComponent("\(game.id).json")
        let override = Paths.profileOverrides.appendingPathComponent("\(game.id).json")
        let fileDate = [file, override].lazy.compactMap {
            (try? $0.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        }.first
        let date = game.created ?? fileDate ?? Date()
        saved.added[game.id] = date
        save()
        return date
    }

    /// A game that got another id (a self-added copy became its bundled profile): it keeps its place and the date it was added.
    func replace(_ id: String, with new: String) {
        guard id != new, saved.added[id] != nil || saved.order.contains(id) else { return }
        if let date = saved.added.removeValue(forKey: id) { saved.added[new] = date }
        saved.order = saved.order.contains(new) ? saved.order.filter { $0 != id } : saved.order.map { $0 == id ? new : $0 }
        save()
    }

    /// The games in the user's order: known ids first, then the rest by date added.
    func customOrder(_ games: [Game]) -> [Game] {
        let position = Dictionary(saved.order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return games.sorted { a, b in
            switch (position[a.id], position[b.id]) {
            case let (x?, y?): return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return dateAdded(a) < dateAdded(b)
            }
        }
    }

    enum Move { case beginning, up, down, end }

    /// Moves a game within `visible` (what the library shows now); hidden games keep their places.
    func move(_ id: String, _ move: Move, visible: [Game]) {
        var ids = fullOrder(including: visible)
        let shown = visible.map(\.id)
        guard let index = shown.firstIndex(of: id) else { return }
        let target: String?
        switch move {
        case .beginning: target = shown.first
        case .up: target = index > 0 ? shown[index - 1] : nil
        case .down: target = index + 1 < shown.count ? shown[index + 1] : nil
        case .end: target = shown.last
        }
        guard let target, target != id, let from = ids.firstIndex(of: id) else { return }
        ids.remove(at: from)
        guard let to = ids.firstIndex(of: target) else { return }
        ids.insert(id, at: move == .down || move == .end ? to + 1 : to)
        saved.order = ids
        save()
    }

    /// Drag and drop: `id` goes in front of `target`.
    func place(_ id: String, before target: String, visible: [Game]) {
        guard id != target else { return }
        var ids = fullOrder(including: visible)
        guard let from = ids.firstIndex(of: id) else { return }
        ids.remove(at: from)
        guard let to = ids.firstIndex(of: target) else { return }
        ids.insert(id, at: to)
        saved.order = ids
        save()
    }

    func canMove(_ id: String, _ move: Move, visible: [Game]) -> Bool {
        let shown = visible.map(\.id)
        guard let index = shown.firstIndex(of: id) else { return false }
        return move == .beginning || move == .up ? index > 0 : index + 1 < shown.count
    }

    private func fullOrder(including visible: [Game]) -> [String] {
        let all = customOrder(GameLibrary.shared.games).map(\.id)
        return all + visible.map(\.id).filter { !all.contains($0) }
    }
}
