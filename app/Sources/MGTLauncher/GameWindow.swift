import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The game window's fixed grid: its width never changes, so nothing moves or wraps. In points:
/// 24 margins on every side, the bottom bar included; a 224 left column; a 32 gap; a 616 right column. In the right
/// column every section title takes one 72 column, so the controls and summaries after it start on one line, and every
/// title row is 26 tall.
enum GameWindowGrid {
    static let width: CGFloat = 920
    /// The opening height, or the screen's usable height when that is less; the window is never shorter than minHeight.
    static let height: CGFloat = 720
    static let minHeight: CGFloat = 560
    static let margin: CGFloat = 24
    static let leftColumn: CGFloat = 224
    static let columnGap: CGFloat = 32
    static let titleColumn: CGFloat = 72
    static let titleGap: CGFloat = 8
    static let rowHeight: CGFloat = 26
    /// The Graphics menu: one width, so the switches after it never move; a longer name is shortened in the middle.
    static let graphicsMenu: CGFloat = 212
}

/// One window per game. The layout is the same for every game; `windowValue` is the game id. A game that is not in the
/// library yet is added in the same window (`adding`, AddGameWindow.swift): the .exe on top, Add in place of Save and
/// Play, and nothing is written before Add.
struct GameWindow: View {
    let windowValue: String

    @ObservedObject var library = GameLibrary.shared
    @ObservedObject var engine = Engine.shared
    @ObservedObject var covers = Covers.shared
    @ObservedObject private var lists = LibraryLists.shared
    @ObservedObject private var drivers = DriverStore.shared
    @ObservedObject private var stores = Stores.shared
    @ObservedObject private var displays = Displays.shared
    @Environment(\.dismiss) var dismiss
    @Environment(\.openWindow) var openWindow

    @State var draft: Game
    /// Set while the game is being added; nil for a game in the library.
    @State var adding: AddingGame?
    /// The driver the game was saved with when this window last read it: a driver saved elsewhere (the Graphics
    /// preparation window's switch) is taken in unless it was changed by hand here (finding 3).
    @State private var savedDriver: DriverChoice
    @State private var backingUp = false
    /// The .exe chosen with Browse… and the install folder found for it: saving keeps this folder, not the stored one
    /// (`keepAppState` takes the app's own fields from the stored record).
    @State private var browsedExe: String?
    @State private var browsedFolder: String?
    @State private var filesHover = false
    @State var coverNote: String?
    @State private var coverPickerOpen = false
    @State private var savesOpen = false
    @State private var advancedOpen = Self.snapshotAdvanced
    /// Debug builds: Save as Profile's sheet, and the results of this game's profile draft (by graphics id).
    @State private var savingProfile = false
    @State private var draftResults: [String: String] = [:]
    @AppStorage("moreDisplayOptionsOpen") private var displayOptionsOpen = false
    @AppStorage("graphicsSectionOpen") private var graphicsOpen = false
    @AppStorage("metalHUD") private var metalHUDEverywhere = false

    init(windowValue: String) {
        self.windowValue = windowValue
        let game = GameLibrary.shared.game(windowValue) ?? Game(id: windowValue)
        _draft = State(initialValue: game)
        _savedDriver = State(initialValue: game.driver)
        _adding = State(initialValue: nil)
    }

    /// The window that adds a game (GameWindows.openAdding): "<id>" or "<id>|<.exe to begin with>".
    init(adding value: String) {
        let parts = value.split(separator: "|", maxSplits: 1).map(String.init)
        let start = AddingGame(id: parts.first ?? UUID().uuidString, exe: parts.count > 1 ? parts[1] : nil)
        windowValue = GameWindows.addingID
        // What was filled in before (Run a Command's Add to Library) counts as the user's: it stays when the .exe is read.
        var draft = start.base
        GameWindows.filled[start.id]?(&draft)
        _draft = State(initialValue: draft)
        _savedDriver = State(initialValue: start.base.driver)
        _adding = State(initialValue: start)
    }

    /// The game as it is in the library; nil while it is being added, also with a profile's settings filled in.
    private var saved: Game? { adding == nil ? library.game(draft.id) : nil }
    private var profile: BundledProfile? { library.profile(for: draft) }
    private var isBundled: Bool { library.isBundled(draft.id) }
    @ObservedObject var launcher = Launcher.shared
    @ObservedObject private var sessions = LauncherSessions.shared
    var starting: Bool { launcher.isStarting(draft) && !launcher.isRunning(draft) }
    var running: Bool { launcher.isRunning(draft) || starting }
    private var install: InstallProgress? { stores.installs[draft.id] }

    /// The window holds changes Save, Done or Play would write. State the app keeps by itself (play time, backups,
    /// shader cache, install folder) is left out, as commit() takes it from the saved game.
    private var hasChanges: Bool {
        guard let saved else { return true }
        var compared = draft
        compared.name = compared.name.trimmingCharacters(in: .whitespacesAndNewlines)
        compared.lastPlayed = saved.lastPlayed
        compared.lastBackup = saved.lastBackup
        compared.keepAppState(from: saved)
        keepBrowsedFolder(&compared)
        return compared != saved
    }

    var body: some View {
        VStack(spacing: 0) {
            if let adding {
                addingTop(adding)
                if showsSettings { settings } else if !draft.exePath.isEmpty { Spacer(minLength: 0) }
                addingBar(adding)
            } else {
                settings
                bottomBar
            }
        }
        .frame(width: GameWindowGrid.width)
        .frame(minHeight: GameWindowGrid.minHeight, maxHeight: .infinity)
        // The red button and ⌘W ask before unsaved changes are lost (Save / Don't Save / Cancel).
        .background(GameWindows.Tag(id: windowValue))
        .background(CloseGuard(title: draft.name.isEmpty ? "this game" : draft.name, hasChanges: adding == nil && hasChanges, save: commit,
                               mayClose: adding == nil || !running))
        .quietFocus()
        .background(Theme.background)
        .navigationTitle(adding != nil ? "Add a Game" : draft.name.isEmpty ? "Game" : draft.name)
        .onAppear { if adding == nil { GameNotes.shared.checkIfMissing(draft) } else { startAdding() } }
        .onDisappear { endAdding() }
        .onChange(of: library.profiles) { _, _ in
            // Keep state that changed elsewhere (play time, cover, installs, backups).
            if let saved {
                draft.lastPlayed = saved.lastPlayed
                draft.lastBackup = saved.lastBackup
                draft.keepAppState(from: saved)
                keepBrowsedFolder(&draft)
                if saved.driver != savedDriver {
                    if draft.driver == savedDriver { draft.driver = saved.driver }
                    savedDriver = saved.driver
                }
                // Its profile changed while the window was open.
                if draft.basedOn == saved.basedOn, draft.driver == saved.driver, draft.profileOption == saved.profileOption,
                   let values = saved.profileValues, values != draft.profileValues {
                    if let old = draft.profileValues { draft.take(values, from: old) }
                    draft.profileValues = values
                }
                if draft.coverFile == nil { draft.coverFile = saved.coverFile }
                if !draft.isInstalled && saved.isInstalled {
                    draft.exePath = saved.exePath
                    draft.source = saved.source
                }
            }
        }
    }

