import AppKit
import SwiftUI

// MARK: Game settings in the game window

/// The title row of a collapsible section (Display, Saves, Advanced): bold title, grey summary.
struct SectionRowLabel: View {
    let title: String
    let detail: String
    /// The game window's grid: every title in one column and every title row as tall, so all summaries and controls
    /// start on one line. Off: the title's own width.
    var grid = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: grid ? GameWindowGrid.titleGap : 10) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).fixedSize()
                .frame(width: grid ? GameWindowGrid.titleColumn : nil, height: grid ? GameWindowGrid.rowHeight : nil,
                       alignment: .leading)
            Text(detail).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
        }
    }
}

/// A field's caption: its name in the normal text colour, then its format smaller and grey; the longer explanation is
/// the tooltip. The boxes under these captions stay empty when nothing is set (no placeholder that looks like a value).
struct FieldCaption: View {
    let title: String
    let format: String
    var help: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
            Text(format).font(.system(size: 10.5)).italic().foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .help(help ?? format)
    }
}

/// Launch arguments, with the profile's presets as a menu when there are any.
struct LaunchArgumentsField: View {
    @Binding var game: Game
    var presets: [ArgPreset] = []

    var body: some View {
        HStack(spacing: 8) {
            TextField("", text: $game.launchArguments)
                .accessibilityLabel("Launch arguments")
                .textFieldStyle(.mgt)
                .font(.system(size: 12, design: .monospaced))
            if !presets.isEmpty {
                Menu("Presets") {
                    Section("From this game's profile") {
                        ForEach(presets) { preset in
                            Toggle(isOn: Binding(
                                get: { ArgumentField.contains(preset, in: game.launchArguments) },
                                set: {
                                    game.launchArguments = $0 ? ArgumentField.adding(preset, to: game.launchArguments)
                                        : ArgumentField.removing(preset, from: game.launchArguments)
                                }
                            )) {
                                Text(preset.title)
                                if let note = preset.note { Text(note) }
                            }
                        }
                    }
                }
                .fixedSize()
            }
        }
    }
}

/// "Launch with Epic login": in the game window on the Saves row.
struct EpicLoginToggle: View {
    @Binding var game: Game

    var body: some View {
        Toggle("Launch with Epic login", isOn: $game.epicLaunchWithLogin)
            .toggleStyle(.switch).controlSize(.small).tint(Theme.ember).foregroundStyle(Theme.text)
            .fixedSize()
            // Turned on: Legendary's record is checked against this copy, as at Play; a different one is
            // offered to register.
            .onChange(of: game.epicLaunchWithLogin) { _, on in
                if on { DispatchQueue.main.async { StoreRegistration.offer(for: game) } }
            }
    }
}

/// The game window's Advanced section. For a game being added it gets no saved game and no Browse (the .exe is chosen at
/// the top of the window).
struct GameAdvancedSection: View {
    @Binding var game: Game
    @Binding var isExpanded: Bool
    /// The game as saved, for hints about a changed Wine setup; nil while adding.
    var saved: Game? = nil
    var profile: BundledProfile? = nil
    /// Shows the .exe row. The window that adds a game has its own at the top.
    var showsExecutable = true
    /// Shows Launch arguments inside the section.
    var showsArguments = false
    var onBrowseExecutable: (() -> Void)? = nil
    var onRunInstaller: (() -> Void)? = nil
    /// The game window's grid (SectionRowLabel.grid, equal insets).
    var grid = false
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var setupStore = WineSetupStore.shared
    @State private var analyzing = false
    @State private var checkingFile = false
    @State private var creatingSetup = false
    /// The Runtimes sheet of this game's Wine setup.
    @State private var runtimesOpen = false
    @State private var dllOverridesOpen = false
    @ObservedObject private var dllNames = DLLNames.shared

    /// A 32-bit exe without the large address aware flag: the 4 GB switch applies. Also a 32-bit Xbox game whose .exe is
    /// encrypted: its flag can't be read, so the switch is offered.
    private var needsLargeAddress: Bool {
        if game.startsByLauncherLink { return game.linkedNeedsLargeAddress == true }
        guard let exe = game.exeURL else { return false }
        guard let info = ExeInspector.inspect(exe) else { return LocalAnalysis.isUnreadable32BitXbox(exe) }
        return !info.is64Bit && !info.largeAddressAware
    }

