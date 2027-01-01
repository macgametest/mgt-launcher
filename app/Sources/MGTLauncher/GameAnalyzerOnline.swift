import Foundation

// MARK: PCGamingWiki

/// What MGT Launcher reads from a PCGamingWiki page (its public wiki interface; texts stay on the wiki, shown with a link).
struct WikiPage: Codable, Equatable, Sendable {
    struct Argument: Codable, Equatable, Sendable { var token: String; var purpose: String }
    /// What the page says about Denuvo. It can be about another store or an older version.
    enum Denuvo: String, Codable, Sendable { case listed, removed }

    var title: String
    var url: URL
    /// The page's GOG, Steam or Microsoft Store id matched the game's.
    var confirmed = false
    var graphics: [String]
    var arguments: [Argument]
    /// The GOG, Steam and Microsoft Store ids on the page.
    var ids: Set<String>
    var apis: [GraphicsAPI]
    /// Nil: it doesn't say, or it has both.
    var is64Bit: Bool?
    var denuvo: Denuvo?
}

/// The online part of a look at a game, with one time limit for all of it.
enum PCGamingWiki {
    enum Result: Sendable {
        /// Pages that can be the game's, in the order the search gave them.
        case pages([WikiPage])
        case failed
        case tooLong
    }

    private static let api = "https://www.pcgamingwiki.com/w/api.php"
    private static let maximumBytes = 4 << 20

