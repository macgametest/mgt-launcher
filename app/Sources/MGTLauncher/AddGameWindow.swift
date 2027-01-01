import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: Add Game (.exe)

/// What the game window knows beside the game itself while that game is being added.
@MainActor
struct AddingGame {
    /// The draft's own id. Its cover and Test Run settings are kept under it until Add, also when a profile's settings
    /// are filled in and the draft has that profile's id.
    let id: String
    /// The game as the app filled it in: what differs from it is the user's.
    var base: Game
    /// The .exe the window begins with (snapshots).
    var startExe: String?
    /// The profile the chosen program fits; nil while it is looked for.
    var match: ProfileMatcher.Answer? = ProfileMatcher.Answer.none
    /// Whose settings are filled in: a profile's id, or a game's that was taken off the library before.
    var filledFrom: String?
    /// The user set DLSS here, on or off.
    var dlssChosen = false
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

/// The game window while it adds a game: the .exe and what was found for it on top, Cancel, Test Run and Add below.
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

    /// The matching profile, when its settings are not filled in.
    private var offeredProfile: BundledProfile? {
        guard let adding, adding.filledFrom == nil else { return nil }
        return adding.match?.anyID.flatMap(library.bundledProfile(id:))
    }

    /// The profile's game is in the library with another .exe: using it would point that game here, so the user is asked.
    private func isTaken(_ id: String) -> Bool {
        guard let game = library.game(id) else { return false }
        return library.isChecked(id) && !game.exePath.isEmpty && game.exePath != draft.exePath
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
                } else if let id = adding.filledFrom {
                    if let profile = library.bundledProfile(id: id) {
                        notice("checkmark.circle", "This is \(profile.name): its profile's settings are filled in below.") {
                            Button("Don't Use") { leaveProfile() }.buttonStyle(QuietButtonStyle()).disabled(running)
                                .help("Adds it as a game of its own, without the profile")
                        }
                    }
                } else if let profile = offeredProfile {
                    notice("questionmark.circle", offer(profile, sure: adding.match?.sureID != nil)) {
                        Button("Use Its Profile") { fillIn(from: profile.id) }.buttonStyle(QuietButtonStyle()).disabled(running)
                            .help("Fills in the settings that are known to work for \(profile.name)")
                    }
                }
            }
        }
        .padding([.horizontal, .top], GameWindowGrid.margin)
        .padding(.bottom, draft.exePath.isEmpty ? GameWindowGrid.margin : 0)
        .sheet(isPresented: Binding(get: { self.adding?.analyzing == true }, set: { self.adding?.analyzing = $0 })) {
            AnalyzeSheet(game: $draft).quietFocus()
        }
    }

    private func offer(_ profile: BundledProfile, sure: Bool) -> String {
        if isTaken(profile.id) {
            return "\(profile.name) is already in your library with another .exe. Using its profile makes that game start this .exe."
        }
        return sure ? "This is \(profile.name), which has a profile." : "This may be \(profile.name), which has a profile."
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
            Text("Drop the game's .exe here").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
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
        ExeDrop(targeted: Binding(get: { self.adding?.targeted == true }, set: { self.adding?.targeted = $0 }), enabled: !running, use: use)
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
    /// never touches the cover of a profile's game; `basedOn` names the profile for the search.
    var coverGame: Game {
        guard let adding, draft.id != adding.id else { return draft }
        var game = draft
        game.id = adding.id
        game.basedOn = draft.id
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
        use(URL(fileURLWithPath: exe))
    }

    private func chooseExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        panel.message = "Choose a Windows game's .exe."
        if let exe = UTType(filenameExtension: "exe") { panel.allowedContentTypes = [exe] }
        if let folder = draft.exeURL?.deletingLastPathComponent() { panel.directoryURL = folder }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        use(url)
    }

    /// Another .exe: a new name, cover and profile; the settings the user changed stay.
    private func use(_ url: URL) {
        guard var state = adding, url.path != draft.exePath else { return }
        state.matching?.cancel()
        state.coverTask?.cancel()
        covers.discard(state.id)
        coverNote = nil
        let plain = state.plainGame(url)
        draft = GameLibrary.carry(from: state.base, to: draft, onto: plain, except: leftBehind(state).union(["name"]))
        state.base = plain
        state.filledFrom = nil
        state.match = ProfileMatcher.Answer.none
        adding = state
        if let known = library.game(forExe: url.path) {
            // In the library: its own window has its settings. Taken off it before: they are used again.
            if !library.isChecked(known.id) {
                if library.isBundled(known.id) { adding?.match = .sure(known.id) }
                fillIn(from: known.id)
            }
            return
        }
        lookUpCover()
        findMatch()
    }

    /// Which profile it fits, also by the game near an added launcher: at most 2 seconds, and Skip ends it.
    private func findMatch() {
        adding?.match = nil
        let game = draft
        adding?.matching = Task {
            let found = await GameLibrary.shared.findMatch(game)
            guard !Task.isCancelled, draft.exePath == game.exePath else { return }
            take(found)
        }
    }

    private func skipMatch() {
        adding?.matching?.cancel()
        // What the names alone say needs no disk.
        take(library.match(draft))
    }

    /// A profile that surely fits is used at once; one that may fit, or whose game is in the library, is offered.
    private func take(_ found: ProfileMatcher.Answer) {
        adding?.match = found
        if let id = found.sureID, !isTaken(id) { fillIn(from: id) }
    }

    // MARK: A profile's settings

    /// The settings of a profile's game (or of one taken off the library before), with the user's changes over them.
    private func fillIn(from id: String) {
        guard var state = adding, let exe = draft.exeURL, var game = library.game(id) else { return }
        game.exePath = exe.path
        if let profile = library.bundledProfile(id: id) { game.source = Launcher.source(of: exe, profile: profile) }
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

    private func leaveProfile() {
        guard var state = adding, let exe = draft.exeURL else { return }
        var plain = state.plainGame(exe)
        // A cover found here goes along; the profile's game keeps its own.
        if let cover = draft.coverFile, (cover as NSString).deletingPathExtension == state.id { plain.coverFile = cover }
        draft = GameLibrary.carry(from: state.base, to: draft, onto: plain, except: leftBehind(state))
        state.base = plain
        state.filledFrom = nil
        adding = state
        if !covers.hasCover(draft) { lookUpCover() }
    }

    /// Settings that mean something only with the profile that is filled in now.
    private func leftBehind(_ state: AddingGame) -> Set<String> {
        guard let profile = state.filledFrom.flatMap(library.bundledProfile(id:)) else { return [] }
        var keys: Set<String> = ["renderer", "gameModOn", "optionalPartsOff", "profileVariablesOff"]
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
        if let id = adding?.filledFrom { engine.report("Test Run of \(draft.name): with the settings of \(id)") }
        launcher.play(draft, saved: false, run: TestRunChoice.load(for: testRunGame).options(for: testRunGame))
    }

    private func add() {
        guard let state = adding, hasExe else { return }
        state.matching?.cancel()
        state.coverTask?.cancel()
        let id = launcher.add(draft, draftID: state.id, offered: offeredProfile != nil, dlssChosen: state.dlssChosen)
        adding?.added = true
        // A profile's game has another id: the Test Run settings chosen here go with it.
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

/// The dashed box that takes an .exe dropped on it.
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
                    guard let url, url.pathExtension.lowercased() == "exe" else { return }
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