    private var summary: String {
        if game.mtld3dCacheOff { return "Saved shaders off for this game" }
        if game.gameModOn { return "\(GameMods.mod(for: game)?.title ?? "Mod") on" }
        if game.optionalPartsOff { return "\(profile?.optionalParts?.title ?? "Optional parts") off" }
        guard showsExecutable else { return "Arguments, Wine setup, Windows PC, DLL overrides, environment variables" }
        // What the game runs as: program, Wine setup, Windows version, PC.
        var parts = [game.exeURL?.lastPathComponent ?? "No .exe chosen", setupShortName]
        if let own = game.windowsVersion.flatMap(WindowsVersion.init(rawValue:)) { parts.append(own.title) }
        if let pc = WindowsPCStore.shared.logName(for: game) { parts.append(pc) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        CollapsibleSection(isExpanded: $isExpanded, insetBothSides: grid) {
            VStack(alignment: .leading, spacing: 12) {
                if showsExecutable || showsArguments { programCard }
                cards
                setupHints
                if let parts = profile?.optionalParts {
                    Toggle(parts.title, isOn: Binding(get: { !game.optionalPartsOff }, set: { game.optionalPartsOff = !$0 }))
                        .toggleStyle(.switch).controlSize(.small).tint(Theme.ember).foregroundStyle(Theme.text)
                    Hint(parts.hint + " On by default. Off, the next start runs without them; nothing is removed.")
                }
                if let mod = GameMods.mod(for: game) {
                    Toggle(mod.title, isOn: $game.gameModOn)
                        .toggleStyle(.switch).controlSize(.small).tint(Theme.ember).foregroundStyle(Theme.text)
                    Hint(mod.hint + " Off by default. Downloaded once at the next start; the game's own files are kept as backups and put back when this is turned off.")
                }
                // A launcher's game shows a saved "on" only when the game itself is known to be 32-bit.
                if needsLargeAddress || (game.largeAddressAware
                    && (!game.startsByLauncherLink || GameNotes.shared.note(for: game)?.is64Bit == false)) {
                    Toggle("Allow 4 GB of memory", isOn: $game.largeAddressAware)
                        .toggleStyle(.switch).controlSize(.small).tint(Theme.ember).foregroundStyle(Theme.text)
                    Hint(!game.startsByLauncherLink && game.exeURL.map { ExeInspector.inspect($0) == nil } == true
                         ? "A 32-bit game; whether it is limited to 2 GB of memory can't be read (the store keeps its .exe encrypted). Turn this on if it runs out of memory; harmless if it can already use 4 GB. The game's files are not changed."
                         : "This 32-bit game is limited to 2 GB of memory. Turn this on if it runs out of memory, for example with mods. The game's files are not changed.")
                }
                if game.resolvedDriver.isMTLd3D || game.mtld3dCacheOff {
                    Toggle("Save compiled shaders", isOn: Binding(get: { !game.mtld3dCacheOff }, set: { game.mtld3dCacheOff = !$0 }))
                        .toggleStyle(.switch).controlSize(.small).tint(Theme.ember).foregroundStyle(Theme.text)
                    Hint("On for every game with \(DriverText.mtld3d): later starts stutter less. The shaders are kept in one file, mtld3d_shaders.bin, next to the game's .exe. Turn it off to leave the game's folder untouched.")
                }
                if AppUpdate.isDebug { winePicker }
                labeledRow("DLL overrides") {
                    HStack(spacing: 6) {
                        TextField("", text: $game.dllOverrides, prompt: Text("None"))
                            .accessibilityLabel("DLL overrides")
                            .textFieldStyle(.mgt).font(.system(size: 11, design: .monospaced))
                            .help("For this game only, as name=n,b; several separated with ;. n is the game's own DLL, b is Wine's, n,b tries the game's first, and nothing after = turns a DLL off. These win over the Graphics choice.")
                        Button { dllOverridesOpen = true } label: { Image(systemName: "list.bullet.rectangle") }
                            .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
                            .help("Opens the DLL overrides window: pick DLLs from the game's folder or Wine's, and what loads")
                            .accessibilityLabel("DLL overrides window")
                    }
                }
                .sheet(isPresented: $dllOverridesOpen) { DLLOverridesSheet(game: $game).themed().quietFocus() }
                .onAppear { DLLNames.shared.load(for: game) }
                let unknown = dllNames.unknown(in: game.dllOverrides, for: game)
                if !unknown.isEmpty {
                    Hint("Not a Wine or game DLL: \(unknown.joined(separator: ", ")). Check the spelling.", warning: true)
                        .padding(.leading, 114)
                }
                EnvironmentVariablesEditor(game: $game)
            }
            .padding(.top, 6)
        } label: {
            SectionRowLabel(title: "Advanced", detail: summary, grid: grid)
        }
    }

    /// A row below the cards: its name in a fixed column, then the control.
    private func labeledRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).frame(width: 104, alignment: .leading)
            content()
        }
    }

    // MARK: Program card

    /// Where the .exe is, short: the drive ("Mac" for the start-up disk) and the last two folders. A store launcher's
    /// game on its games drive: the folder as the launcher names it ("R:\GTA San Andreas\…\Win64"), as it is saved.
    private var exeLocation: String {
        guard let folder = game.exeURL?.deletingLastPathComponent() else { return "" }
        if let windows = GameLibrary.shared.driveForm(folder.path, for: game) { return windows }
        let parts = folder.standardizedFileURL.pathComponents
        let drive = parts.count > 2 && parts[1] == "Volumes" ? parts[2] : "Mac"
        let tail = parts.suffix(2).joined(separator: "/")
        return "\(drive) · …/\(tail)"
    }

    private var programCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsExecutable {
                HStack(spacing: 8) {
                    Image(systemName: "app").font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                    Text(game.exeURL?.lastPathComponent ?? "No .exe chosen")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(game.exePath.isEmpty ? Theme.textSecondary : Theme.text)
                        .lineLimit(1).fixedSize()
                    Text(exeLocation).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Analyze…") { analyzing = true }
                        .buttonStyle(QuietButtonStyle())
                        .disabled(!game.isInstalled)
                        .help("Checks the .exe and its folder and suggests settings")
                    if let onBrowseExecutable { Button("Browse…", action: onBrowseExecutable).buttonStyle(QuietButtonStyle()) }
                }
                .help(game.exePath)
                .sheet(isPresented: $analyzing) { AnalyzeSheet(game: $game).quietFocus() }
                if !game.exePath.isEmpty && !game.isInstalled {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Hint("The file is not there. If the game is on an external drive, connect it.", warning: true)
                        Spacer(minLength: 8)
                        Button(checkingFile ? "Checking…" : "Check Again") {
                            checkingFile = true
                            Task { await MissingGames.checkAgain(game); checkingFile = false }
                        }
                        .buttonStyle(QuietButtonStyle(small: true))
                        .disabled(checkingFile)
                        .help("Looks for the file again, for a drive that is connected again")
                    }
                } else if let names = profile.map({ $0.exeNames + ($0.renderers ?? []).compactMap(\.exe) }), !names.isEmpty, game.isInstalled,
                          let file = game.exeURL?.lastPathComponent,
                          !names.contains(where: { $0.caseInsensitiveCompare(file) == .orderedSame }) {
                    Hint("\(profile?.name ?? "This game") normally starts from \(names.joined(separator: " or ")).", warning: true)
                }
            }
            if showsArguments {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("Arguments").font(.system(size: 12)).foregroundStyle(Theme.textSecondary).frame(width: 76, alignment: .leading)
                    LaunchArgumentsField(game: $game, presets: profile?.argPresets ?? [])
                        .help("Passed to the game's .exe, separated by spaces")
                }
                // A store launcher's game is started by the launcher, which builds the game's command line itself. Where
                // the launcher's Wine adds the tile's arguments to it (`argumentsThroughWine`), nothing needs saying.
                if let launcher = StoreLaunchers.launcher(of: game), StoreLaunchers.spec(for: launcher)?.argumentsThroughWine != true {
                    Hint("\(launcher.name) starts this game and decides its arguments: set them in the launcher's own settings for the game. What is typed here is not passed on.")
                }
                // What the app adds for the chosen graphics (profile renderers), so nothing runs unseen.
                if let renderer = game.renderer(for: game.resolvedDriver), let added = renderer.arguments, !added.isEmpty {
                    Hint("Added automatically for \(DriverStore.shared.title(for: game.resolvedDriver)): \(added) (the game's \(renderer.title) renderer).")
                }
            }
        }
        .advancedCard()
    }

    // MARK: Wine setup and Windows PC cards

    private var cards: some View {
        VStack(alignment: .leading, spacing: 10) {
            wineSetupCard
            WindowsPCPanel(game: $game, setupWindows: setupWindowsTitle)
            if ShaderCacheCard.isShown(for: game) { ShaderCacheCard(game: $game) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The setup's Windows version: a custom setup's own, else the shared setups' (64-bit Windows 10, 32-bit Windows 7).
    private var windowsVersionTitle: String {
        if let version = game.windowsVersion.flatMap(WindowsVersion.init(rawValue:)) { return version.title }
        return setupWindowsTitle
    }
    private var setupWindowsTitle: String {
        if let setup = game.wineSetup { return setup.windowsVersion.title }
        return game.prefixKind == .older ? "Windows 7" : "Windows 10"
    }
    private var setupShortName: String {
        if let setup = game.wineSetup { return setup.displayName }
        return game.prefixKind == .older ? "Shared 32-bit" : "Shared 64-bit"
    }

    /// The games in this game's setup (the library in memory, as the Runtimes sheet counts them), this game included.
    private var setupGames: [String] {
        let path = game.prefixURL.standardizedFileURL.path
        let others = GameLibrary.shared.games.filter { $0.id != game.id && $0.prefixURL.standardizedFileURL.path == path }
        return [game.name] + others.map(\.name).sorted()
    }

    private var wineSetupCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: "shippingbox").font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                Text("Wine setup").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).fixedSize()
                Spacer(minLength: 8)
                if game.wineSetup?.isMissing == true {
                    Text("Not found: connect its drive").font(.system(size: 11)).foregroundStyle(Theme.warning)
                } else {
                    let games = setupGames
                    Text("\(games.count) \(games.count == 1 ? "game" : "games") · \(setupWindowsTitle)")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        .help(SeparateSetups.label(for: game) + "\n" + games.joined(separator: ", "))
                }
            }
            setupPicker
            // Full names, then short ones, then icons (with their names as tooltips) as the card gets narrower.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { setupButtons(style: .full) }
                HStack(spacing: 8) { setupButtons(style: .short) }
                HStack(spacing: 8) { setupButtons(style: .icons) }
            }
        }
        .advancedCard()
        .sheet(isPresented: $runtimesOpen) {
            RuntimesSheet(prefix: game.prefixURL, title: game.setupName).themed().quietFocus()
        }
        .sheet(isPresented: $creatingSetup) {
            NewWineSetupSheet(game: game) { setup in
                game.prefixChoice = .custom
                game.wineSetupID = setup.id
            }
            .quietFocus()
        }
    }

    /// "auto", "older", "newer", "custom:<id>", or "new" (opens New Wine Setup…).
    private var setupSelection: Binding<String> {
        Binding {
            if game.source == .xbox, game.wineSetup == nil || XboxSupport.isXboxSetup(game.wineSetup) { return "xbox" }
            if let setup = game.wineSetup { return "custom:\(setup.id)" }
            return game.prefixChoice.map(\.rawValue) ?? "auto"
        } set: { value in
            if value == "new" { creatingSetup = true; return }
            if value == "xbox" {
                game.prefixChoice = .custom
                game.wineSetupID = XboxSupport.xboxSetup().id
            } else if value.hasPrefix("custom:") {
                let id = String(value.dropFirst("custom:".count))
                if game.source == .xbox, let setup = WineSetupStore.lookup(id), !XboxSupport.isXboxSetup(setup),
                   !XboxSupport.confirmCustomSetup(setup) { return }
                game.prefixChoice = .custom
                game.wineSetupID = id
            } else {
                game.prefixChoice = PrefixKind(rawValue: value)
                game.wineSetupID = nil
            }
        }
    }

    /// A setup whose record names its own Wine (the "Old Wine setup" kept for comparisons): not offered here, as a
    /// release build would not have it; the Wine (debug) menu compares Wines instead. A game already in one keeps it.
    private static func debugOnly(_ setup: WineSetup) -> Bool {
        AppUpdate.isDebug && !(setup.wine ?? "").isEmpty
    }

    /// A store launcher's game runs inside the launcher's own setup: shown, not chosen.
    @ViewBuilder private var setupPicker: some View {
        if let launcher = StoreLaunchers.launcher(of: game) {
            Text("\(game.setupName) · \(launcher.name)'s setup")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help("This game was installed by \(launcher.name) and is started through it, inside the launcher's Wine setup. It cannot be moved to another setup.")
        } else {
            freeSetupPicker
        }
    }

    private var freeSetupPicker: some View {
        HStack(spacing: 8) {
            Picker("Wine setup", selection: setupSelection) {
                if game.source == .xbox {
                    // Xbox games: the Xbox games setup or a custom one (asked first), never the shared setups.
                    Text("Xbox games").tag("xbox")
                    let custom = setupStore.setups.filter {
                        (!XboxSupport.isXboxSetup($0) && XboxSupport.setupAllowed($0, xbox: true, except: game.id)
                            && GameInstaller.setupAllowed($0, for: game) && !Self.debugOnly($0)) || (game.wineSetup?.id == $0.id && !XboxSupport.isXboxSetup($0))
                    }
                    if !custom.isEmpty {
                        Divider()
                        ForEach(custom) { Text($0.displayName).tag("custom:\($0.id)") }
                    }
                } else {
                    Text("Automatic — \(game.automaticPrefix.title)").tag("auto")
                    Divider()
                    ForEach(PrefixKind.shared) { Text($0.title).tag($0.rawValue) }
                    // Setups Xbox games use are for Xbox games only (while Xbox is experimental).
                    // A setup made for one game's own installer is offered to that game only.
                    let custom = setupStore.setups.filter {
                        ((XboxSupport.setupAllowed($0, xbox: false, except: game.id) && GameInstaller.setupAllowed($0, for: game)
                            && !Self.debugOnly($0))
                            || game.wineSetup?.id == $0.id)
                    }
                    if !custom.isEmpty {
                        Divider()
                        ForEach(custom) { Text($0.displayName).tag("custom:\($0.id)") }
                    }
                }
                Divider()
                Text("New Wine Setup…").tag("new")
            }
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusEffectDisabled()
            .help("The Windows environment this game runs in. Several games can share one.")
        }
    }

    /// Debug builds: any Wine there is for this game's launches instead of its setup's (WineRuntimes, Game.debugWine).
    /// None first (the setup's own Wine), then the Wines in Application Support, then the app's own.
    /// The setup's own Wine is not listed again.
    @ViewBuilder private var winePicker: some View {
        if let fixed = WineRuntimes.fixedRoot(for: game) {
            HStack(spacing: 8) {
                Text("Wine (debug)").font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize()
                Text("\(WineRuntimes.title(fixed)) · fixed for this program")
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                    .help("This program's own setup runs on this Wine only (its profile); it cannot be moved to another.")
            }
        } else {
            freeWinePicker
        }
    }

    @ViewBuilder private var freeWinePicker: some View {
        let setupRoot = WineRuntimes.root(forPrefix: game.prefixURL)
        let setupPath = setupRoot.standardizedFileURL.path
        let all = WineRuntimes.all().filter { $0.root.standardizedFileURL.path != setupPath }
        let debugWines = all.filter { $0.id != WineRuntimes.appID }
        let releaseWines = all.filter { $0.id == WineRuntimes.appID }
        HStack(spacing: 8) {
            Text("Wine (debug)").font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize()
            Picker("Wine (debug)", selection: Binding(get: { game.debugWine ?? "" },
                                                      set: { game.debugWine = $0.isEmpty ? nil : $0 })) {
                Text("None — the setup's Wine").tag("")
                if !debugWines.isEmpty {
                    Divider()
                    ForEach(debugWines) { Text($0.root.lastPathComponent).tag($0.id).help($0.title) }
                }
                if !releaseWines.isEmpty {
                    Divider()
                    ForEach(releaseWines) { wine in
                        Text("The app's own Wine")
                            .tag(wine.id).help(wine.title)
                    }
                }
                if let chosen = game.debugWine, WineRuntimes.root(chosen) == nil {
                    Text("\(chosen) (not there)").tag(chosen)
                }
            }
            .labelsHidden()
            .fixedSize()
            .focusEffectDisabled()
            .help("Debug builds, for comparisons: run this game on another Wine than its setup's. None runs it on the setup's Wine (\(WineRuntimes.title(setupRoot))).")
            if game.debugWine == nil {
                Text(WineRuntimes.title(setupRoot)).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        if let chosen = game.debugWine {
            if WineRuntimes.root(chosen) == nil {
                Hint("This Wine is not there any more; the game runs on its setup's Wine.", warning: true)
            } else if let own = WineRuntimes.ownSetup(chosen) {
                Hint("Debug: this game runs on this Wine in its own setup “\(own.name)”, as it is: the app changes nothing in that Wine or setup. Choose None to go back.",
                     warning: true)
            } else {
                Hint("Debug: this game runs on this Wine instead of its setup's. Wine brings a setup last used by another Wine version up to its own at the start, so the setup may change. Run an Installer and Runtimes keep the setup's Wine. Choose None to go back."
                     + (game.source == .xbox && chosen == WineRuntimes.appID ? " The app's own Wine has no Xbox modules: an Xbox game will most likely not start on it." : ""),
                     warning: true)
            }
        }
    }

    private enum ButtonStyleWidth { case full, short, icons }

    @ViewBuilder private func setupButtons(style: ButtonStyleWidth) -> some View {
        let icons = style == .icons
        if let onRunInstaller {
            Button(action: onRunInstaller) { label(style == .full ? "Run an Installer…" : "Installer…", "shippingbox.and.arrow.backward", icons) }
                .buttonStyle(QuietButtonStyle())
                .focusEffectDisabled()
                .disabled(engine.isBusy)
                .help("Runs an .exe, .msi or .bat in this game's Wine setup")
            if game.wineSetup?.type != .plain {
                Button { runtimesOpen = true } label: { label("Runtimes…", "square.stack.3d.up", icons) }
                    .buttonStyle(QuietButtonStyle())
                    .focusEffectDisabled()
                    .help("The Windows runtimes in this game's Wine setup (Visual C++, DirectX, …): install or reinstall")
            }
        }
        Button {
            let url = game.prefixURL
            if FileManager.default.fileExists(atPath: url.path) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                Alerts.show("Not created yet", "This Wine setup is created at the game's next launch.", style: .informational)
            }
        } label: { label("Show in Finder", "folder", style != .full) }
        .buttonStyle(QuietButtonStyle())
        .focusEffectDisabled()
        .help("Shows this Wine setup's folder in Finder")
    }

    @ViewBuilder private func label(_ title: String, _ symbol: String, _ icon: Bool) -> some View {
        if icon { Image(systemName: symbol).accessibilityLabel(title) } else { Text(title) }
    }

    /// Notes about the setup, under the cards when there are any.
    @ViewBuilder private var setupHints: some View {
        let installers = SeparateSetups.installers(in: game.prefixURL)
        if !installers.isEmpty {
            Hint("Installed in this Wine setup: " + installers.joined(separator: ", "))
        }
        if let saved, saved.prefixURL.standardizedFileURL != game.prefixURL.standardizedFileURL {
            Hint("The Wine setup takes effect at the next launch. Saves stored in the previous setup stay there.")
            if saved.prefixURL.containsFile(saved.exePath) {
                Hint("This game is installed inside “\(saved.setupName)”. Its files stay there; removing that setup deletes them.",
                     warning: true)
            }
        }
    }
}
