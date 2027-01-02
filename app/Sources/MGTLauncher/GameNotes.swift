import Foundation

/// What GameAnalyzer found for a store launcher's game: one that its launcher starts by a link (its tile's program is the
/// launcher's, never the game's), or one without a profile. Graphics, 4 GB and DLSS go by it, and its window says it.
/// Any other new game without a profile gets one too, for its window only (`summary`).
struct GameNote: Codable, Equatable, Sendable {
    var facts: GameFacts
    /// PCGamingWiki's page by the game's title, only when its files don't say what it draws with.
    var page: WikiPage?
    /// The title that was looked up, also when nothing was found: it isn't asked again for the same one.
    var askedTitle: String?

    /// Its files don't say what it draws with: no program was found, or it is packed or loads its graphics while it runs.
    static func needsPage(_ facts: GameFacts) -> Bool { facts.agreedAPIs?.isEmpty == true }

    /// The files come first. For 32- or 64-bit the page counts only when no program of the game was found.
    private var usesPage: Bool { facts.programs.isEmpty }
    var is64Bit: Bool? { usesPage ? page?.is64Bit : facts.is64Bit }
    var largeAddressAware: Bool? { usesPage ? nil : facts.largeAddressAware }
    /// Empty: not known, or its programs differ.
    var apis: [GraphicsAPI] {
        guard Self.needsPage(facts) else { return facts.agreedAPIs ?? [] }
        // The page lists what the game can use, its program's data only names libraries: what both say, else the page.
        // Direct3D is what a game starts with, when it has both.
        let listed = page?.apis ?? [], named = facts.hints
        let both = listed.filter(named.contains)
        let all = !both.isEmpty ? both : !listed.isEmpty ? listed : named
        let direct3D = all.filter { [.d3d12, .d3d11, .d3d10, .d3d9, .d3d8].contains($0) }
        return direct3D.isEmpty ? all : direct3D
    }
}

/// Keeps those notes (Library/Notes.json) and gives new games their DLSS default. Games are looked at one after the other,
/// in the background, when they are added, changed or refreshed: never while a window is drawn, and no start waits.
@MainActor
final class GameNotes {
    static let shared = GameNotes()

    private var notes: [String: GameNote]
    private var waiting: [String] = []
    private var working = false
    private static let file = Paths.libraryFile("Notes.json")

    private init() {
        let saved = (try? Data(contentsOf: Self.file)).flatMap { try? JSONDecoder().decode([String: GameNote].self, from: $0) } ?? [:]
        notes = saved.mapValues { Self.paths($0, { DataFolderPath.resolved($0) }) }
        // Paths saved before they were relative: written once in the new form.
        if notes.mapValues({ Self.paths($0, { DataFolderPath.stored($0) }) }) != saved { write() }
    }

    /// The programs' and the folder's paths, saved relative to the data folder when inside it (the folder is movable).
    private static func paths(_ note: GameNote, _ change: (String) -> String) -> GameNote {
        var note = note
        note.facts.programs = note.facts.programs.map { var program = $0; program.path = change(program.path); return program }
        note.facts.folder = note.facts.folder.map(change)
        return note
    }

    /// Only for a tile that starts through its launcher's link.
    func note(for game: Game) -> GameNote? {
        game.startsByLauncherLink ? notes[game.id] : nil
    }

    /// The same for a store launcher's game with a program of its own and no profile: what its files or PCGamingWiki
    /// say where the program itself says nothing.
    func noteWithoutProfile(for game: Game) -> GameNote? {
        Self.isLaunchersWithoutProfile(game) ? notes[game.id] : nil
    }

    private static func isLaunchersWithoutProfile(_ game: Game) -> Bool {
        game.startsThrough != nil && GameLibrary.shared.profile(for: game) == nil
    }

    /// A new game without a profile that was not looked at yet: added, imported or installed, and never played.
    private func isNewWithoutProfile(_ game: Game) -> Bool {
        notes[game.id] == nil && game.lastPlayed == nil && game.startsThrough == nil && !game.exePath.isEmpty
            && !StoreLaunchers.isLauncher(game) && GameLibrary.shared.profile(for: game) == nil
    }

    private func needsLook(_ game: Game) -> Bool {
        isNewWithoutProfile(game) || Self.isOpen(game)
    }

