import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: Add Game (.exe)

/// What the game window knows beside the game itself while that game is being added.
@MainActor
struct AddingGame {
    /// The draft's own id. Its cover and Test Run settings are kept under it until Add, also when the draft is a game
    /// that was in the library before and has that game's id.
    let id: String
    /// The game as the app filled it in: what differs from it is the user's.
    var base: Game
    /// The .exe the window begins with (snapshots).
    var startExe: String?
    /// The profile the chosen program fits; nil while it is looked for.
    var match: ProfileMatcher.Answer? = ProfileMatcher.Answer.none
    /// The game that was taken off the library before and whose settings are filled in.
    var filledFrom: String?
    /// The user set DLSS here, on or off.
    var dlssChosen = false
    /// What its files say when no profile surely fits (GameNotes.summary).
    var found: String?
    /// DLSS is on because its files have it.
    var dlssFound = false
    var matching: Task<Void, Never>?
    var coverTask: Task<Void, Never>?
    var analyzing = false
    var targeted = false
    var added = false

    init(id: String, exe: String?) {
        self.id = id
        startExe = exe
        base = Game(id: id)
        base.driver = NewGameGraphics.choice
    }

    /// The game for a chosen .exe with no profile.
    func plainGame(_ exe: URL) -> Game {
        var game = Game(id: id)
        game.driver = NewGameGraphics.choice
        game.exePath = exe.path
        game.name = Launcher.suggestedName(for: exe)
        game.gogID = Launcher.gogInfo(near: exe)?.id
        return game
    }
}

/// The game window while it adds a game: its folder or .exe and what was found for it on top, Cancel, Test Run and Add below.
/// Nothing is written to the library before Add; the files stay where they are.
extension GameWindow {
    // MARK: What is shown

    /// The library already has a game with this .exe: there is nothing to add.
    private var alreadyAdded: Game? {
        guard adding?.filledFrom == nil, !draft.exePath.isEmpty, let game = library.game(forExe: draft.exePath),
              library.isChecked(game.id) else { return nil }
        return game
    }

    /// Name, graphics and the rest come with the .exe.
    var showsSettings: Bool { !draft.exePath.isEmpty && alreadyAdded == nil }

    private var hasExe: Bool { draft.exeURL != nil && draft.isInstalled && alreadyAdded == nil }

    /// A profile that may fit: the user is asked.
    private var offeredProfile: BundledProfile? {
        guard let adding, adding.filledFrom == nil, draft.basedOn == nil, draft.notLinked != true,
              let profile = adding.match?.anyID.flatMap(library.bundledProfile(id:)), profile.installer == nil else { return nil }
        return profile
    }

    /// Several fit equally well ("Metro 2033 Redux, Metro: Last Light Redux").
    private var severalNames: String? {
        guard let adding, adding.filledFrom == nil, draft.basedOn == nil, draft.notLinked != true,
              case .several(let ids) = adding.match else { return nil }
        return ids.compactMap { library.bundledProfile(id: $0)?.name }.joined(separator: " or ")
    }

    @ViewBuilder func addingTop(_ adding: AddingGame) -> some View {
        VStack(spacing: 10) {
            if draft.exePath.isEmpty {
                dropArea(adding)
            } else {
                exeRow(adding)
                if let game = alreadyAdded {
                    notice("checkmark.circle", "This .exe is already in your library as \(game.name).") {
                        Button("Open \(game.name)") {
                            GameWindows.open(game.id, with: openWindow)
                            dismiss()
                        }
                        .buttonStyle(QuietButtonStyle())
                    }
                } else if adding.filledFrom != nil {
                    notice("clock.arrow.circlepath", "This game was in your library before: its settings are filled in below.") {
                        Button("Start Fresh") { startFresh() }.buttonStyle(QuietButtonStyle()).disabled(running)
                            .help("Adds it as a new game, without the settings from before")
                    }
                } else if let profile = draft.basedOn.flatMap(library.bundledProfile(id:)) {
                    notice("checkmark.circle", "The profile of \(profile.name) is used: its settings are filled in below.") { EmptyView() }
                } else if let profile = offeredProfile {
                    notice("questionmark.circle", "Is this \(profile.name)? It has a profile.") {
                        Button("Use Its Profile") { useProfile(profile.id) }.buttonStyle(QuietButtonStyle()).disabled(running)
                            .help("Fills in the settings that are known to work for \(profile.name)")
                    }
                } else if let names = severalNames {
                    notice("questionmark.circle", "This may be \(names). Select its profile below.") { EmptyView() }
                }
            }
        }
        .padding([.horizontal, .top], GameWindowGrid.margin)
        .padding(.bottom, draft.exePath.isEmpty ? GameWindowGrid.margin : 0)
        .sheet(isPresented: Binding(get: { self.adding?.analyzing == true }, set: { self.adding?.analyzing = $0 })) {
            AnalyzeSheet(game: $draft).quietFocus()
        }
    }

