import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Game covers: fetched from GOG's public catalog or chosen by the user, cached in Covers/.
@MainActor
final class Covers: ObservableObject {
    static let shared = Covers()

    /// Bumped when a cover file changes so tiles reload their image.
    @Published private(set) var revision = 0
    @Published private(set) var fetching: Set<String> = []
    private var cache: [String: NSImage] = [:]

    struct Match {
        var gogID: String?
        var title: String
        var coverURL: URL
        var source: String          // "GOG", "Epic", "SteamGridDB", "Steam", "GOG Dreamlist" or "Microsoft Store"
    }

    /// What is shown: the game's cover, else the one MGT made for it.
    func image(for game: Game) -> NSImage? {
        if let name = game.coverFile, let image = load(name) { return image }
        return made.contains(game.id) ? load("made/\(game.id).png") : nil
    }

    /// The game has a cover that was found or chosen. One that MGT made is none: a real one is still looked for.
    func hasCover(_ game: Game) -> Bool { game.coverFile.flatMap(load) != nil }

    /// What is shown is the cover MGT made (for a store launcher: the launcher cover, which a tab colour may tint).
    func showsMadeCover(_ game: Game) -> Bool { !hasCover(game) && made.contains(game.id) }

    private func load(_ name: String) -> NSImage? {
        let key = "\(name)#\(revision)"
        if let image = cache[key] { return image }
        guard let image = NSImage(contentsOf: Paths.covers.appendingPathComponent(name)) else { return nil }
        cache[key] = image
        return image
    }

    // MARK: Covers MGT makes

    private static var madeFolder: URL { Paths.covers.appendingPathComponent("made", isDirectory: true) }
    /// A store launcher's icon alone (Covers/made/icons/<id>.png), so its cover can be drawn in its tab's colour.
    private static var iconsFolder: URL { madeFolder.appendingPathComponent("icons", isDirectory: true) }
    /// Launchers whose icon was looked for in this run (found or not): looked for once.
    private var iconsLooked: Set<String> = []

    /// A store launcher's icon for its tinted cover. Missing (a cover made before icons were kept): read from the
    /// launcher's program once, in the background; the cover is drawn without it until then.
    func launcherIcon(for game: Game) -> NSImage? {
        if let image = load("made/icons/\(game.id).png") { return image }
        guard !iconsLooked.contains(game.id), game.isInstalled, let exe = game.exeURL else { return nil }
        iconsLooked.insert(game.id)
        Task {
            guard let data = await extractIcon(exe) else { return }
            saveIcon(data, for: game.id)
        }
        return nil
    }

    private func saveIcon(_ data: Data, for id: String) {
        do {
            try FileManager.default.createDirectory(at: Self.iconsFolder, withIntermediateDirectories: true)
            try data.write(to: Self.iconsFolder.appendingPathComponent("\(id).png"), options: .atomic)
        } catch { return }
        cache.removeAll()
        revision += 1
    }
    /// The ids of the games with a made cover (Covers/made/<id>.png), read once.
    private lazy var made = Set(((try? FileManager.default.contentsOfDirectory(atPath: Self.madeFolder.path)) ?? [])
        .filter { $0.hasSuffix(".png") }.map { ($0 as NSString).deletingPathExtension })

    /// For a program installed by its own installer that no source has a cover for: the profile's own picture, else the
    /// program's icon (128 pixels or more) on MGT's cover. A store launcher (EA app, Rockstar, Ubisoft Connect,
    /// Battle.net) always gets the one launcher cover: its icon on navy (LauncherCover), the same for all of them. Made
    /// on this Mac, nothing is downloaded; kept apart from found and chosen covers, which are always shown first.
    func makeCover(for game: Game) async {
        guard !hasCover(game), !made.contains(game.id) else { return }
        await makeOwnCover(for: game) { !self.hasCover(GameLibrary.shared.game(game.id) ?? game) }
    }

