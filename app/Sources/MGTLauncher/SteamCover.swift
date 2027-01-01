import Foundation

/// A game's portrait cover (600x900) from Steam's store, only for people without a SteamGridDB key. No key and no
/// sign-in: the store's search is sent the game's name, then the store's list says where that game's cover is (its file
/// can be in a folder that can't be guessed). Used only when the title is the same: the search also finds add-ons.
/// Steam can change or stop both; then there is no cover from here and the next source is asked. Foundation only:
/// a test compiles this file alone.
enum SteamCover {
    /// Letters and numbers only, without accents: "Wolfenstein®: Youngblood" and "wolfenstein youngblood" are the same.
    static func plain(_ title: String) -> String {
        title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func searchAddress(_ title: String) -> URL? {
        guard !plain(title).isEmpty else { return nil }
        return address("https://store.steampowered.com/api/storesearch/", [
            ("term", title.trimmingCharacters(in: .whitespacesAndNewlines)), ("l", "english"), ("cc", "US"),
        ])
    }

    /// The id of the game with this title in the search's answer, or nil.
    static func id(in data: Data, for title: String) -> Int? {
        struct Answer: Decodable {
            struct Item: Decodable { var type: String?; var id: Int; var name: String }
            var items: [Item]
        }
        let wanted = plain(title)
        guard !wanted.isEmpty, let items = try? JSONDecoder().decode(Answer.self, from: data).items else { return nil }
        return items.first { $0.type == "app" && $0.id > 0 && plain($0.name) == wanted }?.id
    }

    static func itemAddress(_ id: Int) -> URL? {
        address("https://api.steampowered.com/IStoreBrowseService/GetItems/v1/", [("input_json",
            #"{"ids":[{"appid":\#(id)}],"context":{"language":"english","country_code":"US"},"data_request":{"include_assets":true}}"#)])
    }

    /// The cover in the list's answer, from Steam's own picture server. Nil when the answer is not as expected, is for
    /// another title or id, is no game (type 0: not an add-on or a demo), or has no portrait cover in this size.
    static func cover(in data: Data, id: Int, for title: String) -> (title: String, url: URL)? {
        struct Answer: Decodable {
            struct Response: Decodable { var store_items: [Item]? }
            struct Item: Decodable {
                struct Assets: Decodable { var asset_url_format: String?; var library_capsule_2x: String? }
                var appid: Int?
                var type: Int?
                var name: String?
                var assets: Assets?
            }
            var response: Response
        }
        let wanted = plain(title), server = "shared.akamai.steamstatic.com", folder = "/store_item_assets/steam/apps/\(id)/"
        guard !wanted.isEmpty,
              let item = (try? JSONDecoder().decode(Answer.self, from: data))?.response.store_items?.first(where: { $0.appid == id }),
              item.type == 0, let name = item.name, plain(name) == wanted,
              let format = item.assets?.asset_url_format, format.contains("${FILENAME}"),
              let file = item.assets?.library_capsule_2x, !file.isEmpty,
              let url = URL(string: "https://\(server)/store_item_assets/" + format.replacingOccurrences(of: "${FILENAME}", with: file)),
              url.scheme == "https", url.host == server, url.path.hasPrefix(folder), !url.path.contains("..") else { return nil }
        return (name, url)
    }

    private static func address(_ text: String, _ items: [(String, String)]) -> URL? {
        guard var components = URLComponents(string: text) else { return nil }
        components.queryItems = items.map { URLQueryItem(name: $0.0, value: $0.1) }
        // A plus sign in a name would be read as a space.
        let query = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components.percentEncodedQuery = query
        return components.url
    }
}