    private func notice<Action: View>(_ symbol: String, _ text: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(Theme.ember)
            Text(text).font(.system(size: 12)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            action()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surfaceRaised))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.stroke))
    }

    /// Before an .exe is chosen: only the place for it.
    private func dropArea(_ adding: AddingGame) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "doc.badge.plus").font(.system(size: 28)).foregroundStyle(Theme.textSecondary)
            Text("Drop the game's folder or its .exe here").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
            Text("MGT Launcher uses the files where they are; nothing is copied or moved.")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            Button("Choose…", action: chooseExecutable).buttonStyle(QuietButtonStyle()).padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(exeDrop(adding))
    }

    private func exeRow(_ adding: AddingGame) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc").foregroundStyle(Theme.textSecondary)
            Text(draft.exePath).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.text)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(draft.exePath)
            if let facts = exeFacts {
                Text(facts).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize()
            }
            Button("Analyze…") { self.adding?.analyzing = true }
                .buttonStyle(QuietButtonStyle())
                .disabled(!hasExe || running)
                .help("Checks the .exe and its folder and suggests settings")
            Button("Choose…", action: chooseExecutable).buttonStyle(QuietButtonStyle()).disabled(running)
        }
        .padding(10)
        .modifier(exeDrop(adding))
    }

    /// "64-bit · Direct3D 12", as far as the .exe itself says it.
    private var exeFacts: String? {
        guard let info = draft.exeURL.flatMap(ExeInspector.inspect) else { return nil }
        return [info.is64Bit ? "64-bit" : "32-bit", info.graphicsAPI?.rawValue].compactMap { $0 }.joined(separator: " · ")
    }

    private func exeDrop(_ adding: AddingGame) -> ExeDrop {
        ExeDrop(targeted: Binding(get: { self.adding?.targeted == true }, set: { self.adding?.targeted = $0 }), enabled: !running, use: take)
    }

    func addingBar(_ adding: AddingGame) -> some View {
        HStack(spacing: 10) {
            if adding.match == nil {
                ProgressView().controlSize(.small)
                Text("Looking for the game…").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                Button("Skip") { skipMatch() }.buttonStyle(QuietButtonStyle(small: true))
                    .help("Goes on without looking for its profile")
            } else if showsSettings {
                Text("Not in your library yet").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button("Cancel") { dismiss() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction).disabled(running)
            if starting {
                StartingControl(game: draft)
            } else if running {
                Button { launcher.stop(draft) } label: { Label("Stop", systemImage: "stop.fill") }.buttonStyle(QuietButtonStyle())
            } else if showsSettings {
                TestRunButton(game: testRunGame, enabled: hasExe && !engine.isBusy && adding.match != nil, settingsEnabled: hasExe, run: testRun)
            }
            Button("Add", action: add).buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
                .disabled(!hasExe || running || adding.match == nil)
        }
        .padding(.horizontal, GameWindowGrid.margin)
        .padding(.vertical, 12)
        .background(Theme.surfaceRaised)
        .overlay(alignment: .top) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }

    // MARK: Cover

    /// Whose cover the cover buttons set. A game being added keeps it under the draft's own id until Add, so Cancel
    /// never touches the cover of a game from before; `basedOn` names its profile for the search.
    var coverGame: Game {
        guard let adding, draft.id != adding.id else { return draft }
        var game = draft
        game.id = adding.id
        game.basedOn = draft.basedOn ?? draft.id
        return game
    }

    /// Covers are saved into the library's game at once, but not for a game being added.
    var coverLibrary: GameLibrary? { adding == nil ? library : nil }

    var coverBinding: Binding<Game> {
        Binding { coverGame } set: { game in
            draft.coverFile = game.coverFile
            draft.ownCover = game.ownCover
        }
    }

    // MARK: Choosing the .exe

    func startAdding() {
        guard let exe = adding?.startExe else { return }
        adding?.startExe = nil
        take(URL(fileURLWithPath: exe))
    }

    private func chooseExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose a Windows game's folder or its .exe."
        if let exe = UTType(filenameExtension: "exe") { panel.allowedContentTypes = [exe] }
        if let folder = draft.exeURL?.deletingLastPathComponent() { panel.directoryURL = folder }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        take(url)
    }

    /// An .exe, or a game's folder: its program is looked for, and asked for when it isn't clear.
    private func take(_ url: URL) {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return use(url) }
        adding?.matching?.cancel()
        adding?.match = nil
        adding?.matching = Task {
            let found = await GameFolderLook.look(url)
            guard !Task.isCancelled, adding != nil else { return }
            adding?.match = ProfileMatcher.Answer.none
            if let program = found.program { return use(program) }
            let panel = NSOpenPanel()
            panel.prompt = "Choose"
            panel.message = found.choices.isEmpty ? "MGT Launcher found no game in this folder. Choose its .exe."
                : "More than one program could be the game: \(found.choices.prefix(4).map(\.lastPathComponent).joined(separator: ", ")). Choose one."
            panel.directoryURL = found.choices.first?.deletingLastPathComponent() ?? url
            if let exe = UTType(filenameExtension: "exe") { panel.allowedContentTypes = [exe] }
            guard panel.runModal() == .OK, let program = panel.url else { return }
            use(program)
        }
    }

    /// Another .exe: a new name, cover and profile; the settings the user changed stay.
    private func use(_ url: URL) {
        guard var state = adding, url.path != draft.exePath else { return }
        state.matching?.cancel()
        state.coverTask?.cancel()
        covers.discard(state.id)
        coverNote = nil
        let plain = state.plainGame(url)
        draft = GameLibrary.carry(from: filledIn(state), to: draft, onto: plain, except: leftBehind.union(["name"]))
        state.base = plain
        state.filledFrom = nil
        state.match = ProfileMatcher.Answer.none
        adding = state
        if let known = library.game(forExe: url.path) {
            // In the library: its own window has its settings. Taken off it before: they are used again.
            if !library.isChecked(known.id) { fillIn(from: known.id) }
            return
        }
        lookUpCover()
        findMatch()
    }

    /// Which profile it fits, also by the game near an added launcher: at most 2 seconds, and Skip ends it.
    private func findMatch() {
        adding?.match = nil
        adding?.found = nil
        adding?.dlssFound = false
        let game = draft
        adding?.matching = Task {
            let found = await GameLibrary.shared.findMatch(game)
            guard !Task.isCancelled, draft.exePath == game.exePath else { return }
            take(found)
            if library.profile(for: draft) == nil { await lookAtFiles() }
        }
    }

    /// Without a profile: what its files say, and DLSS on when they have it (as GameNotes does after Add, for a look that
    /// isn't done by then). Add doesn't wait for it.
    private func lookAtFiles() async {
        let game = draft
        let facts = await GameAnalyzer.look(GameLookup.make(for: game))
        guard !Task.isCancelled, let state = adding, draft.exePath == game.exePath, library.profile(for: draft) == nil else { return }
        adding?.found = GameNotes.summary(GameNote(facts: facts))
        guard !state.dlssChosen, GameNotes.startsWithDLSS(draft, facts) else { return }
        // The app's choice, not the user's: a profile that is selected later brings its own.
        draft.nvidiaDLSS = true
        draft.profileValues = ProfileValues(nvidiaDLSS: true)
        adding?.base.nvidiaDLSS = true
        adding?.base.profileValues = draft.profileValues
        adding?.dlssFound = true
    }

    private func skipMatch() {
        adding?.matching?.cancel()
        // What the names alone say needs no disk.
        take(library.match(draft))
    }

    /// A profile that surely fits is used at once; one that may fit is offered.
    private func take(_ found: ProfileMatcher.Answer) {
        adding?.match = found
        // (A profile the user chose meanwhile, or none, stays.)
        if let id = found.sureID, draft.basedOn == nil, draft.notLinked != true { useProfile(id) }
    }

    // MARK: A profile's settings

    /// Links the game to a profile that is its own; the user's changes stay. It gets the profile's name.
    private func useProfile(_ id: String) {
        guard var state = adding, let exe = draft.exeURL, let profile = library.bundledProfile(id: id), profile.installer == nil else { return }
        var game = state.base
        game.name = profile.name
        game.driver = .automatic
        game.source = Launcher.source(of: exe, profile: profile)
        (game.coverFile, game.ownCover) = (draft.coverFile, draft.ownCover)
        library.link(id, to: &game)
        draft = GameLibrary.carry(from: filledIn(state), to: draft, onto: game)
        state.base = game
        adding = state
        // The profile names the game for the search.
        if !covers.hasCover(coverGame) {
            state.coverTask?.cancel()
            lookUpCover()
        }
    }

    /// The game as the app filled it in, with what a profile the user selected by hand set: that is no change of the user's.
    private func filledIn(_ state: AddingGame) -> Game {
        var game = state.base
        game.take(draft.profileValues ?? ProfileValues(), from: game.profileValues ?? ProfileValues())
        return game
    }

    /// The settings of a game taken off the library before, with the user's changes over them.
    private func fillIn(from id: String) {
        guard var state = adding, let exe = draft.exeURL, var game = library.game(id) else { return }
        game.exePath = exe.path
        if let profile = library.profile(for: game) { game.source = Launcher.source(of: exe, profile: profile) }
        if game.gogID == nil { game.gogID = draft.gogID }
        // Uninstall moves the install folder to the Trash: it must never be another copy's.
        if let folder = game.installFolder, !exe.path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/") { game.installFolder = nil }
        if covers.hasCover(game) {
            state.coverTask?.cancel()
        } else {
            game.coverFile = draft.coverFile
            game.ownCover = draft.ownCover
        }
        draft = GameLibrary.carry(from: state.base, to: draft, onto: game)
        state.base = game
        state.filledFrom = id
        adding = state
    }

    private func startFresh() {
        guard var state = adding, let exe = draft.exeURL else { return }
        var plain = state.plainGame(exe)
        // A cover found here goes along; the game from before keeps its own.
        if let cover = draft.coverFile, (cover as NSString).deletingPathExtension == state.id { plain.coverFile = cover }
        draft = GameLibrary.carry(from: state.base, to: draft, onto: plain, except: leftBehind)
        state.base = plain
        state.filledFrom = nil
        adding = state
        if !covers.hasCover(draft) { lookUpCover() }
        findMatch()
    }

    /// Settings that mean something only with the profile that is filled in now.
    private var leftBehind: Set<String> {
        guard let profile = library.profile(for: draft) else { return [] }
        var keys: Set<String> = ["renderer", "gameModOn", "optionalPartsOff", "profileVariablesOff", "profileOption"]
        if profile.extraDrivers?.contains(draft.driver.rawValue) == true { keys.insert("driver") }
        return keys
    }

    // MARK: Test Run, Add, the end

    /// Test Run's own settings are saved under a game's id at once: under the draft's until Add.
    private var testRunGame: Game {
        var game = draft
        if let adding { game.id = adding.id }
        return game
    }

    /// Runs the chosen .exe with the settings shown; the window stays open and nothing is added.
    private func testRun() {
        if let profile = library.profile(for: draft) { engine.report("Test Run of \(draft.name): with the profile \(profile.name)") }
        launcher.play(draft, saved: false, run: TestRunChoice.load(for: testRunGame).options(for: testRunGame))
    }

    private func add() {
        guard let state = adding, hasExe else { return }
        state.matching?.cancel()
        state.coverTask?.cancel()
        let id = launcher.add(draft, draftID: state.id, dlssChosen: state.dlssChosen)
        adding?.added = true
        // A game from before has another id: the Test Run settings chosen here go with it.
        TestRunChoice.move(from: state.id, to: id)
        dismiss()
    }

    /// The window closes, by Add, Cancel or its red button. Not added: the cover found for it goes.
    func endAdding() {
        guard let state = adding else { return }
        state.matching?.cancel()
        state.coverTask?.cancel()
        if !state.added, library.game(state.id) == nil {
            covers.discard(state.id)
            TestRunChoice.move(from: state.id, to: nil)
        }
    }
}

