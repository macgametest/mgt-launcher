import AppKit
import SwiftUI

// MARK: Analyze

/// Analyze (Add a Game, game window > Advanced): asks GameAnalyzer what the game is, optionally looks it up on
/// PCGamingWiki at the same time, and offers settings the user can apply. Started only by the user; no setting changes
/// until Apply, and it always ends in time. Never marks a game tested or writes results.
@MainActor
final class GameAnalysis: ObservableObject {
    enum Phase: Equatable { case ready, running, done, cancelled }

    /// One of the five questions, its answer, and where it comes from.
    struct Answer: Identifiable, Equatable {
        var id: String { question }
        var question: String
        var text: String
        var source: String
        var known = true
    }

    struct Finding: Identifiable {
        let id = UUID()
        var text: String
        var warning = false
    }

    struct Suggestion: Identifiable {
        let id = UUID()
        var title: String
        var reason: String
        var checked: Bool
        var apply: (inout Game) -> Void
    }

    enum Step: String, CaseIterable { case files = "Reading the game's files", online = "Searching PCGamingWiki" }

    @Published private(set) var phase: Phase = .ready
    /// The files and the website are asked at the same time.
    @Published private(set) var finished: Set<Step> = []
    @Published private(set) var answers: [Answer] = []
    @Published private(set) var findings: [Finding] = []
    @Published var suggestions: [Suggestion] = []
    /// Graphics that fit better than the game's present ones: one is picked, or none (Keep Automatic):
    /// Direct3D 8 and 9 on MTLd3D, OpenGL on WineMetalGL, both offered when the game has both,
    /// Direct3D first. Only here, never in Automatic itself.
    @Published private(set) var graphicsOptions: [GraphicsOption] = []
    @Published var graphicsChoice: DriverChoice?
    /// The game's program was read, so "the current settings fit" means something.
    @Published private(set) var exeRead = true
    /// Something wasn't finished: Try Again makes sense.
    @Published private(set) var incomplete = false
    @Published private(set) var source: (title: String, url: URL)?
    @Published var lookOnline = true

    struct GraphicsOption: Identifiable {
        var id: DriverChoice { choice }
        var choice: DriverChoice
        var reason: String
    }

    /// Something to apply: a ticked suggestion or a graphics choice.
    var hasChanges: Bool { suggestions.contains { $0.checked } || graphicsChoice != nil }
    var hasSuggestions: Bool { !suggestions.isEmpty || !graphicsOptions.isEmpty }
    var steps: [Step] { lookOnline ? Step.allCases : [.files] }

    private var task: Task<Void, Never>?
    /// What was read for the game that is analyzed.
    private struct Read: Sendable {
        var facts: GameFacts
        var local: LocalAnalysis?
    }

