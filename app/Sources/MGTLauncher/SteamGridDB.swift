import Foundation

/// Covers from SteamGridDB, asked after GOG and Epic, only with the user's own API key
/// (steamgriddb.com, Profile > Preferences > API). The key lives in Application Support/MGT Launcher/steamgriddb-key
/// (mode 600) and is never logged or shipped with the app.
enum SteamGridDB {
    static let keyPage = URL(string: "https://www.steamgriddb.com/profile/preferences/api")!
    private static let api = "https://www.steamgriddb.com/api/v2"
    private static var keyURL: URL { Paths.steamGridDBKey }

    static var key: String? {
        guard let text = try? String(contentsOf: keyURL, encoding: .utf8) else { return nil }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    static var hasKey: Bool { key != nil }

    static func saveKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return removeKey() }
        // Created private before the key is written into it.
        FileManager.default.createFile(atPath: keyURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        try Data(trimmed.utf8).write(to: keyURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
    }

    static func removeKey() { try? FileManager.default.removeItem(at: keyURL) }

    enum CheckResult { case works, refused, unreachable }

    /// One search with the key, to tell the user whether it works.
    static func check(_ key: String) async -> CheckResult {
        guard let (_, response) = try? await request("/search/autocomplete/portal", key: key) else { return .unreachable }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return .works
        case 401, 403: return .refused
        default: return .unreachable
        }
    }

    /// A portrait cover (600x900 grid) for the best-matching game, or nil.
    static func search(title: String) async throws -> Covers.Match? {
        try await covers(title: title, limit: 1).first
    }

    /// Up to `limit` portrait covers (600x900 grids) for the best-matching game, the usual ones first.
    static func covers(title: String, limit: Int) async throws -> [Covers.Match] {
        guard let key else { return [] }
        let query = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return [] }
        struct Games: Decodable {
            struct Game: Decodable { var id: Int; var name: String; var verified: Bool? }
            var success: Bool
            var data: [Game]?
        }
        let (data, response) = try await request("/search/autocomplete/\(encoded)", key: key)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        let games = (try JSONDecoder().decode(Games.self, from: data)).data ?? []
        let folded = normalize(query)
        guard let game = games.first(where: { normalize($0.name) == folded })
            ?? games.first(where: { normalize($0.name).hasPrefix(folded) })
            ?? (folded.count >= 8 ? games.first(where: { normalize($0.name).contains(folded) }) : nil)
        else { return [] }
        struct Grids: Decodable {
            struct Grid: Decodable { var url: String; var width: Int?; var height: Int?; var nsfw: Bool?; var humor: Bool? }
            var success: Bool
            var data: [Grid]?
        }
        let (gridData, gridResponse) = try await request("/grids/game/\(game.id)?dimensions=600x900&types=static", key: key)
        guard (gridResponse as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        let grids = (try JSONDecoder().decode(Grids.self, from: gridData)).data ?? []
        let plain = grids.filter { $0.nsfw != true && $0.humor != true }
        return (plain.isEmpty ? Array(grids.prefix(1)) : plain).prefix(limit).compactMap { grid in
            guard let url = URL(string: grid.url), url.scheme == "https" else { return nil }
            return Covers.Match(gogID: nil, title: game.name, coverURL: url, source: "SteamGridDB")
        }
    }

    private static func request(_ path: String, key: String) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: URL(string: api + path)!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("MGT Launcher", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        return try await URLSession.shared.data(for: request)
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }
}
