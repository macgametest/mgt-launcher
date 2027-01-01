import Foundation

/// A cover from GOG's Dreamlist, where people vote for games GOG does not sell: so it has games the catalog lacks.
/// No key and no sign-in; only the game's name is sent, as the last part of the address its page uses itself. There is
/// no search: one name, one answer, and that is used only when its title is the same. Foundation only:
/// a test compiles this file alone.
enum DreamlistCover {
    /// "Wolfenstein: Youngblood" → "wolfenstein-youngblood", "Mirror's Edge™" → "mirrors-edge". Nil: nothing is left.
    static func slug(_ title: String) -> String? {
        let plain = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased().filter { !"'’‘`´™®©".contains($0) }
        let words = plain.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return words.isEmpty ? nil : words.joined(separator: "-")
    }

    static func address(_ title: String) -> URL? {
        slug(title).flatMap { URL(string: "https://wishlist.gog.com/api/global_wishlist/games/\($0)") }
    }

    /// The cover in an answer: the original picture, as a JPEG, from GOG's own picture server. Nil when the answer is
    /// not as expected, is for another title, or has no vertical cover.
    static func cover(in data: Data, for title: String) -> (title: String, url: URL)? {
        struct Answer: Decodable {
            struct Game: Decodable {
                struct Picture: Decodable { var url_format: String? }
                var title: String
                var vertical_cover: Picture?
            }
            var game: Game
        }
        guard let game = try? JSONDecoder().decode(Answer.self, from: data).game,
              let wanted = slug(title), slug(game.title) == wanted,
              let format = game.vertical_cover?.url_format, format.contains("{formatter}"), format.contains("{ext}"),
              let url = URL(string: format.replacingOccurrences(of: "{formatter}", with: "").replacingOccurrences(of: "{ext}", with: "jpg")),
              url.scheme == "https", url.host?.lowercased() == "images.gog.com" else { return nil }
        return (game.title, url)
    }
}