    private static func isOpen(_ game: Game) -> Bool {
        (game.startsByLauncherLink && game.launcherGameFolder?.isEmpty == false) || game.dlssDefaultOpen
            || (isLaunchersWithoutProfile(game) && StoreLaunchers.recordedFolder(of: game) != nil)
    }

    /// "32-bit, Direct3D 11, with DLSS files": for the window of a game without a profile.
    func summary(for game: Game) -> String? {
        guard GameLibrary.shared.profile(for: game) == nil, let note = notes[game.id] else { return nil }
        return Self.summary(note)
    }

    static func summary(_ note: GameNote) -> String? {
        // DLSS's own file is 64-bit only, and so is a game that loads it (an Xbox game's program can't be read).
        let is64Bit = note.is64Bit ?? (note.facts.dlss == .found ? true : nil)
        let parts = [is64Bit.map { $0 ? "64-bit" : "32-bit" }, note.apis.isEmpty ? nil : note.apis.map(\.rawValue).joined(separator: " and "),
                     note.facts.dlss == .found ? "with DLSS files" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Looks at the game's files soon, when something depends on them.
    func check(_ game: Game) {
        guard needsLook(game), !waiting.contains(game.id) else { return }
        waiting.append(game.id)
        workOn()
    }

    /// The game's window opened: a tile without a note gets one, and an open default is decided.
    func checkIfMissing(_ game: Game) {
        if game.dlssDefaultOpen || (notes[game.id] == nil && needsLook(game)) { check(game) }
    }

    /// New games whose files were not complete before (an install or download that is done now).
    func checkOpenDefaults() {
        for game in GameLibrary.shared.customProfiles where game.dlssDefaultOpen || isNewWithoutProfile(game) { check(game) }
    }

    /// An analysis the user asked for (the Analyze window) found more: the note is the same thing, so it is kept too.
    /// For the game as it is saved only, not for a program that was just chosen in an open window.
    func keep(_ facts: GameFacts, page: WikiPage?, for game: Game) {
        guard let saved = GameLibrary.shared.game(game.id), saved.exePath == game.exePath,
              saved.startsByLauncherLink || Self.isLaunchersWithoutProfile(saved) else { return }
        var note = GameNote(facts: facts, page: notes[game.id]?.page, askedTitle: notes[game.id]?.askedTitle)
        if let page { (note.page, note.askedTitle) = (page, saved.name) }
        store(note, for: saved)
    }

    func forget(_ id: String) {
        waiting.removeAll { $0 == id }
        if notes.removeValue(forKey: id) != nil { write() }
    }

    private func workOn() {
        guard !working, !waiting.isEmpty else { return }
        working = true
        let id = waiting.removeFirst()
        Task {
            if let game = GameLibrary.shared.game(id), needsLook(game) { await look(at: game) }
            working = false
            workOn()
        }
    }

    private func look(at game: Game) async {
        guard Stores.shared.installs[game.id] == nil, game.startsByLauncherLink || game.isInstalled else { return }
        let lookup = GameLookup.make(for: game)
        let facts = await GameAnalyzer.look(lookup)
        guard facts.end == .finished || facts.end == .partial else { return }
        // A download that isn't done can lack any file.
        let launcher = StoreLaunchers.launcher(of: game)
        if let folder = StoreLaunchers.recordedFolder(of: game) {
            let download = launcher.flatMap { StoreLaunchers.spec(for: $0)?.downloadFolder }
            let state = await GameAnalyzer.timed(URL(fileURLWithPath: folder), seconds: 2) { _ in
                LauncherInstall.state(folder: folder, downloadFolder: download)
            }
            guard case .done(.none) = state else { return }
        }
        // It may have been changed or removed meanwhile.
        guard var now = GameLibrary.shared.game(game.id), now.exePath == game.exePath,
              now.launcherGameFolder == game.launcherGameFolder else { return }
        // A new tile whose number no profile lists: its title and the program that was found can still say which it is.
        if now.dlssDefaultOpen, Self.isLaunchersWithoutProfile(now), facts.programs.count == 1, let program = facts.programs.first,
           let profile = GameLibrary.shared.launcherGameProfile(now, program: URL(fileURLWithPath: program.path)) {
            now.dlssDefaultOpen = false
            GameLibrary.shared.link(profile.id, to: &now)
            GameLibrary.shared.save(now)
        }
        if now.startsByLauncherLink || Self.isLaunchersWithoutProfile(now) { await note(facts, for: now) }
        // Any other new game: its files only. Its title is sent to nobody by itself (Analyze asks for that).
        else if facts.end == .finished || facts.dlss == .found || !facts.programs.isEmpty, isNewWithoutProfile(now) {
            store(GameNote(facts: facts), for: now)
        }
        giveDefault(facts, to: game.id)
    }

    private func note(_ facts: GameFacts, for game: Game) async {
        let before = notes[game.id]
        // A look that was cut short never replaces what an earlier one found.
        if facts.end == .partial, facts.programs.isEmpty, before?.facts.programs.isEmpty == false { return }
        var note = GameNote(facts: facts, page: before?.page, askedTitle: before?.askedTitle)
        if GameNote.needsPage(facts), !game.name.isEmpty, note.askedTitle != game.name {
            // Nothing in its files says which program is the game's, or what it draws with: its title does.
            if case .pages(let pages) = await PCGamingWiki.search(name: game.name) {
                note.page = PCGamingWiki.choose(pages, name: game.name, ids: [])
                note.askedTitle = game.name
            }
            guard let now = GameLibrary.shared.game(game.id), now.name == game.name, now.exePath == game.exePath else { return }
        }
        store(note, for: game)
    }

    private func store(_ note: GameNote, for game: Game) {
        guard notes[game.id] != note else { return }
        let before = game.driver == .automatic ? Automatic.pick(for: game).choice : nil
        notes[game.id] = note
        write()
        Engine.shared.report("\(game.name): \(Self.text(note))")
        if let before {
            let after = Automatic.pick(for: game).choice
            if before != after {
                Engine.shared.report("\(game.name): Automatic now uses \(DriverStore.shared.title(for: after)), before: \(DriverStore.shared.title(for: before))")
            }
        }
        GameLibrary.shared.objectWillChange.send()
        // An open launcher gets its games' settings from a file that is made from this.
        StoreLaunchers.settingsSaved(game)
    }

    private static func text(_ note: GameNote) -> String {
        let bits = note.is64Bit.map { $0 ? "64-bit" : "32-bit" } ?? "32- or 64-bit not known"
        let graphics = note.apis.isEmpty ? "graphics not known" : note.apis.map(\.rawValue).joined(separator: ", ")
        let page = note.page.map { "PCGamingWiki: \($0.title)" }
        let source = note.facts.programs.isEmpty ? page ?? "its program was not found"
            : (note.facts.programs.map { "\($0.name) (\($0.reason.rawValue))" } + [page].compactMap { $0 }).joined(separator: ", ")
        return "\(bits), \(graphics), DLSS files: \(note.facts.dlss.rawValue); from \(source)"
    }

    private func write() {
        guard let data = try? JSONEncoder().encode(notes.mapValues { Self.paths($0, { DataFolderPath.stored($0) }) }) else { return }
        try? DataFolderPath.write(data, to: Self.file)
    }

    // MARK: DLSS by default

    /// DLSS can run for a game with these facts: its own files have it, and nothing speaks against it.
    static func dlssFits(_ facts: GameFacts) -> Bool {
        // nvngx_dlss.dll is a 64-bit file: where the program can't be read (the Xbox store keeps it encrypted), it says so itself.
        guard facts.dlss == .found, facts.is64Bit != false else { return false }
        let known = facts.allAPIs.isEmpty ? facts.hints : facts.allAPIs
        return known.isEmpty || known.contains(.d3d11) || known.contains(.d3d12)
    }

    /// Nothing about the card or DLSS was chosen for this game.
    static func hasNoCardChoice(_ game: Game) -> Bool {
        !game.nvidiaDLSS && game.windowsPC == nil && game.windowsPCCustom.isEmpty
            && WindowsPCStore.shared.chosenCard(for: game, driver: game.resolvedDriver) == nil
            && game.ownCardSetting(game.resolvedDriver) == nil
    }

    /// A new game without a profile starts with DLSS on: its files have it, its graphics can, and no card was chosen.
    static func startsWithDLSS(_ game: Game, _ facts: GameFacts) -> Bool {
        let driver = game.resolvedDriver
        return driver.countsAsMGTDXMT || driver.isMullion || driver.isD3DMetal ? dlssFits(facts) && hasNoCardChoice(game) : false
    }

    /// Once for each new game without a shipped profile (games that support DLSS get it by default, and with it the
    /// NVIDIA DLSS PC, WindowsPCStore.usesDLSSPC). Any choice of the user's ends this before (GameLibrary.save).
    private func giveDefault(_ facts: GameFacts, to id: String) {
        guard var game = GameLibrary.shared.game(id), game.dlssDefaultOpen else { return }
        // Not found in a look that was cut short is not an answer: a later look decides.
        guard facts.dlss != .notKnown, facts.dlss != .found || !facts.programs.isEmpty || facts.unreadable != nil else { return }
        game.dlssDefaultOpen = false
        if GameLibrary.shared.profile(for: game) == nil, Self.startsWithDLSS(game, facts) {
            game.nvidiaDLSS = true
            Engine.shared.report("\(game.name): its files have DLSS, so it starts with DLSS on and the NVIDIA DLSS PC (a new game's default)")
        }
        GameLibrary.shared.save(game)
    }
}

extension Game {
    /// Its launcher records no program: the tile starts the launcher's own one with a link (Ubisoft Connect). Also
    /// with another program chosen with Browse.
    var startsByLauncherLink: Bool { launcherGameFolder != nil }

    /// 32-bit, and limited to 2 GB: the 4 GB switch applies. For a game its launcher starts by a link, its own
    /// program counts, never the launcher's; nil when it isn't known.
    @MainActor var linkedNeedsLargeAddress: Bool? {
        guard let note = GameNotes.shared.note(for: self), let is64Bit = note.is64Bit else { return nil }
        return !is64Bit && note.largeAddressAware == false
    }
}

extension GameLookup {
    /// The parameters for a game of the library (or one that is being added).
    @MainActor static func make(for game: Game, parts: Parts = .all) -> GameLookup {
        var lookup = GameLookup()
        lookup.parts = parts
        lookup.known = GameLibrary.shared.knownPrograms
        lookup.folder = (StoreLaunchers.recordedFolder(of: game) ?? game.installFolder).flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
        }
        if let launcher = StoreLaunchers.launcher(of: game) {
            lookup.never = [launcher.exeURL?.deletingLastPathComponent()].compactMap { $0 }
            lookup.gameLibraries = StoreLaunchers.spec(for: launcher)?.gameLibraries ?? []
        }
        if game.startsByLauncherLink {
            // The tile's program counts only when the user chose one in the game's own folder.
            if let exe = game.exeURL, let folder = lookup.folder, GameAnalyzer.isInside(exe, folder) { lookup.program = exe }
        } else {
            lookup.program = game.exeURL
            lookup.recordedProgram = game.launcherProgram.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        }
        return lookup
    }
}

enum AntiCheat {
    /// Anti-cheat is known for this game: its profile, the stores' list, or what was found in a launcher's game's
    /// folder. launch.py looks for its folders beside the other games' programs. None of these lists is complete.
    @MainActor static func isKnown(for game: Game) -> Bool {
        Stores.shared.usesBrokenAntiCheat(game, profile: GameLibrary.shared.profile(for: game))
            || GameNotes.shared.note(for: game)?.facts.antiCheat.isEmpty == false
    }

    /// Anti-cheat's own folder beside the program, or up to three folders above it: the same look as launch.py's
    /// (anti_cheat_beside), which decides at the start. Remembered for each program while the app runs.
    @MainActor static func isBeside(_ game: Game) -> Bool {
        guard let exe = game.exeURL else { return false }
        if let known = beside[exe.path] { return known }
        var found = false, folder = exe.deletingLastPathComponent()
        for _ in 0..<4 {
            // Never a disk, the folder of disks or the Mac's top folders: other games are there.
            let parts = folder.pathComponents
            guard parts.count >= (parts.dropFirst().first == "Volumes" ? 4 : 3) else { break }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            found = names.contains { name in
                var isFolder: ObjCBool = false
                return ["easyanticheat", "battleye"].contains(name.lowercased())
                    && FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path, isDirectory: &isFolder) && isFolder.boolValue
            }
            if found { break }
            folder.deleteLastPathComponent()
        }
        // Not remembered while the program is not there: its disk may come back.
        if found || FileManager.default.fileExists(atPath: exe.path) { beside[exe.path] = found }
        return found
    }
    @MainActor private static var beside: [String: Bool] = [:]
}