/// The dashed box that takes an .exe or a folder dropped on it.
private struct ExeDrop: ViewModifier {
    @Binding var targeted: Bool
    var enabled: Bool
    var use: (URL) -> Void

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(targeted ? Theme.fillStrong : Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4])).foregroundStyle(targeted ? Theme.ember : Theme.fillStrong))
            .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                guard enabled, let provider = providers.first else { return false }
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.pathExtension.lowercased() == "exe"
                        || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return }
                    Task { @MainActor in use(url) }
                }
                return true
            }
    }
}

// MARK: Import from Heroic

struct HeroicWindow: View {
    @State private var candidates: [HeroicImport.Candidate] = []
    @State private var selected: Set<String> = []
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Games Heroic installed. MGT Launcher uses the files where they are; nothing is copied or moved.")
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Refresh") { load() }.buttonStyle(QuietButtonStyle())
            }
            .padding(14)
            if !HeroicImport.isInstalled {
                Spacer()
                Text("Heroic Games Launcher was not found on this Mac.").foregroundStyle(Theme.textSecondary).frame(maxWidth: .infinity)
                Spacer()
            } else {
                List(candidates) { candidate in
                    let existing = HeroicImport.existing(candidate)
                    HStack(spacing: 10) {
                        Toggle("", isOn: Binding(
                            get: { existing != nil || selected.contains(candidate.id) },
                            set: { if $0 { selected.insert(candidate.id) } else { selected.remove(candidate.id) } }
                        ))
                        .toggleStyle(.checkbox).labelsHidden()
                        .disabled(existing != nil)
                        StoreBadge(store: candidate.store)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(candidate.title).foregroundStyle(Theme.text)
                            Text(candidate.exe.path).font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        if existing != nil {
                            Text("Already added").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                        } else if !FileManager.default.fileExists(atPath: candidate.exe.path) {
                            Text("Files not found").font(.system(size: 11)).foregroundStyle(Theme.warning)
                        }
                    }
                    .opacity(existing != nil ? 0.5 : 1)
                }
                .scrollContentBackground(.hidden)
                HStack {
                    if let message { Text(message).font(.system(size: 11)).foregroundStyle(Theme.textSecondary) }
                    Spacer()
                    Button("Import \(selected.count) Game\(selected.count == 1 ? "" : "s")") {
                        let chosen = candidates.filter { selected.contains($0.id) }
                        let count = HeroicImport.importGames(chosen)
                        message = "Imported \(count) game\(count == 1 ? "" : "s")."
                        selected.removeAll()
                    }
                    .buttonStyle(EmberButtonStyle())
                    .disabled(selected.isEmpty)
                }
                .padding(14)
            }
        }
        .background(Theme.background)
        .frame(minWidth: 640, minHeight: 420)
        .onAppear(perform: load)
    }

    private func load() {
        candidates = HeroicImport.candidates()
    }
}