    /// Everything below the title bar and above the buttons: the same for a game in the library and one being added,
    /// but for what needs the saved game (graphics preparation, saves).
    private var settings: some View {
        ScrollView {
            HStack(alignment: .top, spacing: GameWindowGrid.columnGap) {
                leftColumn
                VStack(alignment: .leading, spacing: 16) {
                    nameRow
                    if draft.exeURL != nil || draft.startsThrough != nil || profile != nil, !StoreLaunchers.isLauncher(draft) {
                        ProfileRow(game: $draft, adding: adding != nil).padding(.leading, 6)
                    }
                    Divider()
                    graphicsSection
                    Divider()
                    if adding == nil, OfflineShaderBuild.applies(draft) {
                        GraphicsPreparationLine(game: draft, open: openGraphicsPreparation)
                        Divider()
                    }
                    displaySection
                    Divider()
                    if adding == nil {
                        savesRow
                        Divider()
                    }
                    advancedRow
                    Divider()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(GameWindowGrid.margin)
        }
    }

    // MARK: Graphics

    private static let dlssHelp = "DLSS on MetalFX: the game sees an NVIDIA graphics card, so it offers DLSS; MetalFX does the upscaling. Choose DLSS in the game's own settings. A few games act differently with an NVIDIA card. Turning DLSS on or off shows the game another card, so it may reset its graphics settings or prepare its shaders again."
    private static let msyncHelp = "Fast Sync (MSync): how quickly the game's threads hand work to each other, including the one that prepares each frame. On for every game; turn it off only if this game freezes or stutters, and runs better without it."

    /// Graphics as a collapsible section: the menu, DLSS (Direct3D 11/12 games) and MSync on the title row,
    /// usable while closed; opening it shows D3DMetal's own settings and what the row doesn't say. A "may not run" warning
    /// stays visible below.
    /// One sentence, the Graphics menu's tooltip: what the game runs on and with.
    private func graphicsSentence(_ pick: AutomaticPick?) -> String {
        let name = pick?.title ?? DriverStore.shared.title(for: draft.driver)
        var with: [String] = []
        var without: [String] = []
        if showsDLSS { (draft.nvidiaDLSS && dlssBlocker == nil ? { with.append("DLSS on MetalFX") } : { without.append("DLSS") })() }
        // CrossOver users know it as MSync; the switch itself stays "Fast Sync". A launcher's game gets its
        // launcher's, said in the opened section (fastSyncLine).
        if StoreLaunchers.sessionOwner(of: draft) == nil {
            (fastSyncOn ? { with.append("Fast Sync (MSync)") } : { without.append("Fast Sync (MSync)") })()
        }
        var sentence = "The game runs on \(name)" + (pick == nil ? "" : " (chosen automatically)")
        if !with.isEmpty { sentence += ", with " + with.joined(separator: " and ") }
        if !without.isEmpty { sentence += (with.isEmpty ? ", " : ", but ") + "without " + without.joined(separator: " or ") }
        if Translator.isOffered(draft) {
            sentence += ". \(Translator.isCrossArchitecture(draft) ? "Apple's CrossArchitecture" : Translator.fexTitle) runs its Windows code"
        }
        return sentence + "."
    }

    private var graphicsMenu: some View {
        GraphicsMenu(game: draft, choose: { draft.chooseGraphics($0, option: $1) },
                     help: graphicsSentence(draft.driver == .automatic ? Automatic.pick(for: draft) : nil))
            .disabled(saved.map { OfflineShaderBuild.shared.lockReason($0) != nil } ?? false)
    }

    /// Debug builds: the graphics call log of MGT DXMT and Mullion (launch.py, MGT_CALL_LOG), in the opened section.
    private var logCallsSwitch: some View {
        Toggle("Log calls", isOn: Binding(
            get: { draft.extraEnvironment["MGT_CALL_LOG"] == "1" },
            set: { draft.extraEnvironment["MGT_CALL_LOG"] = $0 ? "1" : nil }
        ))
        .toggleStyle(.checkbox).foregroundStyle(Theme.text)
        .help("Debug: write each graphics question this game asks, and the answer, to Logs/Calls/<program>_calls.log, the same for each graphics choice, so two choices can be compared. Off: nothing is written.")
        .fixedSize()
    }

    @ViewBuilder private var graphicsSwitches: some View {
        if showsDLSS {
            Toggle("DLSS", isOn: Binding(get: { draft.nvidiaDLSS }, set: { draft.nvidiaDLSS = $0; adding?.dlssChosen = true }))
                .toggleStyle(.checkbox).foregroundStyle(Theme.text)
                .disabled(!draft.nvidiaDLSS && dlssBlocker != nil)
                .help(Self.dlssHelp + (adding == nil ? "" : " Left alone, it is turned on for a new game whose files have DLSS."))
                .fixedSize()
        }
        Spacer(minLength: 8)
        if let owner = StoreLaunchers.sessionOwner(of: draft) {
            // The game joins its launcher's Wine session, whose Fast Sync decides for every program in it.
            Toggle("Fast Sync", isOn: .constant(fastSyncOn))
                .toggleStyle(.checkbox).foregroundStyle(Theme.text)
                .disabled(true)
                .help("Fast Sync (MSync) is set for all \(owner.name) games in the \(StoreLaunchers.tabTitle(owner)) tab's Settings: they run in \(owner.name)'s Wine session.")
                .fixedSize()
        } else {
            Toggle("Fast Sync", isOn: Binding(get: { !draft.msyncOff }, set: { draft.msyncOff = !$0 }))
                .toggleStyle(.checkbox).foregroundStyle(Theme.text)
                .help(Self.msyncHelp)
                .fixedSize()
        }
    }

    /// Where a launcher's game gets Fast Sync from, in the tab's own words; nil for other games.
    private var fastSyncLine: String? {
        guard let owner = StoreLaunchers.sessionOwner(of: draft) else { return nil }
        let name = StoreLaunchers.shortName(owner)
        return "Fast Sync: set for all \(name) games in the \(StoreLaunchers.tabTitle(owner)) tab."
    }

    /// Fast Sync as this game gets it: its launcher's when it joins a launcher's session, else its own.
    private var fastSyncOn: Bool {
        if let owner = StoreLaunchers.sessionOwner(of: draft) { return !(GameLibrary.shared.game(owner.id)?.msyncOff ?? false) }
        return !draft.msyncOff
    }

    @ViewBuilder private var graphicsSection: some View {
        let pick = draft.driver == .automatic ? Automatic.pick(for: draft) : nil
        CollapsibleSection(isExpanded: $graphicsOpen, insetBothSides: true) {
            VStack(alignment: .leading, spacing: 4) {
                if let driver = optionDriver {
                    driverOptions(driver).padding(.bottom, 6)
                    if let line = frameLimitLine { panelLine(line) }
                }
                if adding == nil, let pick, !pick.mayNotRun { panelLine("Auto: \(pick.shortReason(for: draft))") }
                if let line = fastSyncLine { panelLine(line) }
                // Hide Wine on the left, a debug build's Log calls on the right.
                HStack(spacing: 8) {
                    if HideWine.isOffered(for: draft) { hideWineSwitch }
                    Spacer(minLength: 0)
                    if AppUpdate.isDebug { logCallsSwitch }
                }
                .padding(.top, 4)
            }
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            sectionTitle("Graphics")
        } accessory: {
            // Always one line: the menu has one width (its full name on hover), the switches follow it, Fast Sync on
            // the right.
            HStack(spacing: 12) {
                graphicsMenu.frame(width: GameWindowGrid.graphicsMenu, alignment: .leading)
                if Translator.isOffered(draft) { TranslatorMenu(game: $draft) }
                graphicsSwitches
            }
            .frame(maxWidth: .infinity)
            .layoutPriority(1)
        }
        // Closed, the row has no room for these settings: a changed one is named below it.
        if !graphicsOpen, let line = graphicsChanges { Hint(line).padding(.leading, 6) }
        if let pick, pick.mayNotRun { Hint(pick.reason, warning: true) }
        // A game being added: what was chosen for it, and why, without opening anything.
        if adding != nil {
            VStack(alignment: .leading, spacing: 3) {
                if let pick, !pick.mayNotRun { Hint(pick.reason) }
                if let line = Translator.explanation(draft) { Hint(line) }
            }
            .padding(.leading, 6)
        }
        // A launcher's game without a profile.
        if adding == nil, draft.startsThrough != nil, profile == nil, library.profileToOffer(draft) == nil,
           let found = GameNotes.shared.summary(for: draft) {
            Hint("No profile for this game yet. Found: \(found). Analyze… (in Advanced) can suggest more.").padding(.leading, 6)
        }
        if let warning = draft.graphicsWarning(draft.driver) { Hint(warning, warning: true) }
        if let card = dlssBlocker { Hint(dlssText(card), warning: draft.nvidiaDLSS) }
    }

    /// The card that keeps DLSS off: one set by the game's variables or its profile that is no NVIDIA RTX card. A Windows
    /// PC never does: with DLSS on the game gets the NVIDIA DLSS PC in place of one without such a card.
    private var dlssBlocker: ChosenCard? {
        guard showsDLSS else { return nil }
        var game = draft
        game.nvidiaDLSS = true
        guard let card = WindowsPCStore.shared.chosenCard(for: game, driver: game.resolvedDriver), !card.isRTX else { return nil }
        return card
    }

    private func dlssText(_ card: ChosenCard) -> String {
        let start = draft.nvidiaDLSS ? "DLSS stays off: it needs an NVIDIA RTX card." : "DLSS needs an NVIDIA RTX card."
        switch card.source {
        case .pc: return "\(start) This game's PC uses \(card.name)."
        case .profile: return "\(start) This game's profile sets \(card.name) (Advanced, Variables)."
        case .variables: return "\(start) This game's variables set \(card.name) (Advanced, Variables)."
        }
    }

    /// The window is for the driver the game is saved with. A driver picked here by hand is saved first; one saved
    /// elsewhere is never written back (finding 3).
    private func openGraphicsPreparation() {
        if draft.driver != savedDriver, saved?.driver == savedDriver, OfflineShaderBuild.shared.lockReason(draft) == nil { commit() }
        if let game = library.game(draft.id) { GraphicsPreparationWindow.show(game) }
    }

    // MARK: Display

    /// The MetalFX menu's levels: off, then the factor the driver multiplies the game's resolution by.
    private static let upscaling: [(Double?, String)] = [(nil, "Off"), (1.5, "Quality (1.5×)"), (1.7, "Balanced (1.7×)"), (2, "Performance (2×)")]

    private var windowModes: [DisplayMode] { draft.playDisplayModes }
    /// MGT DXMT's and Mullion's MetalFX upscaling sits on the driver's Direct3D 10/11 swapchain; Direct3D 12 games don't
    /// get it. MGT Detroit has its own.
    private var showsUpscaling: Bool {
        if draft.resolvedDriver == .kosmicKrispDetroit { return true }
        guard draft.resolvedDriver.isMullion || draft.resolvedDriver.countsAsMGTDXMT else { return false }
        guard let api = newestAPI else { return true }
        return api == .d3d11 || api == .d3d10
    }

    /// The newest graphics the game's program uses; nil: not known. For a game its launcher starts by a link, the
    /// game's own program counts, never the launcher's.
    private var newestAPI: GraphicsAPI? {
        if draft.startsByLauncherLink { return GameNotes.shared.note(for: draft)?.apis.first }
        return draft.exeURL.flatMap { ExeInspector.inspect($0)?.graphicsAPI }
    }

    /// DLSS on MGT DXMT, D3DMetal and Mullion: Direct3D 11 and 12 games (NGX); on 3Shain's DXMT: Direct3D 11 games; unknown graphics shows it too. A Mullion from the Drivers
    /// folder has it too, and so does a Vulkan driver with its own (debug builds), for the Vulkan game it is chosen for.
    private var showsDLSS: Bool {
        guard draft.resolvedDriver.hasDLSS else { return false }
        if draft.resolvedDriver.hasOwnVulkanDLSS { return true }
        // A launcher's game: its own files have DLSS, or it is already on, so it can be turned off.
        if draft.startsByLauncherLink, draft.nvidiaDLSS || GameNotes.shared.note(for: draft)?.facts.dlss == .found { return true }
        guard let api = newestAPI else { return true }
        // 3Shain's DXMT: its NGX core has Direct3D 11 only
        if draft.resolvedDriver == .dxmt { return api == .d3d11 }
        return api == .d3d11 || api == .d3d12
    }

    /// Options the game's graphics can't use are hidden and don't count; a choice kept for other graphics stays saved.
    private var displaySummary: String {
        var changed = 0
        if draft.playDisplay != nil && !windowModes.isEmpty { changed += 1 }
        if draft.openOn != nil && GameDisplay.isOffered(for: draft) { changed += 1 }
        if draft.fullscreenTakeover { changed += 1 }
        if draft.metalFXScale != nil && showsUpscaling { changed += 1 }
        return changed == 0 ? "Game's own settings" : "\(changed) changed"
    }

    /// The connected displays, and the chosen one when it is not among them.
    private var openOnChoices: [GameDisplay] {
        let connected = GameDisplay.connected
        guard let chosen = draft.openOn, !connected.contains(chosen) else { return connected }
        // The same display under another name (macOS numbers two alike): the saved one stands for it.
        return connected.filter { $0.id != chosen.id } + [chosen]
    }

    private var openOnHint: String {
        if draft.openOn?.screen == nil, draft.openOn != nil { return "Not connected: the game opens on the main screen." }
        return "The game gets this screen's size and refresh rate."
    }

    /// Display as one collapsible section, in the same style as Saves and Advanced: the Standard / Hi Res switch stays
    /// in the title row (usable while closed), the rest opens below.
    private var displaySection: some View {
        CollapsibleSection(isExpanded: $displayOptionsOpen, insetBothSides: true) {
            VStack(alignment: .leading, spacing: 12) {
                panelLine("Hi Res: sharper on a Retina or 4K display, but slower. Choose the resolution in the game.")
                if !windowModes.isEmpty {
                    optionRow("Window mode", hint: "How Play starts the game. Test Run has its own Run in window.") {
                        Picker("", selection: $draft.playDisplay) {
                            Text("Game's setting").tag(DisplayMode?.none)
                            ForEach(windowModes) { Text($0.playTitle).tag(DisplayMode?.some($0)) }
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                }
                if GameDisplay.isOffered(for: draft) {
                    optionRow("Open on", hint: openOnHint) {
                        Picker("", selection: $draft.openOn) {
                            Text("Main screen").tag(GameDisplay?.none)
                            ForEach(openOnChoices) { Text($0.screen == nil ? "\($0.name) (not connected)" : $0.name).tag(GameDisplay?.some($0)) }
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                        .accessibilityLabel("Open on")
                    }
                }
                optionRow("Full screen takes over the display", hint: "Try it for stutter, a visible menu bar or a wrong resolution.") {
                    Toggle("", isOn: $draft.fullscreenTakeover)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.ember)
                        .accessibilityLabel("Full screen takes over the display")
                }
                if showsUpscaling {
                    optionRow("Upscaling with MetalFX", hint: "Set the game to a lower resolution; MetalFX scales it up to the screen. More FPS, slightly softer picture.") {
                        Picker("", selection: $draft.metalFXScale) {
                            ForEach(Self.upscaling, id: \.1) { Text($0.1).tag($0.0) }
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                }
            }
            .padding(.top, 6)
            .frame(maxWidth: 560, alignment: .leading)
        } label: {
            sectionTitle("Display")
        } accessory: {
            // Like the Graphics row: it fills the line, so the HUD stands under Fast Sync.
            HStack(spacing: 8) {
                EmberSegmented(selection: $draft.hiResDisplay, options: [(false, "Standard"), (true, "Hi Res")], compact: true)
                    .fixedSize()
                    .help("Hi Res lets the game use every pixel of a Retina or 4K display. Slower; pick the resolution in the game's own settings.")
                Text(displaySummary).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                if !StoreLaunchers.hidesHUD(draft) {
                    Spacer(minLength: 8)
                    // Back at what Settings says, the game follows Settings again.
                    Toggle("Metal HUD", isOn: Binding(get: { draft.metalHUD ?? metalHUDEverywhere },
                                                      set: { draft.metalHUD = $0 == metalHUDEverywhere ? nil : $0 }))
                        .toggleStyle(.checkbox).foregroundStyle(Theme.text).fixedSize()
                        .help("Shows frame rate and memory over this game, in Play and Test Run. Settings, General has the switch for every game.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
        }
    }

    /// The kind of driver whose switches the box shows; nil: these graphics have none.
    private var optionDriver: GraphicsOption.Driver? { GraphicsOption.kind(draft.resolvedDriver) }

    /// The driver's own switches in a box of their own, on one line: D3DMetal's or MGT DXMT's (which has no Metal 4). One typed
    /// in Variables shows that and can't be chosen here.
    private func driverOptions(_ driver: GraphicsOption.Driver) -> some View {
        HStack(spacing: 8) {
            optionBoxRow("Frame limit", .frameLimit, driver, help: "The most frames a second. The display's refresh rate and its whole parts hold; a number in between drops to the next lower one. Leave the game's own limit off when you use this one.") {
                FrameLimitMenu(limit: driver == .d3dMetal ? $draft.frameLimit : $draft.dxmtFrameLimit, display: FrameLimit(on: GameDisplay.screen(for: draft))).frame(minWidth: 84, alignment: .leading)
            }
            Spacer(minLength: 0)
            optionBoxMenu("Ray tracing", .rayTracing, driver, help: "DirectX 12 games. Off tells the game that the graphics card has no ray tracing; its own ray tracing options may disappear.",
                          selection: driver == .d3dMetal ? $draft.rayTracingOff : $draft.dxmtRayTracingOff)
            if driver == .d3dMetal {
                Spacer(minLength: 0)
                optionBoxMenu("Metal 4", .metal4, driver, help: "DirectX 12 games. Turn it off only if the game has wrong graphics or crashes.",
                              selection: $draft.metal4Off)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.stroke))
    }

    /// The driver's settings changed for this game and Hide Wine turned off, named for the closed section; nil: none.
    private var graphicsChanges: String? {
        var parts: [String] = []
        if let driver = optionDriver {
            let changes = GraphicsOption.allCases.compactMap { $0.change(in: draft, driver) }
            if !changes.isEmpty { parts.append("\(driver == .d3dMetal ? "D3DMetal" : "MGT DXMT"): " + changes.joined(separator: ", ")) }
        }
        if HideWine.isOffered(for: draft), (draft.extraEnvironment[HideWine.variable] ?? (draft.hideWine == false ? "0" : "1")) == "0" {
            parts.append("Hide Wine off")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// A chosen frame limit the display can't hold: what it gives instead. One typed in Variables is the user's own.
    private var frameLimitLine: String? {
        guard let driver = optionDriver, GraphicsOption.frameLimit.typed(in: draft, driver) == nil,
              let limit = driver == .d3dMetal ? draft.frameLimit : draft.dxmtFrameLimit else { return nil }
        return FrameLimit(on: GameDisplay.screen(for: draft)).note(for: limit).map { "Frame limit: \($0)" }
    }

    /// Hide Wine, for every graphics choice. Back at what a game without a choice gets, the game follows that again.
    private var hideWineSwitch: some View {
        let typed = draft.extraEnvironment[HideWine.variable]
        let byItself = HideWine.isDefault(for: draft)
        return Toggle(typed == nil ? "Hide Wine" : "Hide Wine (in Variables)",
                      isOn: Binding(get: { typed.map { $0 == "1" } ?? draft.hideWine ?? byItself },
                                    set: { draft.hideWine = $0 == byItself ? nil : $0 }))
            .toggleStyle(.checkbox).foregroundStyle(Theme.text)
            .disabled(typed != nil)
            .help(typed != nil ? "\(HideWine.variable) is set in Advanced, Variables; that value is used."
                  : "The game doesn't find Wine's own functions, as on a Windows PC. Some games turn off DLSS, frame generation or ray tracing when they find them."
                  + (byItself ? "" : " Off by itself for this game: it has anti-cheat."))
            .fixedSize()
    }

    private func profileTurnsOff(_ option: GraphicsOption, _ driver: GraphicsOption.Driver) -> Bool {
        option != .frameLimit && LaunchPlanner.profileEnvironment(draft, driver: draft.resolvedDriver)
            .contains { $0.name == option.variable(driver) && $0.value == "0" }
    }

    private func optionBoxMenu(_ title: String, _ option: GraphicsOption, _ driver: GraphicsOption.Driver, help: String,
                               selection: Binding<Bool>) -> some View {
        let options = [(false, profileTurnsOff(option, driver) ? "Automatic (off)" : "Automatic"), (true, "Off")]
        return optionBoxRow(title, option, driver, help: help) {
            Menu {
                Picker("", selection: selection) {
                    ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
                }
                .pickerStyle(.inline).labelsHidden()
            } label: {
                Text(options.first { $0.0 == selection.wrappedValue }?.1 ?? "")
            }
            .fixedSize()
            .accessibilityLabel(title)
            .frame(minWidth: 108, alignment: .leading)
        }
    }

    private func optionBoxRow<Control: View>(_ title: String, _ option: GraphicsOption, _ driver: GraphicsOption.Driver, help: String,
                                             @ViewBuilder control: () -> Control) -> some View {
        let typed = option.typed(in: draft, driver), name = option.variable(driver)
        return HStack(spacing: 6) {
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize()
            if let typed {
                Text("\(option != .frameLimit && typed == "0" ? "Off" : typed) (in Variables)").font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1).padding(.vertical, 3)
            } else {
                control()
            }
        }
        .help(typed != nil ? "\(name) is set in Advanced, Variables; that value is used."
              : profileTurnsOff(option, driver) ? "\(help) This game's profile turns it off; its variable \(name) is in Advanced, Variables." : help)
    }

    /// A section's title in the grid's title column (Graphics, Display; Saves and Advanced use SectionRowLabel's).
    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).fixedSize()
            .frame(width: GameWindowGrid.titleColumn, height: GameWindowGrid.rowHeight, alignment: .leading)
    }

    private func optionRow<Control: View>(_ title: String, hint: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12)).foregroundStyle(Theme.text)
                panelLine(hint)
            }
            Spacer(minLength: 8)
            control()
        }
    }

    /// A line of explanation in the opened Graphics and Display sections: one size, only what the controls don't show.
    private func panelLine(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    private func labeled<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.textSecondary)
                .frame(width: 74, alignment: .trailing)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Left column

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            CoverImage(image: covers.image(for: draft), title: draft.name)
                .frame(width: GameWindowGrid.leftColumn)
                .overlay { if let install { ProgressRing(fraction: install.percent / 100, paused: install.paused) } }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.stroke))
                .dropDestination(for: URL.self) { urls, _ in
                    guard let url = urls.first(where: \.isFileURL),
                          let name = covers.useImage(at: url, for: coverGame, library: coverLibrary) else { return false }
                    draft.coverFile = name
                    return true
                }
                .help("Drop an image here to use it as the cover")
            if saved != nil {
                Button { lists.toggleFavorite(draft.id) } label: {
                    Label(lists.isFavorite(draft.id) ? "Favorite" : "Add to Favorites",
                          systemImage: lists.isFavorite(draft.id) ? "heart.fill" : "heart")
                }
                .buttonStyle(QuietButtonStyle(fullWidth: true))
            }
            // Two buttons of one width that together are as wide as the cover.
            HStack(spacing: 8) {
                Button(covers.fetching.contains(coverGame.id) ? "Looking up…" : "Look up cover") { lookUpCover() }
                    .buttonStyle(QuietButtonStyle(fullWidth: true))
                    .disabled(covers.fetching.contains(coverGame.id))
                    .sheet(isPresented: $coverPickerOpen) { CoverPickerSheet(game: coverBinding, library: coverLibrary).quietFocus() }
                Button("Choose image…") {
                    if let name = covers.chooseImage(for: coverGame, library: coverLibrary) { draft.coverFile = name }
                }
                .buttonStyle(QuietButtonStyle(fullWidth: true))
            }
            if let coverNote {
                Text(coverNote).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
            }
            HStack(spacing: 6) {
                if let store = draft.source.store { StoreBadge(store: store) }
            }
            if adding == nil, !draft.exePath.isEmpty { filesBlock }
            graphicsDrivers
            if AppUpdate.isDebug, adding == nil {
                Button { savingProfile = true } label: { Label("Save as Profile…", systemImage: "square.and.arrow.down") }
                    .buttonStyle(QuietButtonStyle(fullWidth: true))
                    .help("Debug: save this window's settings for the selected graphics (\(drivers.title(for: draft.resolvedDriver))) as a profile on this Mac, with a result and notes")
                    .sheet(isPresented: $savingProfile) {
                        SaveProfileSheet(game: draft, profile: profile, onSaved: loadDraftResults).quietFocus()
                    }
                    .onAppear {
                        loadDraftResults()
                        if Self.snapshotSaveProfile { savingProfile = true }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .mgtReloadFromDisk)) { _ in loadDraftResults() }
            }
            if let note = profile?.shortNote, adding == nil {
                Text(note).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if stores.usesBrokenAntiCheat(draft, profile: profile) {
                Hint("May not work: uses anti-cheat", warning: true)
            }
            if let install {
                VStack(alignment: .leading, spacing: 5) {
                    Text(install.text).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    HStack(spacing: 6) {
                        if install.paused {
                            Button("Resume") { stores.resumeInstall(draft.id) }.buttonStyle(QuietButtonStyle())
                        } else if install.canPause {
                            Button("Pause") { stores.pauseInstall(draft.id) }.buttonStyle(QuietButtonStyle())
                        }
                        Button(install.isFirstInstall ? "Cancel" : "Stop") { stores.requestCancel(draft.id) }.buttonStyle(QuietButtonStyle())
                            .help("Cancel \(install.verb)")
                    }
                }
            }
        }
        .frame(width: GameWindowGrid.leftColumn)
    }