    /// Searches by name and reads at most two pages. Only the name is sent; ids are compared here (`choose`).
    static func search(name: String, seconds: Double = 5) async -> Result {
        await withTaskGroup(of: Result.self) { group in
            group.addTask { await pages(name: name, seconds: seconds) }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return .tooLong
            }
            let first = await group.next() ?? .failed
            group.cancelAll()
            return first
        }
    }

    /// The page with one of these ids; else the one with exactly this name, when only one has it; else the same without
    /// the name's edition ("Dishonored - Definitive Edition").
    static func choose(_ pages: [WikiPage], name: String, ids: Set<String>) -> WikiPage? {
        if let page = pages.first(where: { !$0.ids.isDisjoint(with: ids) }) {
            var page = page
            page.confirmed = true
            return page
        }
        for name in [plain(name), withoutEdition(name)].compactMap({ $0 }) {
            let key = fold(name)
            // Two names of one page (a redirect) are one page.
            let same = pages.filter { !key.isEmpty && fold($0.title) == key }
            if let page = same.first { return Set(same.map(\.title)).count == 1 ? page : nil }
        }
        return nil
    }

    /// The name as the wiki writes it: without ™ ® © and a store's "(PC)", which its search doesn't find.
    static func plain(_ name: String) -> String {
        name.replacingOccurrences(of: "[™®©]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s*[(\[](pc|windows|windows edition|xbox|microsoft store)[)\]]\s*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }

    /// Nil when it names no edition. Editions that are often a game of their own ("Special", "Enhanced") stay.
    static func withoutEdition(_ name: String) -> String? {
        let name = plain(name)
        let short = name.replacingOccurrences(of: #"[\s:,–—-]*\b(the )?((digital )?(definitive|complete|deluxe|gold|ultimate|premium|standard|game of the year|goty) edition|goty|game of the year)$"#,
                                              with: "", options: [.regularExpression, .caseInsensitive])
        return short.isEmpty || short == name ? nil : short
    }

    private static func titles(_ name: String, seconds: Double) async -> [String]? {
        guard let url = address([("action", "query"), ("list", "search"), ("srsearch", name), ("srlimit", "5"), ("srprop", "")]),
              let object = await json(url, seconds: seconds) as? [String: Any],
              let results = (object["query"] as? [String: Any])?["search"] as? [[String: Any]] else { return nil }
        return results.compactMap { $0["title"] as? String }
    }

    private static func pages(name: String, seconds: Double) async -> Result {
        var key = fold(plain(name))
        guard var titles = await titles(plain(name), seconds: seconds) else { return .failed }
        if !titles.contains(where: { fold($0) == key }), let short = withoutEdition(name), let more = await Self.titles(short, seconds: seconds) {
            // The game itself, when this edition has no page.
            if more.contains(where: { fold($0) == fold(short) }) { key = fold(short) }
            titles = more + titles.filter { !more.contains($0) }
        }
        // Pages with exactly this name first.
        let order = titles.filter { fold($0) == key } + titles.filter { fold($0) != key }
        var found: [WikiPage] = []
        var failed = false
        for title in order.prefix(2) {
            guard !Task.isCancelled else { return .tooLong }
            guard let page = await page(title, seconds: seconds) else { failed = true; continue }
            // A redirect leads to a page that is there already.
            if !found.contains(where: { $0.title == page.title }) { found.append(page) }
        }
        return found.isEmpty && failed ? .failed : .pages(found)
    }

    static func fold(_ text: String) -> String {
        text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    private static func address(_ items: [(String, String)]) -> URL? {
        var components = URLComponents(string: api)
        components?.queryItems = (items + [("format", "json")]).map { URLQueryItem(name: $0.0, value: $0.1) }
        return components?.url
    }

    private static func json(_ url: URL, seconds: Double) async -> Any? {
        var request = URLRequest(url: url)
        request.setValue("MGT Launcher (macOS game launcher)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = seconds
        guard let (bytes, response) = try? await URLSession.shared.bytes(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > maximumBytes { return nil }
            }
        } catch { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// The page's wikitext (redirects followed): its ids, graphics fields, protection and command-line arguments.
    private static func page(_ title: String, seconds: Double) async -> WikiPage? {
        guard let url = address([("action", "parse"), ("page", title), ("prop", "wikitext"), ("redirects", "1")]),
              let object = await json(url, seconds: seconds) as? [String: Any],
              let parse = object["parse"] as? [String: Any], let pageTitle = parse["title"] as? String,
              let text = (parse["wikitext"] as? [String: Any])?["*"] as? String else { return nil }
        return read(title: pageTitle, text: text)
    }

    static func read(title: String, text: String) -> WikiPage? {
        func field(_ name: String) -> String? {
            guard let range = text.range(of: #"\|\s*"# + name + #"\s*=([^\n|]*)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
            let value = text[range].split(separator: "=", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            // "2093619782 <!-- a note -->"
            let plain = value.components(separatedBy: "<").first?.trimmingCharacters(in: .whitespaces) ?? ""
            return plain.isEmpty ? nil : plain
        }
        var ids = Set<String>()
        for name in ["gogcom id", "gogcom id side", "steam appid", "steam appid side"] {
            for id in (field(name) ?? "").split(separator: ",") { ids.insert(id.trimmingCharacters(in: .whitespaces)) }
        }
        // The Microsoft Store row of the availability table: {{Availability/row| Microsoft Store | 9P1JS86M9SXH | …}}.
        var rest = text[...]
        while let range = rest.range(of: #"\{\{Availability/row\|\s*Microsoft Store\s*\|\s*[A-Za-z0-9]+"#, options: .regularExpression) {
            if let id = rest[range].split(separator: "|").last?.trimmingCharacters(in: .whitespaces) { ids.insert(id.uppercased()) }
            rest = rest[range.upperBound...]
        }
        ids.remove("")

        var graphics: [String] = []
        var apis = Set<GraphicsAPI>()
        func isNo(_ value: String) -> Bool { ["false", "unknown", "n/a", "no"].contains(value.lowercased()) }
        for (key, label) in [("direct3d versions", "Direct3D"), ("vulkan versions", "Vulkan"), ("opengl versions", "OpenGL")] {
            guard let value = field(key), !isNo(value) else { continue }
            graphics.append(value.lowercased() == "true" ? label : "\(label) \(value)")
            switch label {
            case "Vulkan": apis.insert(.vulkan)
            case "OpenGL": apis.insert(.openGL)
            default:
                for part in value.split(whereSeparator: { ", /".contains($0) }) {
                    switch part.split(separator: ".").first.map({ $0.prefix { $0.isNumber } }).map(String.init) {
                    case "12": apis.insert(.d3d12)
                    case "11": apis.insert(.d3d11)
                    case "10": apis.insert(.d3d10)
                    case "9": apis.insert(.d3d9)
                    case "8": apis.insert(.d3d8)
                    default: break
                    }
                }
            }
        }
        let has64 = field("windows 64-bit exe")?.lowercased() == "true"
        let has32 = field("windows 32-bit exe")?.lowercased() == "true"
        if has64 { graphics.append("64-bit") }
        if has32 { graphics.append("32-bit") }

        let address = "https://www.pcgamingwiki.com/wiki/" + title.replacingOccurrences(of: " ", with: "_")
        guard let pageURL = URL(string: address.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? address) else { return nil }
        return WikiPage(title: title, url: pageURL, graphics: graphics, arguments: arguments(text), ids: ids,
                        apis: GameAnalyzer.sorted(apis), is64Bit: has64 == has32 ? nil : has64, denuvo: denuvo(text))
    }

    /// Denuvo is named in an availability row or a note below it. Its anti-cheat is another product.
    private static func denuvo(_ text: String) -> WikiPage.Denuvo? {
        var listed = false, removed = false
        for line in text.split(separator: "\n") {
            let line = line.lowercased()
            guard line.contains("denuvo"), !line.contains("anti-cheat"), !line.contains("anticheat") else { continue }
            if line.contains("removed") || line.contains("formerly") {
                removed = true
            } else if line.contains("{{drm|denuvo") || line.contains("availability/row") {
                listed = true
            }
        }
        // Both: it was removed from some copies or at some time, so the page doesn't say what this copy has.
        return listed && removed ? nil : listed ? .listed : removed ? .removed : nil
    }

    /// Arguments: <code>-x</code> on a line that mentions command line arguments, named after the section above it.
    private static func arguments(_ text: String) -> [WikiPage.Argument] {
        var arguments: [WikiPage.Argument] = []
        var section = "Argument"
        for line in text.split(separator: "\n") {
            if line.hasPrefix("==") { section = line.trimmingCharacters(in: CharacterSet(charactersIn: "= ")) }
            guard line.lowercased().contains("command line argument") else { continue }
            var rest = line[...]
            while let open = rest.range(of: "<code>"), let close = rest.range(of: "</code>", range: open.upperBound..<rest.endIndex) {
                let token = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
                if (token.hasPrefix("-") || token.hasPrefix("+")), token.count < 60, !arguments.contains(where: { $0.token == token }) {
                    let purpose = line.lowercased().contains("windowed notes") ? "Window" : section
                    arguments.append(.init(token: token, purpose: purpose))
                }
                rest = rest[close.upperBound...]
            }
        }
        return Array(arguments.prefix(8))
    }
}