    func start(_ game: Game) {
        let lookup = GameLookup.make(for: game)
        guard phase != .running, let place = lookup.folder ?? lookup.program ?? lookup.recordedProgram else { return }
        task?.cancel()
        phase = .running
        (finished, answers, findings, suggestions) = ([], [], [], [])
        (graphicsOptions, graphicsChoice, source, incomplete) = ([], nil, nil, false)
        let online = lookOnline
        let name = game.name.isEmpty ? game.exeURL.map(Launcher.suggestedName(for:)) ?? "" : game.name
        task = Task { [weak self] in
            async let search: PCGamingWiki.Result? = online && !name.isEmpty ? PCGamingWiki.search(name: name) : nil
            let timed = await GameAnalyzer.timed(place, seconds: lookup.limits.seconds) { limit in
                let facts = GameAnalyzer.read(lookup, limit: limit)
                let exe = lookup.program ?? facts.programs.first.map { URL(fileURLWithPath: $0.path) }
                return Read(facts: facts, local: exe.map { LocalAnalysis.run(exe: $0, limit: limit) })
            }
            guard let self, !Task.isCancelled else { return }
            let read: Read
            switch timed {
            case .done(let value): read = value
            case .tooLong: read = Read(facts: GameFacts(end: .partial))
            case .diskBusy: read = Read(facts: GameFacts(end: .diskBusy))
            case .cancelled: return
            }
            self.finished.insert(.files)
            self.answers = Self.answers(read.facts, local: read.local, page: nil)
            let result = await search
            guard !Task.isCancelled else { return }
            self.finished.insert(.online)
            var page: WikiPage?
            if case .pages(let pages) = result {
                let ids = [game.gogID, read.local?.gogID, read.local?.steamAppID,
                           (read.local?.xbox?.storeID ?? game.xboxID)?.uppercased()].compactMap { $0 }
                page = PCGamingWiki.choose(pages, name: read.local?.gogName ?? name, ids: Set(ids))
            }
            self.build(game: game, read: read, page: page, online: result)
            // The hidden note is the same knowledge (facts, not settings), so it is renewed too.
            if read.facts.end == .finished { GameNotes.shared.keep(read.facts, page: GameNote.needsPage(read.facts) ? page : nil, for: game) }
            self.phase = .done
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        phase = .cancelled
    }

    func reset() {
        task?.cancel()
        phase = .ready
    }

    func apply(to game: inout Game) {
        for suggestion in suggestions where suggestion.checked { suggestion.apply(&game) }
        if let graphicsChoice { game.driver = graphicsChoice }
    }

    // MARK: The five answers

    private static let wiki = "PCGamingWiki"
    private static let graphicsTitle = "Graphics: "

    private static func names(_ apis: [GraphicsAPI]) -> String {
        apis.map(\.rawValue).joined(separator: ", ")
    }

    /// Yes, no or not known. "Not found" is never a "no", and the game's files come before the website.
    static func answers(_ facts: GameFacts, local: LocalAnalysis?, page: WikiPage?) -> [Answer] {
        let files = facts.programs.isEmpty ? "the game's files" : facts.programs.map(\.name).joined(separator: ", ")
        func notKnown(_ question: String) -> Answer { Answer(question: question, text: "Not known", source: "", known: false) }
        var result: [Answer] = []

        let bits = "32- or 64-bit"
        if let is64Bit = facts.is64Bit {
            result.append(Answer(question: bits, text: is64Bit ? "64-bit" : "32-bit", source: files))
        } else if !facts.programs.isEmpty {
            let each = facts.programs.map { "\($0.name) is \($0.is64Bit ? "64-bit" : "32-bit")" }.joined(separator: ", ")
            result.append(Answer(question: bits, text: "Its programs differ: \(each)", source: "the game's files", known: false))
        } else if let is64Bit = local?.xbox?.is64Bit {
            result.append(Answer(question: bits, text: is64Bit ? "64-bit" : "32-bit", source: "the store's settings file"))
        } else if let is64Bit = page?.is64Bit {
            result.append(Answer(question: bits, text: is64Bit ? "64-bit" : "32-bit", source: wiki))
        } else {
            result.append(notKnown(bits))
        }

        let direct3D: Set<GraphicsAPI> = [.d3d12, .d3d11, .d3d10, .d3d9, .d3d8]
        for (question, wanted) in [("DirectX", direct3D), ("OpenGL or Vulkan", Set([.openGL, .vulkan]))] {
            let sure = facts.allAPIs.filter(wanted.contains)
            let hints = facts.hints.filter(wanted.contains)
            let libraries = facts.programs.isEmpty ? (local?.dllAPIs ?? []).filter(wanted.contains) : []
            let listed = (page?.apis ?? []).filter(wanted.contains)
            if !sure.isEmpty {
                result.append(Answer(question: question, text: names(sure), source: files))
            } else if !libraries.isEmpty {
                result.append(Answer(question: question, text: names(libraries), source: "DLLs in the game's folder"))
            } else if !listed.isEmpty {
                result.append(Answer(question: question, text: names(listed), source: wiki))
            } else if !hints.isEmpty {
                result.append(Answer(question: question, text: "Maybe \(names(hints))", source: "named in \(files)", known: false))
            } else if !facts.programs.isEmpty {
                // A program can load these while it runs.
                result.append(Answer(question: question, text: "Not found", source: files, known: false))
            } else {
                result.append(notKnown(question))
            }
        }

        let protection = "Protection"
        var said: String?
        if page?.denuvo == .listed { said = "\(wiki) lists Denuvo; it can be about another store or version." }
        if page?.denuvo == .removed { said = "\(wiki) says that Denuvo was removed." }
        if facts.protectedCode || facts.vmProtect {
            let kind = facts.vmProtect ? "Protected code found, with a sign of VMProtect" : "Protected code found, kind not known"
            result.append(Answer(question: protection, text: ([kind + "."] + [said].compactMap { $0 }).joined(separator: " "), source: files))
        } else if let said {
            result.append(Answer(question: protection, text: said, source: wiki, known: false))
        } else if !facts.programs.isEmpty {
            result.append(Answer(question: protection, text: "Not found. That doesn't rule it out.", source: files, known: false))
        } else {
            result.append(notKnown(protection))
        }

        let dlss = "DLSS"
        let place = facts.dlssFiles.first { $0.lowercased().hasSuffix("nvngx_dlss.dll") } ?? ""
        let extras = [facts.frameGeneration ? "Frame Generation" : nil, facts.rayReconstruction ? "Ray Reconstruction" : nil]
            .compactMap { $0 }
        switch facts.dlss {
        case .found:
            result.append(Answer(question: dlss, text: "The game has its files" + (extras.isEmpty ? "." : ", also for \(extras.joined(separator: " and "))."),
                                 source: place))
        case .clues:
            result.append(Answer(question: dlss, text: "DLSS files found, but not the main one.",
                                 source: facts.dlssFiles.prefix(3).joined(separator: ", "), known: false))
        case .notFound:
            result.append(Answer(question: dlss, text: "Not found", source: "the game's folder", known: false))
        case .notKnown:
            result.append(notKnown(dlss))
        }
        return result
    }

    // MARK: Findings and suggestions

    private func build(game: Game, read: Read, page: WikiPage?, online: PCGamingWiki.Result?) {
        let facts = read.facts
        let local = read.local
        answers = Self.answers(facts, local: local, page: page)
        var findings: [Finding] = []
        var suggestions: [Suggestion] = []
        let launcher = StoreLaunchers.launcher(of: game)

        switch facts.end {
        case .finished, .cancelled: break
        case .partial:
            findings.append(Finding(text: "Some checks took too long or reached their limit. What wasn't found by then is not known.", warning: true))
        case .diskBusy:
            findings.append(Finding(text: "The game's disk doesn't answer. Nothing could be read from it.", warning: true))
        case .missing:
            findings.append(Finding(text: "The game's folder or program isn't there. If it is on an external drive, connect it.", warning: true))
        }
        incomplete = [.partial, .diskBusy, .missing].contains(facts.end)
        switch online {
        case .tooLong: findings.append(Finding(text: "PCGamingWiki took too long.", warning: true)); incomplete = true
        case .failed: findings.append(Finding(text: "PCGamingWiki could not be reached.", warning: true)); incomplete = true
        case .pages, nil: break
        }

        // Which program is the game.
        if let launcher, game.startsByLauncherLink { findings.append(Finding(text: "\(launcher.name) starts this game.")) }
        let programs = facts.programs.map { Self.place($0, starter: facts.starter, folder: facts.folder) }
        if let starter = facts.starter, !programs.isEmpty {
            findings.append(Finding(text: "\(starter) only starts the game. \(Self.list(programs)) \(programs.count == 1 ? "is" : "are") the game: \(Self.reason(facts))."))
        } else if !programs.isEmpty, game.startsByLauncherLink || programs.count > 1 {
            findings.append(Finding(text: "The game's program\(programs.count == 1 ? "" : "s"): \(Self.list(programs)) (\(Self.reason(facts)))."))
        } else if let name = facts.unreadable {
            findings.append(local?.xbox?.encrypted == true
                ? Finding(text: "The Xbox store keeps this game's programs encrypted; they can only be read while the game runs. The answers come from its other files.")
                : Finding(text: "\(name) could not be read as a Windows program.", warning: true))
        } else if programs.isEmpty, facts.end == .finished || facts.end == .partial {
            findings.append(Finding(text: "The game's program wasn't found.", warning: true))
        }
        if !programs.isEmpty, GameNote.needsPage(facts) {
            findings.append(Finding(text: "The program doesn't say which graphics it uses: it is packed, or loads them while it runs."
                                    + (page?.apis.isEmpty == false ? " PCGamingWiki's answer is used." : "")))
        }

        // 32-bit: the 4 GB switch. Never from a starter or a launcher's program.
        if facts.is64Bit == false, facts.largeAddressAware == false {
            findings.append(Finding(text: "It can use at most 2 GB of memory (not large address aware). Big mods may run out of memory."))
            if !game.largeAddressAware {
                suggestions.append(Suggestion(title: "Allow 4 GB of memory", reason: "Helps 32-bit games that run out of memory; the game's files are not changed.",
                                              checked: false) { $0.largeAddressAware = true })
            }
        } else if facts.programs.isEmpty, local?.xbox?.is64Bit == false {
            // The 2 GB flag is in the encrypted .exe: say so, and offer the switch unticked.
            findings.append(Finding(text: "Whether it is limited to 2 GB of memory can't be read: that is in the encrypted .exe."))
            if !game.largeAddressAware {
                suggestions.append(Suggestion(title: "Allow 4 GB of memory",
                                              reason: "Only if the game runs out of memory; harmless if it can already use 4 GB. The game's files are not changed.",
                                              checked: false) { $0.largeAddressAware = true })
            }
        }
        if local?.info?.imports.contains("mscoree.dll") == true {
            findings.append(Finding(text: "It is a .NET program. MGT Launcher starts it with Wine Mono, Wine's own .NET; a few .NET programs need Microsoft's .NET Framework instead.", warning: true))
        }
        if let engine = local?.engine { findings.append(Finding(text: "Engine: \(engine.title).")) }
        for name in Set(facts.antiCheat + (local?.antiCheat ?? [])).sorted() {
            findings.append(Finding(text: "\(name) anti-cheat: online play usually doesn't work under Wine.", warning: true))
        }

        addProfile(game: game, facts: facts, findings: &findings, suggestions: &suggestions)
        addDLSS(game: game, facts: facts, suggestions: &suggestions)

        // What another program or a store needs; none of it fits a launcher's game, which its launcher starts.
        if launcher == nil {
            if let starter = facts.starter, facts.programs.count == 1, let program = facts.programs.first {
                suggestions.append(Suggestion(title: "Start \(Self.place(program, starter: starter, folder: facts.folder)) instead",
                                              reason: "Some games need \(starter) first, so it stays unless you change it.",
                                              checked: false) { $0.exePath = program.path })
            }
            if let local { addStores(game: game, local: local, findings: &findings, suggestions: &suggestions) }
        }
        addArguments(game: game, engine: local?.engine, page: page, launcher: launcher, findings: &findings, suggestions: &suggestions)

        if let page {
            source = (page.title, page.url)
            if !page.confirmed { findings.append(Finding(text: "PCGamingWiki page found by name: “\(page.title)”. Check it is the same game.")) }
            if !page.graphics.isEmpty { findings.append(Finding(text: "PCGamingWiki lists: \(page.graphics.joined(separator: ", ")).")) }
        } else if case .pages = online {
            findings.append(Finding(text: "PCGamingWiki has no page that surely matches."))
        }

        addGraphics(game: game, facts: facts, local: local, page: page, findings: &findings)
        // A profile's graphics count more than what the files say: one suggestion, not two.
        if suggestions.contains(where: { $0.title.hasPrefix(Self.graphicsTitle) }) { (graphicsOptions, graphicsChoice) = ([], nil) }
        exeRead = !facts.programs.isEmpty
        self.findings = findings
        self.suggestions = suggestions
    }

    /// The program's name; with its place in the game's folder when the starter has the same name.
    private static func place(_ program: GameFacts.Program, starter: String?, folder: String?) -> String {
        guard program.name.caseInsensitiveCompare(starter ?? "") == .orderedSame, let folder,
              program.path.hasPrefix(folder + "/") else { return program.name }
        return String(program.path.dropFirst(folder.count + 1))
    }

    private static func list(_ names: [String]) -> String {
        Set(names).sorted().joined(separator: " and ")
    }

    private static func reason(_ facts: GameFacts) -> String {
        switch facts.programs.first?.reason {
        case .chosen: return "it was chosen"
        case .recorded: return "its launcher names it"
        case .profile: return "a game profile names it"
        case .unity: return "it has Unity's files"
        case .unreal: return "it is where Unreal keeps the game"
        case .launcherLibrary: return "it uses its launcher's library"
        case .namedByStarter: return "the starter names it"
        case .graphics, nil: return "it fits best by its files"
        }
    }

    private func addProfile(game: Game, facts: GameFacts, findings: inout [Finding], suggestions: inout [Suggestion]) {
        let library = GameLibrary.shared
        guard library.profile(for: game) == nil else { return }
        let match = library.match(game, near: facts.profiles)
        if case .several(let ids) = match {
            let names = ids.compactMap { library.bundledProfile(id: $0)?.name }
            findings.append(Finding(text: "More than one game profile fits: \(names.joined(separator: ", ")). None is suggested."))
        }
        guard let profile = match.anyID.flatMap(library.bundledProfile(id:)), profile.installer == nil else { return }
        let sure = match.sureID != nil
        findings.append(Finding(text: sure ? "MGT Launcher has a game profile for \(profile.name)."
                                           : "This may be \(profile.name), which has a game profile. Check it is the same game."))
        // Each setting by itself. One the user has changed is never ticked.
        let blank = Game()
        let defaults = profile.defaults
        let launchers = game.startsThrough != nil
        let why = "From the profile of \(profile.name)."
        let choice = profile.defaultDriver.choice
        if game.resolvedDriver != choice {
            suggestions.append(Suggestion(title: Self.graphicsTitle + DriverStore.shared.title(for: choice), reason: why,
                                          checked: sure && game.driver == .automatic) { $0.driver = choice })
        }
        if let pc = defaults.windowsPC, pc != game.windowsPC, let preset = WindowsPCStore.shared.pc(pc) {
            suggestions.append(Suggestion(title: "Windows PC: \(preset.name)", reason: why,
                                          checked: sure && GameNotes.hasNoCardChoice(game)) { game in
                game.windowsPC = pc
                game.windowsPCCustom = [:]
            })
        }
        if !launchers, !defaults.launchArguments.isEmpty, defaults.launchArguments != game.launchArguments {
            let arguments = defaults.launchArguments
            suggestions.append(Suggestion(title: "Arguments: \(arguments)", reason: why,
                                          checked: sure && game.launchArguments == blank.launchArguments) { $0.launchArguments = arguments })
        }
        for variable in profile.environment ?? [] {
            let (name, value) = (variable.name, variable.value)
            // Only plain values that go with these graphics; one with a place in it ("{gameFolder}") needs the profile.
            guard variable.whenDriver == nil || variable.whenDriver == choice.rawValue, variable.whenGameVersion == nil,
                  game.extraEnvironment[name] == nil, !value.contains("{"),
                  !(launchers && name.hasPrefix(GroupStore.prefix)),
                  !(name.hasPrefix(GroupStore.prefix) && !GroupLine(value).isOn) else { continue }   // a group the profile has off
            // A launcher's groups are for the launcher; its games start with the defaults.
            suggestions.append(Suggestion(title: "Variable: \(name)=\(value)", reason: why, checked: sure) { game in
                if game.extraEnvironment[name] == nil { game.extraEnvironment[name] = value }
            })
        }
    }

    private func addDLSS(game: Game, facts: GameFacts, suggestions: inout [Suggestion]) {
        guard !game.nvidiaDLSS, GameNotes.dlssFits(facts),
              game.resolvedDriver.countsAsMGTDXMT || game.resolvedDriver.isMullion || game.resolvedDriver.isD3DMetal else { return }
        // A card that DLSS cannot use, set by the game's variables or its profile, stays (a Windows PC's does not count).
        var withDLSS = game
        withDLSS.nvidiaDLSS = true
        if WindowsPCStore.shared.chosenCard(for: withDLSS, driver: game.resolvedDriver)?.isRTX == false { return }
        suggestions.append(Suggestion(title: "DLSS, with the NVIDIA DLSS PC",
                                      reason: "The game has DLSS's files. Whether it offers DLSS shows only in its own settings. Another graphics card can reset its graphics settings.",
                                      checked: GameLibrary.shared.profile(for: game) == nil && GameNotes.hasNoCardChoice(game)) { game in
            game.nvidiaDLSS = true
        })
    }

    private func addStores(game: Game, local: LocalAnalysis, findings: inout [Finding], suggestions: inout [Suggestion]) {
        if let id = local.gogID {
            findings.append(Finding(text: "GOG files: \(local.gogName ?? "game") (GOG id \(id))."))
            if game.gogID == nil {
                suggestions.append(Suggestion(title: "Link to GOG (id \(id))", reason: "Adds Check for Update and Verify and Repair Files when signed in to GOG.",
                                              checked: false) { game in
                    game.gogID = id
                    if game.source == .folder { game.source = .gog }
                })
            }
            if let name = local.gogName, name != game.name, game.name.isEmpty || game.name == Launcher.suggestedName(for: local.exe) {
                suggestions.append(Suggestion(title: "Name it “\(name)”", reason: "The name in the game's GOG files.", checked: true) { $0.name = name })
            }
        }
        if local.epic { findings.append(Finding(text: "Epic Games files (.egstore): installed by the Epic launcher or Heroic.")) }
        if local.amazon { findings.append(Finding(text: "Amazon Games files (fuel.json).")) }
        if local.steam {
            findings.append(Finding(text: "Steam files (steam_api): the game may need Steam running for Windows, which MGT Launcher doesn't provide.", warning: true))
        }
    }

    /// Engine defaults and PCGamingWiki's, unticked. A launcher decides its games' arguments: there they are only told.
    private func addArguments(game: Game, engine: GameEngine?, page: WikiPage?, launcher: Game?,
                              findings: inout [Finding], suggestions: inout [Suggestion]) {
        var known: [(title: String, tokens: String, reason: String)] = (engine?.arguments ?? []).map {
            ($0.title, $0.tokens, "\(engine?.title ?? "Engine") default; may not apply to this game.")
        }
        for argument in page?.arguments ?? [] where !known.contains(where: { $0.tokens == argument.token }) {
            known.append((argument.purpose, argument.token, "From PCGamingWiki; may not apply to your copy."))
        }
        if let launcher {
            if !known.isEmpty {
                findings.append(Finding(text: "Arguments it may know: \(known.map(\.tokens).joined(separator: ", ")). Set them in \(launcher.name)."))
            }
            return
        }
        for item in known where !game.launchArguments.contains(item.tokens) {
            suggestions.append(Suggestion(title: "\(item.title): \(item.tokens)", reason: item.reason, checked: false) { game in
                game.launchArguments = (game.launchArguments.trimmingCharacters(in: .whitespaces) + " " + item.tokens).trimmingCharacters(in: .whitespaces)
            })
        }
    }

    /// What Automatic uses, by the same code as Play, and what would fit better.
    private func addGraphics(game: Game, facts: GameFacts, local: LocalAnalysis?, page: WikiPage?, findings: inout [Finding]) {
        let name = game.name.isEmpty ? "This game" : game.name
        let now = Automatic.pick(for: game)
        let unclear = GameNote.needsPage(facts)
        let found = GameNote(facts: facts, page: unclear ? page : nil)
        if game.startsByLauncherLink || (unclear && game.startsThrough != nil && GameLibrary.shared.profile(for: game) == nil) {
            // The note this makes decides for these games. A note that isn't renewed leaves Automatic as it is.
            let next = facts.end == .finished ? Automatic.pick(name: name, note: found) ?? now : now
            findings.append(Finding(text: next.choice == now.choice ? "Graphics: Automatic uses \(now.title) for it."
                                                                    : "Graphics: Automatic used \(now.title) for it and now uses \(next.title)."))
            return
        }
        findings.append(Finding(text: "Graphics: Automatic uses \(now.title) for it."))
        guard GameLibrary.shared.profile(for: game) == nil else { return }
        if facts.programs.isEmpty {
            unreadableGraphics(game: game, local: local, page: page, findings: &findings)
        } else if facts.starter != nil || unclear, game.driver == .automatic, !found.apis.isEmpty,
                  let better = Automatic.pick(name: name, note: found), better.choice != now.choice, !better.mayNotRun {
            // Automatic goes by the starter, or by a program that says nothing; the game itself says something else.
            graphicsOptions = [GraphicsOption(choice: better.choice, reason: better.reason)]
            // Only from a page found by its name: offered, and picked when the present graphics are not expected to run it.
            graphicsChoice = !unclear || page?.confirmed == true || now.mayNotRun ? better.choice : nil
        }
    }

    /// The graphics group for a game whose .exe could not be read (an encrypted Xbox package, mostly).
    private func unreadableGraphics(game: Game, local: LocalAnalysis?, page: WikiPage?, findings: inout [Finding]) {
        let libraries = Set(local?.dllAPIs ?? [])
        let listed = Set(page?.apis ?? [])
        let both = libraries.union(listed)
        let is64Bit = local?.xbox?.is64Bit ?? page?.is64Bit
        // A 64-bit game that also has Direct3D 10-12: Automatic's DirectX 10-12 fits, nothing to offer.
        if !both.isDisjoint(with: [.d3d10, .d3d11, .d3d12]) && is64Bit != false { return }
        let drivers = DriverStore.shared
        var options: [GraphicsOption] = []
        if let api = [GraphicsAPI.d3d9, .d3d8].first(where: both.contains), GraphicsRuntime.hasMTLd3D {
            options.append(GraphicsOption(choice: .mtld3d, reason: "The game supports \(api.rawValue)."))
        }
        if both.contains(.openGL) && GraphicsRuntime.hasWineMetalGL {
            options.append(GraphicsOption(choice: .wineD3D, reason: options.isEmpty
                ? "The game supports OpenGL." : "The game also supports OpenGL; try it if \(DriverText.mtld3d) doesn't look right."))
        }
        guard let first = options.first else { return }
        if options.contains(where: { $0.choice == game.driver }) {
            findings.append(Finding(text: "Graphics: already \(drivers.title(for: game.driver))."))
            return
        }
        graphicsOptions = options
        // Picked for you when the game's own files say so or PCGamingWiki matched by id; a page found by name only
        // leaves Keep Automatic picked.
        let own = (first.choice == .mtld3d && !libraries.isDisjoint(with: [.d3d9, .d3d8])) || (first.choice == .wineD3D && libraries.contains(.openGL))
        graphicsChoice = own || page?.confirmed == true ? first.choice : nil
    }
}

// MARK: Local checks

struct LocalAnalysis: Sendable {
    var exe: URL
    var info: ExeInfo?
    var dllAPIs: [GraphicsAPI] = []
    var engine: GameEngine?
    var gogID: String?
    var gogName: String?
    var epic = false
    var amazon = false
    var steam = false
    var steamAppID: String?
    var antiCheat: [String] = []
    /// An Xbox store package (MicrosoftGame.config): its store id and processor, and whether its programs are encrypted
    /// on disk (the store decrypts them only while the game runs, so the .exe cannot be read).
    var xbox: XboxPackage?