    /// The driver in use plus every driver with a recorded result that this copy of the app has (a driver left out of
    /// release builds, such as MGT Detroit, is never named there).
    private var graphicsDriverRows: [DriverChoice] {
        var rows = [draft.resolvedDriver]
        // Debug builds: the profile draft's results too (Save as Profile with other graphics).
        for backend in (profile?.testedResults ?? []).map(\.backend) + draftResults.keys.sorted() {
            let choice = DriverChoice(rawValue: backend)
            if choice.isInThisApp, !rows.contains(choice) { rows.append(choice) }
        }
        return rows
    }

    /// Where the game is and its size, without opening Advanced: drive · folder (click: Finder, full path
    /// on hover), then the last known size with ↻.
    private var filesBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            // The caption opens the folder too (folder icon, lights with the folder line on hover).
            Button { GameLocationText.showFolder(of: draft) } label: {
                HStack(spacing: 4) {
                    Text("FILES").font(.system(size: 10, weight: .bold)).kerning(0.5)
                    Image(systemName: "folder").font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(filesHover && draft.isInstalled ? Theme.ember : Theme.textSecondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { filesHover = $0 }
            .pointerStyle(draft.isInstalled ? .link : nil)
            .help("Show the game's folder in Finder")
            GameLocationText(game: draft, highlighted: filesHover)
            GameProgramText(game: draft)
            GameSizeText(game: draft)
            // Not corrected by itself (below): the store's file is not there, or the game is from no store.
            if let old = InstallFolderRecord.old(folder: draft.installFolder, exe: draft.exePath) {
                Text("Saved install folder is an old one: \(old)")
                    .font(.system(size: 11)).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("The game starts from its .exe, so it still runs. Browse… and the same .exe correct the folder.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: draft.id) { _ = await library.correctInstallFolder(draft.id) }
    }

    private var graphicsDrivers: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("GRAPHICS DRIVERS").font(.system(size: 10, weight: .bold)).kerning(0.5).foregroundStyle(Theme.textSecondary)
            ForEach(graphicsDriverRows, id: \.self) { choice in
                let drafted = draftResults[choice.rawValue]
                let result = drafted ?? profile?.testedResults?.first { $0.backend == choice.rawValue }?.result
                VStack(alignment: .leading, spacing: 1) {
                    Text(drivers.title(for: choice)).font(.system(size: 12)).foregroundStyle(Theme.text)
                    HStack(spacing: 4) {
                        if choice == draft.resolvedDriver {
                            Text(draft.driver == .automatic ? "Auto" : "Selected").foregroundStyle(Theme.ember)
                            if result != nil { Text("·").foregroundStyle(Theme.textSecondary) }
                        }
                        if let result {
                            Text(result).foregroundStyle(result == "Tested" || result == "Works" ? Theme.ready : Theme.warning)
                            if drafted != nil {
                                Text("(draft)").foregroundStyle(Theme.textSecondary)
                                    .help("Debug: from this game's profile draft (Profile Drafts); a build takes it into the app")
                            }
                        } else if choice == draft.resolvedDriver {
                            Text("· Untested").foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .font(.system(size: 11))
                }
            }
            if let community = profile?.communitySummary {
                Text(community).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    // MARK: Name, arguments

    private var nameRow: some View {
        HStack(spacing: 8) {
            TextField("Game name", text: $draft.name)
                .textFieldStyle(.mgt)
                .font(.system(size: 15, weight: .medium))
            if adding == nil { moreMenu }
        }
    }

    @ViewBuilder private var moreMenu: some View {
        Menu {
            if let store = Launcher.shared.storeName(for: draft) {
                Button("Check for Update on \(store)…") { commit(); Launcher.shared.checkForUpdate(saved ?? draft) }
                    .disabled(!Launcher.shared.canUpdate(draft))
                if Launcher.shared.offersVerify(draft) {
                    Button("Verify and Repair Files") { commit(); Launcher.shared.verify(saved ?? draft) }
                        .disabled(!Launcher.shared.canUpdate(draft))
                }
            }
            Button("Show in Finder") { if let url = draft.exeURL { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
                .disabled(!draft.isInstalled)
            Divider()
            Button("Duplicate as Custom") {
                if let copy = library.duplicateAsCustom(draft.id) { GameWindows.open(copy.id, with: openWindow) }
            }
            if isBundled || draft.basedOn != nil {
                Button("Reset to Profile Defaults") {
                    library.resetToProfileDefaults(draft.id)
                    if let reset = library.game(draft.id) { draft = reset }
                }
                .disabled(!library.hasOverrides(draft.id))
            }
            Divider()
            if draft.source == .epic && draft.isInstalled {
                Button("Uninstall…") { uninstall() }
                    .disabled(install != nil || !stores.epicSignedIn || OfflineShaderBuild.shared.lockReason(draft) != nil)
            }
            Button("Show Game Definition in Finder") { commit(); LibraryRecord.revealDefinition(draft.id) }
            if AppUpdate.isDebug {
                Button("Save as Profile…") { savingProfile = true }
            }
            Button("Remove from Library…") {
                commit()
                Launcher.shared.remove(draft.id)
                if library.game(draft.id) == nil || !library.isChecked(draft.id) { dismiss() }
            }
            .disabled(running)
        } label: {
            // A visible button, not bare dots (the … was easy to miss).
            HStack(spacing: 5) {
                Text("More")
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
        }
        .menuStyle(.button)
        .buttonStyle(QuietButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Update, verify, duplicate, reset or remove this game")
        if AppUpdate.isDebug {
            Button { reloadFromDisk() } label: { Image(systemName: "arrow.clockwise").accessibilityLabel("Reload from disk") }
                .buttonStyle(QuietButtonStyle())
                .help("Debug: read this game's record, the drivers in Drivers, the trace and log presets and the profile drafts again from disk (after an edit outside the app)")
        }
    }

    /// Debug builds: the results in this Mac's own profile of the game, shown in the Graphics drivers list.
    private func loadDraftResults() {
        draftResults = ProfileDrafts.results(ProfileDrafts.profileID(for: draft, profile: profile))
    }

    /// Debug builds: the game records, the drivers in Application Support/MGT Launcher/Drivers and the trace presets are
    /// read again from disk, after a hand or agent edit (a refresh button, nothing automatic). A window
    /// with unsaved changes asks before it takes the record from disk.
    private func reloadFromDisk() {
        library.reloadProfiles()
        let unsaved = hasChanges
        library.reload()
        DriverStore.shared.reload()
        NotificationCenter.default.post(name: .mgtReloadFromDisk, object: nil)
        guard let fresh = library.game(draft.id) else {
            engine.report("log \(draft.name): reloaded from disk; this game has no record there any more")
            return
        }
        if unsaved, fresh != draft {
            let answer = Alerts.show("This window has unsaved changes",
                                     "The record on disk was read again. Load it (the changes in this window are lost) or keep the window as it is (Save then writes it over the disk).",
                                     buttons: ["Load from Disk", "Keep Mine"])
            guard answer == 0 else { return }
        }
        draft = fresh
        savedDriver = fresh.driver
        engine.report("log \(fresh.name): record, drivers, presets and profile drafts reloaded from disk")
    }

    // MARK: Saves

    private var savesSummary: String {
        draft.lastBackup.map { "Last backup \($0.formatted(.relative(presentation: .named)))" } ?? "No backups yet"
    }

    private var savesRow: some View {
        CollapsibleSection(isExpanded: $savesOpen, insetBothSides: true) {
            VStack(alignment: .leading, spacing: 8) {
                if draft.source == .epic {
                    WrappingRow {
                        Text("Sync with Epic cloud").font(.system(size: 12)).foregroundStyle(Theme.text).fixedSize()
                        Picker("", selection: $draft.cloudSync) {
                            Text("Use the setting in Settings (\(Saves.syncEnabled ? "on" : "off"))").tag(Bool?.none)
                            Text("On").tag(Bool?.some(true))
                            Text("Off").tag(Bool?.some(false))
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                }
                Text(cloudStatus).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Back Up Now") { backUpNow() }.buttonStyle(QuietButtonStyle()).disabled(backingUp)
                    Menu("Restore…") {
                        let backups = Saves.backups(draft)
                        if backups.isEmpty { Text("No backups yet") }
                        ForEach(backups, id: \.path) { url in
                            Button(url.deletingPathExtension().lastPathComponent) { restore(url) }
                        }
                    }
                    .fixedSize()
                    .disabled(running)
                    Button("Show in Finder") { showSaves() }.buttonStyle(QuietButtonStyle())
                    if backingUp { ProgressView().controlSize(.mini) }
                }
            }
            .padding(.top, 6)
        } label: {
            rowLabel("Saves", detail: savesSummary)
        } accessory: {
            // The store's sign-in for a start sits on the right of the row; using it never opens
            // the section. A narrow window shortens the backup line first.
            if draft.source == .epic {
                HStack(spacing: 0) {
                    Spacer(minLength: 8)
                    EpicLoginToggle(game: $draft)
                }
                .frame(maxWidth: .infinity)
                .layoutPriority(1)
            }
        }
    }

    private var cloudStatus: String {
        switch draft.source {
        case .epic:
            if !stores.epicSignedIn { return "Cloud sync paused: signed out of Epic." }
            if !Saves.syncEnabled(for: draft) {
                return draft.cloudSync == false ? "Epic cloud sync is off for this game: Play starts sooner; saves stay on this Mac."
                    : "Epic cloud sync is off (Settings > General)."
            }
            return "Epic cloud saves sync before launch and after quitting, if the game supports them. Off makes Play start sooner."
        case .gog: return "GOG cloud saves come in a later version."
        case .amazon: return "Amazon Games has no cloud saves; saves stay on this Mac."
        case .xbox: return "Xbox cloud saves are the game's own (through its Xbox sign-in); MGT Launcher does not sync them."
        case .folder: return "Games added as an .exe have no cloud saves."
        }
    }

    // MARK: Advanced

    private func rowLabel(_ title: String, detail: String) -> some View {
        SectionRowLabel(title: title, detail: detail, grid: true)
    }

    private var advancedRow: some View {
        GameAdvancedSection(game: $draft, isExpanded: $advancedOpen, saved: saved, profile: profile,
                            showsExecutable: adding == nil, showsArguments: true,
                            onBrowseExecutable: adding == nil ? browseExecutable : nil,
                            onRunCommand: adding == nil ? { commit(); RunCommandModel.shared.open(for: saved ?? draft, with: openWindow) } : nil,
                            grid: true)
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        HStack(spacing: 10) {
            if hasChanges {
                HStack(spacing: 5) {
                    Circle().fill(Theme.ember).frame(width: 6, height: 6)
                    Text("Unsaved changes").font(.system(size: 11)).foregroundStyle(Theme.text)
                }
                .help("Save keeps the window open; Done saves and closes. Test Run uses these settings without saving them.")
            } else {
                Text("All changes saved").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            if starting {
                StartingControl(game: draft)
            } else if running {
                Button { Launcher.shared.stop(draft) } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(EmberButtonStyle())
            } else {
                if AppUpdate.isDebug {
                    let runnable = !engine.isBusy && !(draft.exePath.isEmpty && draft.source != .epic && draft.source != .amazon)
                    RunWithPresetsButton.log(game: { draft }, enabled: runnable)
                    RunWithPresetsButton.trace(game: { draft }, enabled: runnable)
                }
                TestRunButton(game: draft, enabled: !engine.isBusy && !(draft.exePath.isEmpty && draft.source != .epic && draft.source != .amazon),
                              settingsEnabled: true) { Launcher.shared.testRun(draft) }
                Button("Save") { commit() }
                    .buttonStyle(QuietButtonStyle())
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!hasChanges)
                    .help("Save the changes and keep this window open (⌘S)")
                Button("Done") { commit(); dismiss() }
                    .buttonStyle(QuietButtonStyle())
                    .keyboardShortcut(.defaultAction)
                if draft.isInstalled || install != nil {
                    Button { commit(); Launcher.shared.play(saved ?? draft, saved: true) } label: { Label(StoreLaunchers.startWord(saved ?? draft), systemImage: "play.fill") }
                        .buttonStyle(EmberButtonStyle())
                        .disabled(launcher.playBlocked(draft) || !draft.isInstalled)
                } else {
                    Button("Install…") { commit(); Launcher.shared.showInstall(saved ?? draft) }
                        .buttonStyle(EmberButtonStyle())
                }
            }
        }
        .padding(.horizontal, GameWindowGrid.margin)
        .padding(.vertical, 12)
        .background(Theme.surfaceRaised)
        .overlay(alignment: .top) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }

    // MARK: Actions

    /// Done, Play and store actions write the window's changes.
    /// GOG's and Epic's catalogs, by the game's name, GOG id or the GOG record in its folder.
    func lookUpCover() {
        coverNote = nil
        // A game that has a cover gets the picker: nothing changes until the user chooses.
        if covers.hasCover(draft) { coverPickerOpen = true; return }
        let game = coverGame, target = coverLibrary
        let task = Task {
            do {
                let match = try await covers.fetchAndStore(for: game, library: target)
                draft.coverFile = Covers.fileName(for: game, match: match)
                coverNote = "Cover from \(match.source): \(match.title)"
            } catch {
                // Stopped by another .exe, Add or Cancel: nothing to say.
                if !Task.isCancelled { coverNote = error.localizedDescription }
            }
        }
        adding?.coverTask = task
    }

    private func commit() {
        var game = draft
        game.name = game.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if game.name.isEmpty, let exe = game.exeURL { game.name = Launcher.suggestedName(for: exe) }
        if game.name.isEmpty { game.name = "Untitled game" }
        if let saved { game.lastPlayed = saved.lastPlayed; game.lastBackup = saved.lastBackup; game.keepAppState(from: saved) }
        keepBrowsedFolder(&game)
        let modTurnedOff = saved?.gameModOn == true && !game.gameModOn
        library.save(game)
        draft = library.game(game.id) ?? game
        savedDriver = draft.driver
        // Turning the mod off puts the game's own files back now (unless it is running; then at the next start).
        if modTurnedOff, !running, let line = GameMods.sync(game) { engine.report("log \(game.name): \(line)") }
    }

    private func uninstall() {
        commit()
        let game = saved ?? draft
        stores.epicUninstall(game) { ok in
            guard ok, var game = library.game(draft.id) else { return }
            game.exePath = ""
            game.wasInstalled = true
            library.save(game)
            draft.exePath = ""
            draft.wasInstalled = true
        }
    }

    private func browseExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        let names = (profile?.exeNames ?? []) + (profile?.renderers ?? []).compactMap(\.exe)
        panel.message = names.isEmpty ? "Choose the game's Windows executable (.exe). Steam copies may not work."
            : "Choose \(names.joined(separator: " or ")) in your \(profile?.name ?? "game") folder. Steam copies may not work."
        if let exe = UTType(filenameExtension: "exe") { panel.allowedContentTypes = [exe] }
        if draft.startsByLauncherLink, let folder = StoreLaunchers.folder(of: draft) {
            panel.directoryURL = folder
        } else if let folder = draft.exeURL?.deletingLastPathComponent() {
            panel.directoryURL = folder
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Another game's .exe is easy to pick by mistake (DOOM Eternal once ran DOOM 2016's): say so first.
        if !names.isEmpty, !names.contains(where: { $0.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame }) {
            let answer = Alerts.show("“\(url.lastPathComponent)” is not \(draft.name)'s program",
                                     "\(draft.name) starts with \(names.joined(separator: " or ")). Use “\(url.lastPathComponent)” anyway?",
                                     buttons: ["Cancel", "Use It Anyway"])
            guard answer == 1 else { return }
        }
        draft.exePath = url.path
        // The install folder goes with the .exe: the store's folder around it, or none when the old one doesn't hold it
        // (Uninstall moves the install folder to the Trash, so it must never point at another copy).
        let start = url.deletingLastPathComponent()
        let marker = Launcher.storeMarker(of: draft)
        let epicApp = draft.source == .epic ? (draft.epicAppName ?? profile?.stores.first(where: { $0.store == .epic })?.id) : nil
        // Epic: our own (Legendary) installs have no .egstore; the top folder then comes from Legendary's record.
        let root = marker.flatMap { Launcher.storeRoot(marker: $0, from: start) }
            ?? epicApp.map { Stores.shared.epicCopyRoot($0, exe: url) }
        let oldFolder = draft.installFolder
        if let root {
            draft.installFolder = root.path
        } else if let folder = oldFolder, !url.path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/") {
            draft.installFolder = nil
        }
        browsedExe = url.path
        browsedFolder = draft.installFolder
        // Epic and Amazon keep their own record of where the game is: it is checked at Play (with the login), where a
        // different one is offered to register, not here.
    }

    /// The install folder Browse… found goes with that .exe.
    private func keepBrowsedFolder(_ game: inout Game) {
        if let exe = browsedExe, game.exePath == exe { game.installFolder = browsedFolder }
    }

    private func backUpNow() {
        backingUp = true
        commit()
        let game = saved ?? draft
        Saves.backUp(game, label: "manual") { ok in
            backingUp = false
            if !ok {
                Alerts.show("Nothing was backed up", "No saves were found for \(game.name) yet. Play once, then try again.", style: .informational)
            }
        }
    }

    private func restore(_ url: URL) {
        let answer = Alerts.show("Restore \(draft.name) saves from \(url.deletingPathExtension().lastPathComponent)?",
                                 "The current saves are backed up first.", buttons: ["Restore", "Cancel"])
        guard answer == 0 else { return }
        commit()
        Saves.restore(saved ?? draft, from: url) { ok in
            if !ok { Alerts.show("The saves were not restored", "The log has the details.") }
        }
    }

    private func showSaves() {
        let user = Saves.userFolder(draft)
        let folders = Saves.saveFolders(draft, profile: profile)
        let target = folders.first.map { user.appendingPathComponent($0) } ?? user
        if FileManager.default.fileExists(atPath: target.path) {
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } else {
            Alerts.show("No saves yet", "The Wine environment is created on the first game launch.", style: .informational)
        }
    }
}

struct Hint: View {
    var text: String
    var warning = false

    init(_ text: String, warning: Bool = false) {
        self.text = text
        self.warning = warning
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if warning {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
            }
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11))
        .foregroundStyle(warning ? Theme.warning : Theme.textSecondary)
    }
}

extension GameWindow {
    /// Debug builds: MGT_SNAPSHOT_SAVE_PROFILE=1 opens Save as Profile's sheet, for snapshots.
    static var snapshotSaveProfile: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["MGT_SNAPSHOT_SAVE_PROFILE"] == "1"
        #else
        false
        #endif
    }

    /// Debug builds: MGT_SNAPSHOT_ADVANCED=1 opens Advanced, for snapshots.
    static var snapshotAdvanced: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["MGT_SNAPSHOT_ADVANCED"] == "1"
        #else
        false
        #endif
    }
}

/// The open game windows by game id. Opening a game's window goes through `open`: a window already open for that game
/// is brought to the front and made active by the app itself (SwiftUI's openWindow did that only sometimes).
@MainActor enum GameWindows {
    private static let windows = NSMapTable<NSString, NSWindow>.strongToWeakObjects()

    static func register(_ window: NSWindow, id: String) { windows.setObject(window, forKey: id as NSString) }

    static func open(_ id: String, with openWindow: OpenWindowAction) {
        if !bringForward(id) { openWindow(id: "game", value: id) }
    }

    /// The window that adds a game: its scene, and what `register` knows it by.
    static let addingID = "add-game"

    /// Add Game (.exe)…: one window at a time; one that is open comes to the front with what was chosen in it.
    static func openAdding(with openWindow: OpenWindowAction) {
        if !bringForward(addingID) { openWindow(id: addingID, value: addingValue()) }
    }

    /// With an .exe and settings to begin with; false when a window that adds a game is open already.
    static func openAdding(exe: String, open: (String, String) -> Void, fill: @escaping (inout Game) -> Void) -> Bool {
        if bringForward(addingID) { return false }
        let value = addingValue(exe: exe)
        filled = [String(value.prefix { $0 != "|" }): fill]
        open(addingID, value)
        return true
    }

    /// What the window being opened begins with, by its draft's id.
    fileprivate(set) static var filled: [String: (inout Game) -> Void] = [:]

    /// A new value each time, so the window always begins empty (GameWindow.init(adding:)).
    static func addingValue(exe: String = "") -> String { UUID().uuidString + (exe.isEmpty ? "" : "|\(exe)") }

    private static func bringForward(_ id: String) -> Bool {
        guard let window = windows.object(forKey: id as NSString), window.isVisible || window.isMiniaturized else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        return true
    }

    /// Put in a game window's background: tells `GameWindows` which window shows that game.
    struct Tag: NSViewRepresentable {
        var id: String
        func makeNSView(context: Context) -> TagView { TagView(id: id) }
        func updateNSView(_ view: TagView, context: Context) {}

        final class TagView: NSView {
            let id: String
            init(id: String) { self.id = id; super.init(frame: .zero) }
            required init?(coder: NSCoder) { nil }
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if let window { GameWindows.register(window, id: id) }
            }
        }
    }
}

/// A caption and its control side by side, or one under the other when the window is too narrow for that (nothing is
/// cut off and the caption never wraps).
struct WrappingRow<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { content }
            VStack(alignment: .leading, spacing: 6) { content }
        }
    }
}

/// Asks before a window with unsaved changes closes (red button, ⌘W, File › Close). SwiftUI has no hook for this, so
/// the window's delegate is wrapped: windowShouldClose is answered here, every other message goes to SwiftUI's own.
struct CloseGuard: NSViewRepresentable {
    var title: String
    var hasChanges: Bool
    var save: () -> Void
    /// Off, as Cancel is, while a Test Run of a game that isn't added yet runs.
    var mayClose = true

    func makeNSView(context: Context) -> GuardView { GuardView() }

    func updateNSView(_ view: GuardView, context: Context) {
        view.proxy.title = title
        view.proxy.hasChanges = hasChanges
        view.proxy.save = save
        view.proxy.mayClose = mayClose
    }

    final class GuardView: NSView {
        let proxy = Proxy()
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !(window.delegate is Proxy) else { return }
            proxy.original = window.delegate
            window.delegate = proxy
        }
    }

    final class Proxy: NSObject, NSWindowDelegate {
        weak var original: NSWindowDelegate?
        var title = ""
        var hasChanges = false
        var save: () -> Void = {}
        var mayClose = true

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if !mayClose && !AutoRun.isActive { NSSound.beep(); return false }
            if hasChanges && !AutoRun.isActive {
                let answer = Alerts.show("Save the changes to \(title)?", "Your changes are lost if you don't save them.",
                                         buttons: ["Save", "Don't Save", "Cancel"], style: .informational)
                switch answer {
                case 0: save()
                case 1: break
                default: return false
                }
            }
            return original?.windowShouldClose?(sender) ?? true
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || (original?.responds(to: selector) ?? false)
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
        }
    }
}