    /// MGT's own cover of `game` (makeCover), made now whether or not the game has another; `keep` decides at the end
    /// whether it is saved. False when the game has none (no installer profile, not installed, no picture).
    @discardableResult
    private func makeOwnCover(for game: Game, keep: () -> Bool = { true }) async -> Bool {
        guard game.isInstalled, let installer = GameLibrary.shared.profile(for: game)?.installer else { return false }
        let launcher = installer.launcherGames != nil
        var data = launcher ? nil : installer.coverArt.flatMap { try? Data(contentsOf: Paths.resources.appendingPathComponent("CoverArt/\($0)")) }
        if data == nil, let exe = game.exeURL {
            let icon = await extractIcon(exe)
            // A launcher's icon is kept too, for its cover in a tab colour.
            if launcher, let icon, keep() { saveIcon(icon, for: game.id) }
            data = iconCover(icon.flatMap(NSImage.init(data:)), title: game.name, launcher: launcher)
        }
        guard let data, NSImage(data: data) != nil, keep() else { return false }
        do {
            try FileManager.default.createDirectory(at: Self.madeFolder, withIntermediateDirectories: true)
            try data.write(to: Self.madeFolder.appendingPathComponent("\(game.id).png"), options: .atomic)
        } catch { return false }
        made.insert(game.id)
        cache.removeAll()
        revision += 1
        Engine.shared.report("Cover for \(game.name) made on this Mac")
        return true
    }

    // MARK: Back to MGT's own cover (Look Up Cover)

    /// The picture MGT's own cover of `game` is: the one made on this Mac, made now when it is missing (a launcher's,
    /// an installed program's icon cover). Nil: the game's own cover is the one drawn from its name (GeneratedCover).
    func ownCoverImage(for game: Game) async -> NSImage? {
        if !made.contains(game.id) { await makeOwnCover(for: game) }
        return made.contains(game.id) ? load("made/\(game.id).png") : nil
    }

    /// The game goes back to MGT's own cover: its found or chosen cover file is removed and no cover is looked up for
    /// it again until the user chooses another one (`ownCover`).
    func useOwnCover(for game: Game, library: GameLibrary?) {
        for old in (try? FileManager.default.contentsOfDirectory(atPath: Paths.covers.path)) ?? []
        where (old as NSString).deletingPathExtension == game.id {
            try? FileManager.default.removeItem(at: Paths.covers.appendingPathComponent(old))
        }
        cache.removeAll()
        revision += 1
        if let library, var saved = library.game(game.id) {
            saved.coverFile = nil
            saved.ownCover = true
            library.save(saved)
        }
        Engine.shared.report("Cover for \(game.name): back to MGT's own")
    }