    struct XboxPackage: Sendable {
        var storeID: String?
        /// From ProcessorArchitecture: x86 is 32-bit; nil when the config does not say.
        var is64Bit: Bool?
        var encrypted: Bool
    }

    /// Only the exe's folder and up to three folders above it (the game's top folder), never deeper than needed.
    nonisolated static func run(exe: URL, limit: LookLimit) -> LocalAnalysis {
        var result = LocalAnalysis(exe: exe, info: ExeInspector.parse(exe))
        let folder = exe.deletingLastPathComponent()
        let manager = FileManager.default
        let here = (try? manager.contentsOfDirectory(atPath: folder.path)) ?? []
        let lower = Set(here.map { $0.lowercased() })

        // Only for a program that can't be read: the DLLs beside it still say what it draws with.
        if result.info == nil {
            var libraries = maximumLibraries
            result.dllAPIs = apis(of: here.map { folder.appendingPathComponent($0) }, libraries: &libraries, limit: limit)
        }

        // The game's top folder: walk up while store files or the engine layout are not found, at most three levels.
        var top = folder
        var tops = [folder]
        for _ in 0..<3 {
            top = top.deletingLastPathComponent()
            tops.append(top)
        }
        for candidate in tops where !limit.isOver {
            let names = (try? manager.contentsOfDirectory(atPath: candidate.path)) ?? []
            if result.gogID == nil, let info = names.first(where: { $0.hasPrefix("goggame-") && $0.hasSuffix(".info") }),
               let data = try? Data(contentsOf: candidate.appendingPathComponent(info)),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result.gogID = (object["gameId"] as? String) ?? String(info.dropFirst(8).dropLast(5))
                result.gogName = object["name"] as? String
            }
            if names.contains(".egstore") { result.epic = true }
            if names.contains("fuel.json") { result.amazon = true }
            for (marker, name) in [("EasyAntiCheat", "Easy Anti-Cheat"), ("BattlEye", "BattlEye")] where names.contains(marker) && !result.antiCheat.contains(name) {
                result.antiCheat.append(name)
            }
            if result.engine == nil { result.engine = GameEngine.detect(names: Set(names.map { $0.lowercased() }), folder: candidate) }
        }
        if lower.contains("steam_api.dll") || lower.contains("steam_api64.dll") { result.steam = true }
        if let text = try? String(contentsOf: folder.appendingPathComponent("steam_appid.txt"), encoding: .utf8) {
            result.steamAppID = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if result.engine == nil { result.engine = GameEngine.detect(names: lower, folder: folder, exe: exe) }
        if !limit.isOver { xboxPackage(&result, tops: tops, limit: limit) }
        return result
    }