    /// The program's icon (its file as the engine wrote it), when it has 128 pixels or more.
    private func extractIcon(_ exe: URL) async -> Data? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("mgt-icon-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let code: Int32 = await withCheckedContinuation { continuation in
            Engine.shared.runTask(["--extract-icon", exe.path, file.path], onLine: { _ in }) { continuation.resume(returning: $0) }
        }
        guard code == 0, let data = try? Data(contentsOf: file), let image = NSImage(data: data),
              (image.representations.map(\.pixelsWide).max() ?? 0) >= 128 else { return nil }
        return data
    }

    /// The program's icon on MGT's cover (a launcher's on the launcher cover, also without an icon).
    private func iconCover(_ icon: NSImage?, title: String, launcher: Bool) -> Data? {
        let renderer: ImageRenderer<AnyView>
        if launcher {
            renderer = ImageRenderer(content: AnyView(LauncherCover(title: title, icon: icon).frame(width: 600, height: 900)))
        } else {
            guard let icon else { return nil }
            renderer = ImageRenderer(content: AnyView(GeneratedCover(title: title, compact: false, icon: icon).frame(width: 600, height: 900)))
        }
        renderer.scale = 1
        return renderer.cgImage.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }

    /// With a removed game: the cover MGT made for it.
    func forgetMade(_ id: String) {
        try? FileManager.default.removeItem(at: Self.iconsFolder.appendingPathComponent("\(id).png"))
        iconsLooked.remove(id)
        guard made.remove(id) != nil else { return }
        try? FileManager.default.removeItem(at: Self.madeFolder.appendingPathComponent("\(id).png"))
    }

    /// Library games get their cover once (a shipped profile nobody uses gets none). Failures are retried on the next start.
    func fetchMissingCovers(library: GameLibrary) {
        remakeLauncherCoversOnce(library: library)
        for game in library.games { fetchIfMissing(game, library: library) }
    }

    /// The store launchers' covers made before the one launcher cover (each in a colour from its name) are made again,
    /// once per data folder (a marker file in Covers/made). Found and chosen covers are not touched.
    private func remakeLauncherCoversOnce(library: GameLibrary) {
        let marker = Self.madeFolder.appendingPathComponent(".launcher-cover-1")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        for game in library.games where made.contains(game.id) && StoreLaunchers.spec(for: game) != nil { forgetMade(game.id) }
        try? FileManager.default.createDirectory(at: Self.madeFolder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: marker.path, contents: Data())
        cache.removeAll()
        revision += 1
    }

    /// The games whose cover is being looked for, so two callers never look for the same one at once.
    private var looking: Set<String> = []

    /// One game's cover when it has none: found, else made here (makeCover). Also when a shipped profile's game comes
    /// into the library.
    func fetchIfMissing(_ game: Game, library: GameLibrary) {
        guard !hasCover(game), looking.insert(game.id).inserted else { return }
        // The user went back to MGT's own cover: it is made when missing, never looked up.
        if game.ownCover {
            Task { defer { looking.remove(game.id) }; await makeCover(for: library.game(game.id) ?? game) }
            return
        }
        Task {
            defer { looking.remove(game.id) }
            // A store launcher is not looked up: all of them get the same launcher cover.
            if StoreLaunchers.spec(for: game) != nil { return await makeCover(for: library.game(game.id) ?? game) }
            do {
                _ = try await fetchAndStore(for: game, library: library)
            } catch {
                Engine.shared.report("log Cover for \(game.name) was not fetched: \(error.localizedDescription)")
                await makeCover(for: library.game(game.id) ?? game)
            }
        }
    }

    /// The titles a game is searched by, and its GOG id: the id from the profile, the game, or GOG's record in the game
    /// folder; the record's name is a better query than a name taken from the .exe ("ShadowOfWar").
    private func searchTerms(for game: Game) -> (titles: [String], gogID: String?) {
        let record = game.exeURL.flatMap { Launcher.gogInfo(near: $0) }
        let catalogID = GameLibrary.shared.profile(for: game)?.store(.gog)?.catalogId ?? game.gogID ?? record?.id
        // A store launcher's short names written out come first, so that the right edition is found.
        var titles = [StoreLaunchers.coverTitle(for: game), Launcher.cleanTitle(game.name)].compactMap { $0 }
        if let record { titles.append(record.name) }
        titles.append(Launcher.spacedName(Launcher.cleanTitle(game.name)))
        var tried = Set<String>()
        return (titles.filter { !$0.isEmpty && tried.insert($0.lowercased()).inserted }, catalogID)
    }

    /// Looks the game up on GOG (by its GOG id when known, otherwise by title) and caches the cover. Used when a game
    /// has no cover yet: the first match is taken. A game that has one gets the picker instead (`candidates`).
    @discardableResult
    func fetchAndStore(for game: Game, library: GameLibrary?) async throws -> Match {
        fetching.insert(game.id)
        defer { fetching.remove(game.id) }
        let (titles, catalogID) = searchTerms(for: game)
        var found: Match?
        for title in titles where found == nil { found = try? await Self.search(title: title, gogID: catalogID) }
        for title in titles where found == nil { found = try? await Self.searchEpic(title: title) }
        // SteamGridDB with the user's own key (Settings > Accounts); without one, Steam's store.
        if SteamGridDB.hasKey {
            for title in titles where found == nil { found = try? await SteamGridDB.search(title: title) }
        } else if found == nil {
            found = await Self.searchSteam(titles: titles)
        }
        // Games GOG does not sell (a title must be the same).
        for title in titles where found == nil { found = try? await Self.searchDreamlist(title: title) }
        // A program that is in no game store: its poster in Microsoft's public list, by the id in its profile.
        if found == nil, let id = GameLibrary.shared.profile(for: game)?.installer?.coverProduct,
           let poster = try? await XboxSupport.poster(id) {
            found = Match(gogID: nil, title: poster.title, coverURL: poster.url, source: "Microsoft Store")
        }
        guard let match = found else {
            throw DriverError(SteamGridDB.hasKey
                ? "No cover found for “\(game.name)” on GOG, its Dreamlist, Epic or SteamGridDB. Choose an image instead."
                : "No cover found for “\(game.name)” on GOG, its Dreamlist, Epic or Steam. Choose an image, or add a SteamGridDB key in Settings > Accounts.")
        }
        try await use(match, for: game, library: library)
        return match
    }

    /// Every cover found for a game, for the picker (a game that already has a cover is never
    /// changed without the user's choice). GOG's and Epic's match, then several SteamGridDB covers when there is a key,
    /// else Steam's. These are asked here even when GOG has the game, for more portrait covers to choose from.
    func candidates(for game: Game) async -> [Match] {
        fetching.insert(game.id)
        defer { fetching.remove(game.id) }
        let (titles, catalogID) = searchTerms(for: game)
        var gog: Match?, epic: Match?
        for title in titles where gog == nil { gog = try? await Self.search(title: title, gogID: catalogID) }
        for title in titles where epic == nil { epic = try? await Self.searchEpic(title: title) }
        var grid: [Match] = []
        if SteamGridDB.hasKey {
            for title in titles where grid.isEmpty { grid = (try? await SteamGridDB.covers(title: title, limit: 6)) ?? [] }
        } else if let steam = await Self.searchSteam(titles: titles) {
            grid = [steam]
        }
        var dreamlist: Match?
        for title in titles where dreamlist == nil { dreamlist = try? await Self.searchDreamlist(title: title) }
        var seen = Set<URL>()
        return ([gog, epic, dreamlist].compactMap { $0 } + grid).filter { seen.insert($0.coverURL).inserted }
    }

    /// Downloads a found cover and makes it the game's cover.
    func use(_ match: Match, for game: Game, library: GameLibrary?) async throws {
        let (data, response) = try await URLSession.shared.data(from: match.coverURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200, NSImage(data: data) != nil else {
            throw DriverError("The cover image could not be downloaded.")
        }
        try store(data, as: Self.fileName(for: game, match: match), for: game, library: library)
        Engine.shared.report("Cover for \(game.name) fetched from \(match.source) (\(match.title))")
    }

    static func fileName(for game: Game, match: Match) -> String {
        // An address can end in something that is no file type (Microsoft's list: a dot and an id).
        let type = match.coverURL.pathExtension.lowercased()
        return "\(game.id).\(["jpg", "jpeg", "png", "webp"].contains(type) ? type : "jpg")"
    }

    /// Asks for a local image and uses it as the cover. Returns the stored file name.
    func chooseImage(for game: Game, library: GameLibrary?) -> String? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.prompt = "Use as Cover"
        panel.message = "Choose a cover image. Portrait images (2:3) look best."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return useImage(at: url, for: game, library: library)
    }

    /// Uses a local image file (chosen or dropped on the cover) as the game's cover. Returns the stored file name.
    func useImage(at url: URL, for game: Game, library: GameLibrary?) -> String? {
        guard let data = try? Data(contentsOf: url), NSImage(data: data) != nil else { return nil }
        let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased()
        let name = "\(game.id).\(ext)"
        try? store(data, as: name, for: game, library: library)
        return name
    }

    /// Writes cover data for a game (also for a draft that is not saved yet) and points the game at it.
    func store(_ data: Data, as name: String, for game: Game, library: GameLibrary?, adjust: (inout Game) -> Void = { _ in }) throws {
        // One cover per game: drop the old file if it had another extension.
        for old in (try? FileManager.default.contentsOfDirectory(atPath: Paths.covers.path)) ?? []
        where old != name && (old as NSString).deletingPathExtension == game.id {
            try? FileManager.default.removeItem(at: Paths.covers.appendingPathComponent(old))
        }
        try data.write(to: Paths.covers.appendingPathComponent(name), options: .atomic)
        cache.removeAll()
        revision += 1
        if let library, var saved = library.game(game.id) {
            saved.coverFile = name
            saved.ownCover = false
            adjust(&saved)
            library.save(saved)
        }
    }

    /// Removes the cover stored for a game that was not added after all.
    func discard(_ id: String) {
        for old in (try? FileManager.default.contentsOfDirectory(atPath: Paths.covers.path)) ?? []
        where (old as NSString).deletingPathExtension == id {
            try? FileManager.default.removeItem(at: Paths.covers.appendingPathComponent(old))
        }
        cache.removeAll()
        revision += 1
    }

    /// A cover found while a game was being added becomes the cover of the game with this id. Returns its new file name;
    /// nil when it could not be moved (that game keeps the cover it has).
    func move(_ name: String, to id: String) -> String? {
        let file = Paths.covers.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: file) else { return nil }
        let ext = (name as NSString).pathExtension
        let new = ext.isEmpty ? id : "\(id).\(ext)"
        guard (try? store(data, as: new, for: Game(id: id), library: nil)) != nil else { return nil }
        try? FileManager.default.removeItem(at: file)
        return new
    }

    // MARK: GOG catalog

    static func search(title: String, gogID: String?) async throws -> Match? {
        let query = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        var components = URLComponents(string: "https://catalog.gog.com/v1/catalog")!
        components.queryItems = [
            URLQueryItem(name: "limit", value: "20"),
            URLQueryItem(name: "query", value: "like:\(query)"),
            URLQueryItem(name: "order", value: "desc:score"),
            URLQueryItem(name: "productType", value: "in:game,pack"),
            URLQueryItem(name: "locale", value: "en-US"),
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("MGT Launcher", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw DriverError("GOG's catalog did not answer.")
        }
        struct Catalog: Decodable {
            struct Product: Decodable {
                var id: String
                var title: String
                var coverVertical: String?
                var productType: String?
            }
            var products: [Product]
        }
        let products = try JSONDecoder().decode(Catalog.self, from: data).products
        let usable = products.filter { ($0.coverVertical ?? "").hasPrefix("https://") }
        let folded = normalize(query)
        let pick = usable.first { $0.id == gogID }
            ?? usable.first { normalize($0.title) == folded }
            ?? usable.first { normalize($0.title).hasPrefix(folded) || folded.hasPrefix(normalize($0.title)) }
            // A name from an .exe or folder ("Shadow Of War") inside the store title ("Middle-earth: Shadow of War
            // Definitive Edition"); long names only, so short ones don't pick another game. Games before packs.
            ?? (folded.count >= 8 ? (usable.first { $0.productType == "game" && normalize($0.title).contains(folded) }
                                     ?? usable.first { normalize($0.title).contains(folded) }) : nil)
        guard let pick, let cover = pick.coverVertical, let url = URL(string: cover) else { return nil }
        return Match(gogID: pick.id, title: pick.title, coverURL: url, source: "GOG")
    }

    /// Epic's own store API sits behind a browser check, so covers for Epic-only games come from
    /// the public egdata.app mirror of Epic's catalog (portrait "OfferImageTall").
    static func searchEpic(title: String) async throws -> Match? {
        let query = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, var components = URLComponents(string: "https://api.egdata.app/autocomplete") else { return nil }
        components.queryItems = [URLQueryItem(name: "query", value: query)]
        var request = URLRequest(url: components.url!)
        request.setValue("MGT Launcher", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        struct Results: Decodable {
            struct Element: Decodable { var id: String; var title: String; var offerType: String? }
            var elements: [Element]
        }
        let (data, _) = try await URLSession.shared.data(for: request)
        let elements = try JSONDecoder().decode(Results.self, from: data).elements
        let folded = normalize(query)
        guard let pick = elements.first(where: { normalize($0.title) == folded })
            ?? elements.first(where: { $0.offerType == "BASE_GAME" && normalize($0.title).hasPrefix(folded) })
            ?? (folded.count >= 8 ? elements.first(where: { $0.offerType == "BASE_GAME" && normalize($0.title).contains(folded) }) : nil)
        else { return nil }
        var offerRequest = URLRequest(url: URL(string: "https://api.egdata.app/offers/\(pick.id)")!)
        offerRequest.setValue("MGT Launcher", forHTTPHeaderField: "User-Agent")
        struct Offer: Decodable {
            struct Image: Decodable { var type: String; var url: String }
            var keyImages: [Image]?
        }
        let (offerData, _) = try await URLSession.shared.data(for: offerRequest)
        let images = try JSONDecoder().decode(Offer.self, from: offerData).keyImages ?? []
        guard let image = images.first(where: { $0.type == "OfferImageTall" }) ?? images.first(where: { $0.type == "DieselStoreFrontTall" }),
              let url = URL(string: image.url) else { return nil }
        return Match(gogID: nil, title: pick.title, coverURL: url, source: "Epic")
    }

    /// GOG's Dreamlist (DreamlistCover). Anything but a good answer for the same title is no cover.
    static func searchDreamlist(title: String) async throws -> Match? {
        guard let address = DreamlistCover.address(title) else { return nil }
        var request = URLRequest(url: address)
        request.setValue("MGT Launcher", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let found = DreamlistCover.cover(in: data, for: title) else { return nil }
        return Match(gogID: nil, title: found.title, coverURL: found.url, source: "GOG Dreamlist")
    }

    /// Steam's store (SteamCover). When Steam refuses or does not answer, it is not asked for the other titles: the next
    /// source comes at once.
    static func searchSteam(titles: [String]) async -> Match? {
        func answer(_ address: URL) async throws -> Data? {
            var request = URLRequest(url: address)
            request.setValue("MGT Launcher", forHTTPHeaderField: "User-Agent")
            request.httpShouldHandleCookies = false
            request.timeoutInterval = 10
            let (data, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200 ? data : nil
        }
        for title in titles {
            guard let search = SteamCover.searchAddress(title) else { continue }
            guard let results = try? await answer(search) else { return nil }
            guard let id = SteamCover.id(in: results, for: title), let address = SteamCover.itemAddress(id) else { continue }
            guard let item = try? await answer(address) else { return nil }
            if let found = SteamCover.cover(in: item, id: id, for: title) {
                return Match(gogID: nil, title: found.title, coverURL: found.url, source: "Steam")
            }
        }
        return nil
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }
}