    /// The store id and processor from MicrosoftGame.config in the first of these folders that has one.
    nonisolated static func xboxConfig(tops: [URL]) -> (top: URL, config: XboxPackage)? {
        guard let top = tops.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("MicrosoftGame.config").path) }),
              let text = try? String(contentsOf: top.appendingPathComponent("MicrosoftGame.config"), encoding: .utf8) else { return nil }
        func value(_ pattern: String) -> String? {
            guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
            return text[range].split(separator: ">", maxSplits: 1).last?.split(separator: "<").first
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        let architecture = value(#"<ProcessorArchitecture>[^<]*<"#)?.lowercased()
        return (top, XboxPackage(storeID: value(#"<StoreId>[^<]*<"#), is64Bit: architecture.map { $0 != "x86" }, encrypted: false))
    }

    /// A 32-bit Xbox game whose .exe cannot be read (encrypted): its config says x86. Read once per path, so the game
    /// window never reads the disk while it draws.
    @MainActor static func isUnreadable32BitXbox(_ exe: URL) -> Bool {
        if let known = xbox32BitCache[exe.path] { return known }
        var tops = [exe.deletingLastPathComponent()]
        for _ in 0..<3 { tops.append(tops.last!.deletingLastPathComponent()) }
        let answer = ExeInspector.inspect(exe) == nil && xboxConfig(tops: tops)?.config.is64Bit == false
        xbox32BitCache[exe.path] = answer
        return answer
    }
    @MainActor private static var xbox32BitCache: [String: Bool] = [:]

    /// An Xbox package: MicrosoftGame.config in the exe's folder or above. Its programs are encrypted on disk, but the
    /// config and the DLLs are not: the DLLs in the package's subfolders (the game often sits in one, the .exe at the
    /// top is the store's starter) tell the graphics.
    private nonisolated static func xboxPackage(_ result: inout LocalAnalysis, tops: [URL], limit: LookLimit) {
        let manager = FileManager.default
        guard let (top, config) = xboxConfig(tops: tops) else { return }
        let header = (try? FileHandle(forReadingFrom: result.exe)).flatMap { handle -> Data? in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 2)
        }
        result.xbox = XboxPackage(storeID: config.storeID, is64Bit: config.is64Bit,
                                  encrypted: result.info == nil && header != nil && header != Data("MZ".utf8))
        guard result.info == nil else { return }
        var apis = result.dllAPIs
        let folders = ((try? manager.contentsOfDirectory(at: top, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        var libraries = maximumLibraries
        for folder in [top] + folders where libraries > 0 && !limit.isOver {
            let files = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).map { folder.appendingPathComponent($0) }
            for api in Self.apis(of: files, libraries: &libraries, limit: limit) where !apis.contains(api) { apis.append(api) }
        }
        result.dllAPIs = apis
    }

    private nonisolated static let maximumLibraries = 200

    /// The graphics these files' DLLs import, the app's and Windows' own names left out.
    private nonisolated static func apis(of files: [URL], libraries: inout Int, limit: LookLimit) -> [GraphicsAPI] {
        var found: [GraphicsAPI] = []
        for file in files where libraries > 0 && !limit.isOver {
            let name = file.lastPathComponent.lowercased()
            guard name.hasSuffix(".dll"), !name.hasPrefix("d3d") else { continue }
            libraries -= 1
            for api in ExeInspector.parse(file)?.graphicsAPIs ?? [] where !found.contains(api) { found.append(api) }
        }
        return found
    }
}

/// Engines told apart by their files, with the arguments each one is known to accept.
enum GameEngine: Sendable {
    case unity, unreal4, unreal3, source, gameMaker, rpgMaker, renPy, xna, dosBox, scummVM

    struct Preset: Sendable { var title: String; var tokens: String }

    var title: String {
        switch self {
        case .unity: return "Unity"
        case .unreal4: return "Unreal Engine 4/5"
        case .unreal3: return "Unreal Engine 3"
        case .source: return "Source"
        case .gameMaker: return "GameMaker"
        case .rpgMaker: return "RPG Maker"
        case .renPy: return "Ren'Py"
        case .xna: return "XNA / FNA"
        case .dosBox: return "DOSBox (a DOS game)"
        case .scummVM: return "ScummVM"
        }
    }

    var arguments: [Preset] {
        switch self {
        case .unity:
            return [Preset(title: "Window", tokens: "-screen-fullscreen 0"), Preset(title: "Borderless window", tokens: "-window-mode borderless"),
                    Preset(title: "Use Direct3D 11", tokens: "-force-d3d11"), Preset(title: "Use Vulkan", tokens: "-force-vulkan")]
        case .unreal4:
            return [Preset(title: "Window", tokens: "-windowed"), Preset(title: "Use Direct3D 11", tokens: "-dx11"),
                    Preset(title: "Use Direct3D 12", tokens: "-dx12"), Preset(title: "No splash screen", tokens: "-nosplash")]
        case .unreal3:
            return [Preset(title: "Window", tokens: "-windowed"), Preset(title: "Skip intro movies", tokens: "-nostartupmovies")]
        case .source:
            return [Preset(title: "Window", tokens: "-windowed"), Preset(title: "Skip intro movies", tokens: "-novid")]
        default:
            return []
        }
    }

    nonisolated static func detect(names: Set<String>, folder: URL, exe: URL? = nil) -> GameEngine? {
        if names.contains("unityplayer.dll") || names.contains("unitycrashhandler64.exe") || names.contains("unitycrashhandler32.exe") {
            return .unity
        }
        // Unreal 4/5 builds name their exe <Project>-Win64-Shipping.exe; Unreal 3 games have Binaries, Engine and <Name>Game.
        if let exe, exe.lastPathComponent.lowercased().hasSuffix("-shipping.exe") { return .unreal4 }
        if names.contains("binaries") && names.contains("engine") && names.contains(where: { $0.hasSuffix("game") && $0 != "game" }) {
            return .unreal3
        }
        if names.contains("engine") && names.contains(where: { $0 != "engine" && FileManager.default.fileExists(
            atPath: folder.appendingPathComponent($0).appendingPathComponent("Binaries/Win64").path) }) {
            return .unreal4
        }
        if names.contains("hl2.exe") || (names.contains("bin") && names.contains("platform")) { return .source }
        if names.contains("data.win") { return .gameMaker }
        if names.contains(where: { $0.hasPrefix("game.rgss") }) || names.contains("rgss104e.dll") || names.contains("nw.dll") && names.contains("www") { return .rpgMaker }
        if names.contains("renpy") { return .renPy }
        if names.contains("microsoft.xna.framework.dll") || names.contains("fna.dll") { return .xna }
        if names.contains("dosbox.exe") || names.contains("dosbox") { return .dosBox }
        if names.contains("scummvm.exe") { return .scummVM }
        return nil
    }
}

// MARK: Window

/// The Analyze sheet: what it checks with progress and Cancel, then the results with Apply These Settings / Cancel.
struct AnalyzeSheet: View {
    @Binding var game: Game
    @StateObject private var analysis: GameAnalysis
    @Environment(\.dismiss) private var dismiss

    /// `analysis`: one that has run already (the self test's pictures).
    init(game: Binding<Game>, analysis: GameAnalysis? = nil) {
        _game = game
        _analysis = StateObject(wrappedValue: analysis ?? GameAnalysis())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.ember)
                Text("Analyze \(game.name.isEmpty ? (game.exeURL?.lastPathComponent ?? "game") : game.name)")
                    .font(.headline).foregroundStyle(Theme.text)
            }
            switch analysis.phase {
            case .ready: start
            case .running: progress
            case .done: results
            case .cancelled: Text("Stopped. Nothing was changed.").foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            buttons
        }
        .padding(20)
        .frame(width: 560, height: 600)
        .background(Theme.background)
        .quietFocus()
    }

    private var start: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("MGT Launcher reads the game's files: 32- or 64-bit, DirectX, OpenGL or Vulkan, protection and DLSS. When you chose only the game's launcher, it looks for the game itself. It takes a few seconds at most, and no setting is changed until you apply it.")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Look up the game on PCGamingWiki (internet)", isOn: $analysis.lookOnline)
                .toggleStyle(.checkbox).font(.system(size: 12))
            Text("At the same time, for what the files don't say. Only the game's name is sent; its ids are compared on this Mac.")
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(analysis.steps, id: \.self) { step in
                HStack(spacing: 8) {
                    if analysis.finished.contains(step) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.ready)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(step.rawValue).font(.system(size: 12)).foregroundStyle(Theme.text)
                }
            }
            if !analysis.answers.isEmpty { answers.padding(.top, 6) }
        }
    }

    /// The five answers, each with its source. Not known is grey.
    private var answers: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(analysis.answers) { answer in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(answer.question).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                        .frame(width: 120, alignment: .leading)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(answer.text).font(.system(size: 12, weight: answer.known ? .semibold : .regular))
                            .foregroundStyle(answer.known ? Theme.text : Theme.textSecondary)
                        if !answer.source.isEmpty {
                            Text("From \(answer.source)").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var results: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                answers
                Text("Found").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.textSecondary).padding(.top, 4)
                ForEach(analysis.findings) { finding in
                    Label(finding.text, systemImage: finding.warning ? "exclamationmark.triangle" : "info.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(finding.warning ? Theme.warning : Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let source = analysis.source {
                    Link("PCGamingWiki: \(source.title)", destination: source.url).font(.system(size: 12))
                }
                Text("Suggested settings").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.textSecondary).padding(.top, 4)
                if !analysis.hasSuggestions {
                    Text(analysis.exeRead ? "Nothing to change: the current settings fit what was found."
                                          : "Not enough was found to suggest settings.")
                        .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                }
                if !analysis.graphicsOptions.isEmpty { graphicsGroup }
                if !analysis.suggestions.isEmpty && !analysis.graphicsOptions.isEmpty {
                    Text("Other").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                }
                ForEach($analysis.suggestions) { $suggestion in
                    Toggle(isOn: $suggestion.checked) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.title).font(.system(size: 12)).foregroundStyle(Theme.text)
                            Text(suggestion.reason).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// One graphics choice, or Keep Automatic: a game runs on one graphics option at a time.
    private var graphicsGroup: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Graphics").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            ForEach(analysis.graphicsOptions) { option in
                radio(analysis.graphicsChoice == option.choice, DriverStore.shared.title(for: option.choice),
                      (option.id == analysis.graphicsOptions.first?.id ? "Recommended. " : "") + option.reason) {
                    analysis.graphicsChoice = option.choice
                }
            }
            radio(analysis.graphicsChoice == nil, game.driver == .automatic ? "Keep Automatic" : "Keep the current graphics",
                  game.driver == .automatic ? "Automatic uses \(DriverStore.shared.title(for: Automatic.pick(for: game).choice)) now."
                                            : "Now: \(DriverStore.shared.title(for: game.driver)).") {
                analysis.graphicsChoice = nil
            }
        }
    }

    private func radio(_ selected: Bool, _ title: String, _ reason: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Theme.ember : Theme.textSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 12)).foregroundStyle(Theme.text)
                    Text(reason).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var buttons: some View {
        HStack {
            Spacer()
            switch analysis.phase {
            case .ready:
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Analyze") { analysis.start(game) }.buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
            case .running:
                Button("Cancel") { analysis.cancel() }.keyboardShortcut(.cancelAction)
            case .done where !analysis.hasSuggestions:
                // Nothing to apply: no Apply button that only looks pressable.
                if analysis.incomplete { Button("Try Again") { analysis.start(game) }.buttonStyle(QuietButtonStyle()) }
                Button("Close") { dismiss() }.buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
            case .done:
                if analysis.incomplete { Button("Try Again") { analysis.start(game) }.buttonStyle(QuietButtonStyle()) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply These Settings") {
                    analysis.apply(to: &game)
                    dismiss()
                }
                .buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
                .disabled(!analysis.hasChanges)
            case .cancelled:
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
    }
}
