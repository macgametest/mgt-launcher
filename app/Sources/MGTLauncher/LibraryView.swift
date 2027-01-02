import AppKit
import SwiftUI

enum LibraryLayout: String, CaseIterable, Identifiable {
    case large, medium, list

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    /// The layout button's hint.
    var hint: String {
        switch self {
        case .large: return "Large tiles"
        case .medium: return "Small tiles"
        case .list: return "List"
        }
    }
    var symbol: String {
        switch self {
        case .large: return "square.grid.2x2"
        case .medium: return "square.grid.3x3"
        case .list: return "list.bullet"
        }
    }
}

enum LibraryFilter: String, CaseIterable { case installed, all }

struct LibraryView: View {
    @ObservedObject private var library = GameLibrary.shared
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var stores = Stores.shared
    @ObservedObject private var storeLaunchers = StoreLaunchers.shared
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var welcome = Welcome.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage("libraryLayout") private var layout = LibraryLayout.large
    @AppStorage("libraryShows") private var filter = LibraryFilter.installed
    @AppStorage("librarySort") private var sort = LibrarySort.recent
    @AppStorage("librarySortAscending") private var ascending = true
    @ObservedObject private var order = LibraryOrder.shared
    @ObservedObject private var lists = LibraryLists.shared
    /// All Games, Favorites or one list ("", "favorites", "list:<id>"), remembered between starts.
    @AppStorage("libraryList") private var listSelection = ""
    @State private var search = ""
    /// The tab shown: "" is Library, otherwise an installed store launcher's library id (StoreLaunchers).
    @AppStorage("libraryTab") private var tab = ""
    /// The installed store launchers: one tab each, below the toolbar. None: no tab row, the window as it always was.
    /// Built from `tabOrder` itself, so a move (drag or Move Left/Right) redraws the row: an @AppStorage value the body
    /// never reads does not draw the window again.
    private var launchers: [Game] { StoreLaunchers.launchers(in: library.games, order: tabOrder) }
    /// The launcher tabs' saved order.
    @AppStorage(StoreLaunchers.tabOrderKey) private var tabOrder = ""
    private var launcherTab: Game? { tab.isEmpty ? nil : launchers.first { $0.id == tab } }
    /// Measured in snapshots: the toolbar's items side by side, with the window buttons.
    static let minimumWidth: CGFloat = 956

    /// Installed games by default. "All" adds library entries that are not on disk; the rest of what the
    /// user owns stays in the store install windows.
    private var entries: [Game] {
        // A launcher's tab: the launcher first, whatever the sort, then the games it has installed. Search, sort and
        // the tile size act on the tab shown; Library's lists and its installed/all choice do not apply here.
        if let launcher = launcherTab {
            var list = StoreLaunchers.games(of: launcher, in: library.games)
            if !search.isEmpty { list = list.filter { GameSearch.matches($0, search) } }
            let first = search.isEmpty || GameSearch.matches(launcher, search) ? [launcher] : []
            return first + arranged(list)
        }
        // Library: a launcher with a tab and its games show only there.
        let games = launchers.isEmpty ? library.games : library.games.filter { !StoreLaunchers.inLauncherTab($0) }
        // Favorites or a list: its own order (the recording order), every game in it whether installed or not.
        if let picked = lists.games(LibraryLists.Selection(stored: listSelection), from: games) {
            return search.isEmpty ? picked : picked.filter { GameSearch.matches($0, search) }
        }
        var list = games.filter { filter == .all || $0.isInstalled || stores.installs[$0.id] != nil }
        if !search.isEmpty { list = list.filter { GameSearch.matches($0, search) } }
        return arranged(list)
    }

    /// While something is searched: the matches in the tabs not shown, by tab. Library's part is all its
    /// games, whatever list or Installed choice it shows.
    private var otherTabs: [OtherTabMatches] {
        guard !search.isEmpty, !launchers.isEmpty else { return [] }
        var result: [OtherTabMatches] = []
        if launcherTab != nil {
            let games = library.games.filter { !StoreLaunchers.inLauncherTab($0) && GameSearch.matches($0, search) }
            if !games.isEmpty { result.append(OtherTabMatches(id: "", title: "Library", games: arranged(games))) }
        }
        for launcher in launchers where launcher.id != launcherTab?.id {
            let games = ([launcher] + arranged(StoreLaunchers.games(of: launcher, in: library.games))).filter { GameSearch.matches($0, search) }
            if !games.isEmpty { result.append(OtherTabMatches(id: launcher.id, title: StoreLaunchers.tabTitle(launcher), games: games)) }
        }
        return result
    }

    /// Matches per tab for the tab row while something is searched: the tab shown counts what it shows.
    private func tabCounts(_ others: [OtherTabMatches]) -> [String: Int]? {
        guard !search.isEmpty else { return nil }
        var counts = Dictionary(uniqueKeysWithValues: others.map { ($0.id, $0.games.count) })
        counts[launcherTab?.id ?? ""] = entries.count
        return counts
    }

    /// A game of another tab was clicked: that tab opens with the game selected.
    private func go(to tabID: String, _ game: Game) {
        tab = tabID
        state.selectedGameID = game.id
    }

    /// `list` in the toolbar's sort order.
    private func arranged(_ list: [Game]) -> [Game] {
        let byName: (Game, Game) -> Bool = { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        switch sort {
        case .recent:
            return list.sorted { a, b in
                if a.lastPlayed != b.lastPlayed { return (a.lastPlayed ?? .distantPast) > (b.lastPlayed ?? .distantPast) }
                return byName(a, b)
            }
        case .name:
            return list.sorted { ascending ? byName($0, $1) : byName($1, $0) }
        case .added:
            return list.sorted { a, b in
                let x = order.dateAdded(a), y = order.dateAdded(b)
                return ascending ? x < y : x > y
            }
        case .custom:
            return order.customOrder(list)
        case .location:
            let place = { (game: Game) in GameSizes.folder(of: game) ?? "~" }
            return list.sorted { a, b in
                let x = place(a), y = place(b)
                if x != y { return ascending ? x.localizedStandardCompare(y) == .orderedAscending : x.localizedStandardCompare(y) == .orderedDescending }
                return byName(a, b)
            }
        case .size:
            // Biggest first by default; unknown sizes last.
            let sizes = GameSizes.shared
            return list.sorted { a, b in
                let x = sizes.entry(for: a)?.bytes ?? -1, y = sizes.entry(for: b)?.bytes ?? -1
                if x != y { return ascending ? x > y : (x < 0 ? false : y < 0 ? true : x < y) }
                return byName(a, b)
            }
        }
    }

    var body: some View {
        ZStack {
            if welcome.showing {
                // The first launch (and Settings > About > Show Welcome): the whole window is the welcome page.
                WelcomePage().themed().transition(.opacity)
            } else {
                libraryContent.transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: welcome.showing)
        .toolbar(welcome.showing ? .hidden : .visible, for: .windowToolbar)
        .background(Theme.background)
        // The narrowest window still shows the whole toolbar, Add Game included: the title is left out of
        // the toolbar (the Dock, the menu bar and the Window menu name the app) and the width fits every item.
        .frame(minWidth: Self.minimumWidth, minHeight: 560)
        .navigationTitle("MGT Launcher")
        .toolbar(removing: .title)
        .toolbar { toolbarContent }
        .sheet(item: $stores.signInRequest) { SignInSheet(store: $0).quietFocus() }
        .sheet(isPresented: $state.checkGamesOpen) { CheckGamesSheet().quietFocus() }
        .sheet(isPresented: $state.debugRuntimesOpen) {
            let older = (ProcessInfo.processInfo.environment["MGT_SNAPSHOT_OPEN"] ?? "").contains("runtimes32")
            RuntimesSheet(prefix: older ? Paths.olderPrefix : Paths.prefix, title: older ? PrefixKind.older.title : PrefixKind.newer.title)
                .themed().quietFocus()
        }
        .onChange(of: entries.map(\.id), initial: true) { _, _ in state.visibleGames = entries }
        // A launcher's installed games are read when its tab is shown and when a session of it has ended; never at
        // the app's start for a tab that is not shown.
        .onChange(of: launcherTab?.id, initial: true) { _, _ in
            if let launcher = launcherTab { StoreLaunchers.shared.refresh(launcher) }
        }
        .onChange(of: engine.runningGameID) { ended, running in
            guard running == nil, let ended, let game = library.game(ended),
                  let launcher = StoreLaunchers.isLauncher(game) ? game : StoreLaunchers.launcher(of: game) else { return }
            StoreLaunchers.shared.refresh(launcher)
        }
        .onAppear(perform: appeared)
        .onChange(of: engine.requestLogWindow) { _, requested in
            if requested {
                engine.requestLogWindow = false
                openWindow(id: "log")
            }
        }
    }

    private var libraryContent: some View {
        VStack(spacing: 0) {
            if welcome.noSetup && welcome.declined && !welcome.preparing && engine.taskTitle == nil {
                SetupBanner()
            }
            ProfilesBanner()
            // Store launchers (debug builds today): a tab each, below the toolbar; in a launcher's tab one line for
            // its games folder. Without an installed launcher neither is there.
            let others = otherTabs
            if !launchers.isEmpty {
                LauncherTabRow(launchers: launchers, selection: $tab, counts: tabCounts(others))
                    .onChange(of: launchers.map(\.id), initial: true) { _, ids in StoreLaunchers.pruneTabOrder(installed: ids) }
                if let launcher = launcherTab {
                    LauncherGamesFolderLine(launcher: launcher,
                                            hasGames: !StoreLaunchers.games(of: launcher, in: library.games).isEmpty)
                }
            }
            Group {
                if launcherTab == nil, entries.isEmpty, search.isEmpty, listSelection.isEmpty {
                    // No games to show in All Games: what to do first, so a new library is never a blank window.
                    EmptyLibraryView(hiddenCount: filter == .installed ? library.games.count : 0) { filter = .all }
                } else if launcherTab == nil, entries.isEmpty, search.isEmpty, case .list(let id) = LibraryLists.Selection(stored: listSelection) {
                    // An empty list says how to fill it instead of showing nothing.
                    VStack(spacing: 6) {
                        Text("No games in “\(lists.list(id)?.name ?? "this list")” yet")
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                        Text("Right-click a game › Add to List.").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    }
                } else {
                    switch layout {
                    case .large: grid(minimum: 168, maximum: 210, spacing: 22, medium: false, others: others)
                    case .medium: grid(minimum: 96, maximum: 124, spacing: 14, medium: true, others: others)
                    case .list: LibraryList(entries: entries, others: others, noMatch: noMatchText, go: go)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            // Downloads above the status bar, bottom left.
            .overlay(alignment: .bottomLeading) { DownloadsPanel().padding(.leading, 12).padding(.bottom, 8) }
            StatusBar(installedCount: library.games.filter(storeLaunchers.countsAsInstalled).count)
        }
        .themed()
    }

    private func appeared() {
            Launcher.shared.openGameWindow = { id in GameWindows.open(id, with: openWindow) }
            Launcher.shared.openSettingsWindow = { openSettings() }
            SetupPreparation.shared.openWindow = { openWindow(id: "preparing") }
            Launcher.shared.openInstallWindow = { store in openWindow(id: "install-\(store.rawValue)") }
            for problem in library.loadProblems { engine.report(problem) }
            library.linkNewGames()
            Covers.shared.fetchMissingCovers(library: library)
            WineSetupMigration.run(library)
            #if DEBUG
            AutoRun.play = { id, driver in
                // "exe:<path>" tries any executable like a Test Run (nothing saved);
                // with MGT_AUTORUN_SAVE=1 it is added first.
                if id.hasPrefix("exe:") {
                    let exe = URL(fileURLWithPath: String(id.dropFirst(4)))
                    var draft = Game()
                    draft.exePath = exe.path
                    draft.name = Launcher.suggestedName(for: exe)
                    if let driver { draft.driver = driver }
                    if ProcessInfo.processInfo.environment["MGT_AUTORUN_SAVE"] == "1",
                       let added = Launcher.shared.addExecutable(exe, match: library.match(draft)), let game = library.game(added) {
                        AutoRun.note("added \(game.name) as \(game.id) (custom: \(!library.isBundled(game.id)))")
                        return Launcher.shared.play(game, saved: true, driverOverride: driver)
                    }
                    return Launcher.shared.play(draft, saved: false)
                }
                guard let game = library.game(id) else { return false }
                return Launcher.shared.play(game, saved: true, driverOverride: driver)
            }
            AutoRun.openWindow = { id in openWindow(id: id) }
            AutoRun.openValueWindow = { id, value in openWindow(id: id, value: value) }
            #endif
            AppDelegate.openLibrary = { openWindow(id: "library") }
            AutoRun.startIfRequested()
            // The first launch: the welcome page, which offers to prepare the shared setups.
            if Welcome.shared.showAtStart && !AutoRun.isActive { Welcome.shared.show() }
    }

    /// "No match in <tab>." when the tab shown has none but another has.
    private var noMatchText: String? {
        guard !search.isEmpty, entries.isEmpty else { return nil }
        return "No match in \(launcherTab.map(StoreLaunchers.tabTitle) ?? "Library")."
    }

    private func grid(minimum: CGFloat, maximum: CGFloat, spacing: CGFloat, medium: Bool, others: [OtherTabMatches]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let noMatchText {
                    Text(noMatchText).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).padding(.bottom, 14)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum, maximum: maximum), spacing: spacing, alignment: .top)],
                          alignment: .leading, spacing: medium ? 18 : 26) {
                    ForEach(entries) { game in
                        GameTile(game: game, medium: medium, selected: state.selectedGameID == game.id)
                            .arrangeable(game, enabled: sort == .custom, visible: entries)
                    }
                }
                // Matches in the other tabs, smaller; a click opens that tab with the game selected.
                if !others.isEmpty {
                    Text("In other tabs").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                        .padding(.top, entries.isEmpty ? 0 : 28).padding(.bottom, 4)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(others) { group in
                        Text(group.title).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                            .padding(.top, 10).padding(.bottom, 8)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96, maximum: 124), spacing: 14, alignment: .top)],
                                  alignment: .leading, spacing: 18) {
                            ForEach(group.games) { game in
                                GameTile(game: game, medium: true, selected: state.selectedGameID == game.id)
                                    .simultaneousGesture(TapGesture().onEnded { go(to: group.id, game) })
                                    .help("In the \(group.title) tab")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 22)
        }
        // Right-click on empty space: the Add Game menu; a game's own menu wins on its tile.
        .contextMenu { AddGameMenuItems() }
    }

    private func toolbarIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
            .frame(width: 28, height: 24)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.fill))
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Group {
            // The launcher window keeps the system's dark search box: the toolbar draws its own
            // capsule, and FieldStyle's lighter box is for input boxes in the other windows.
            TextField("Search", text: $search)
                .textFieldStyle(.roundedBorder)
                .frame(width: 180)
            // One menu for which games show: installed or all, Favorites, a list. Library only: a
            // launcher's tab shows the launcher and its games.
            if launcherTab == nil { ListMenu(selection: $listSelection, filter: $filter) }
            Menu(sort.title) {
                Picker("Sort", selection: $sort) {
                    ForEach(LibrarySort.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Divider()
                Picker("Direction", selection: $ascending) {
                    Text(sort == .added ? "Oldest First" : "Ascending").tag(true)
                    Text(sort == .added ? "Newest First" : "Descending").tag(false)
                }
                .pickerStyle(.inline)
                .labelsHidden()
                .disabled(!sort.hasDirection)
            }
            .fixedSize()
            .help("Sort by. Custom: drag games, or use Arrange in a game's menu.")
            .onChange(of: sort) { _, value in if value == .added { ascending = false } else if value == .name { ascending = true } }
            EmberSegmented(selection: $layout, options: LibraryLayout.allCases.map { ($0, $0.hint) },
                           symbols: LibraryLayout.allCases.map(\.symbol), compact: true)
                .id(state.theme)
            AddGameMenu()
                .id(state.theme)
                .help("Install from a store, or add an .exe")
            // One Windows program, run once in a Wine setup (RunCommand.swift); also File > Run a Command….
            Button { RunCommandModel.shared.open(with: openWindow) } label: { toolbarIcon("terminal") }
                .buttonStyle(.plain)
                .help("Run a Command (⌥⌘R)")
                .accessibilityLabel("Run a Command")
            // Settings within reach; ⌘, and the app menu still open it too.
            Button { openSettings() } label: { toolbarIcon("gearshape") }
            .buttonStyle(.plain)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
            }
            // The welcome cover comes first; the toolbar waits until it closes.
            .disabled(welcome.showing)
            .quietFocus()
        }
    }
}

/// All Games with nothing to show: the ways to add a game as large buttons, so a new library is never a
/// blank window and Add Game is found even when the toolbar is narrow. `hiddenCount`: library entries that aren't
/// installed (the Installed filter hides them); `showAll` switches the filter to All.
struct EmptyLibraryView: View {
    var hiddenCount: Int
    var showAll: () -> Void
    @ObservedObject private var state = AppState.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text(hiddenCount > 0 ? "No installed games yet" : "No games yet")
                    .font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.text)
                Text("Install a game from a store, or add one that is already on this Mac.")
                    .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
            }
            HStack(spacing: 12) {
                ForEach(Store.offered) { store in
                    Button { openWindow(id: "install-\(store.rawValue)") } label: {
                        VStack(spacing: 8) {
                            StoreIcon(store: store, size: 40)
                            Text(store.title).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text)
                                .lineLimit(1)
                        }
                        .frame(width: 104, height: 92)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surfaceRaised))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.stroke))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Install from \(store.short)")
                }
            }
            HStack(spacing: 10) {
                Button {
                    GameWindows.openAdding(with: openWindow)
                } label: {
                    Label("Add Game (.exe)…", systemImage: "plus")
                }
                .buttonStyle(EmberButtonStyle())
                if HeroicImport.isInstalled {
                    Button("Import from Heroic…") { openWindow(id: "heroic") }
                        .buttonStyle(QuietButtonStyle())
                }
            }
            if hiddenCount > 0 {
                Button("Show the \(hiddenCount) games that aren't installed", action: showAll)
                    .buttonStyle(.link).font(.system(size: 12))
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// No Windows setup yet and the user chose not to prepare one on the welcome page: a quiet line over the
/// library instead of the welcome page at every start. Games still prepare what they need when they start.
struct SetupBanner: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle").foregroundStyle(Theme.ember)
            Text("Windows isn't prepared for games yet. The first game prepares it, or do it now.")
                .font(.system(size: 12)).foregroundStyle(Theme.text)
            Spacer()
            Button("Prepare…") { Welcome.shared.show() }.buttonStyle(QuietButtonStyle(small: true))
        }
        .padding(.horizontal, 24).padding(.vertical, 8)
        .background(Theme.surfaceRaised)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }
}

/// `+ Add Game ▾`: the four ways to add a game.
struct AddGameMenu: View {
    var body: some View {
        Menu {
            AddGameMenuItems()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "plus")
                Text("Add Game")
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Capsule().fill(Theme.ember))
        }
        // As a button: without this macOS 26 shows only the label's plus and text, not the capsule and the arrow.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

struct AddGameMenuItems: View {
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var library = GameLibrary.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Install from GOG…") { openWindow(id: "install-gog") }
            .keyboardShortcut("g", modifiers: [.command, .shift])
        Button("Install from Epic…") { openWindow(id: "install-epic") }
            .keyboardShortcut("e", modifiers: [.command, .shift])
        if Store.amazonEnabled {
            Button("Install from Amazon…") { openWindow(id: "install-amazon") }
        }
        if XboxSupport.available {
            Button("Install from Xbox…") { openWindow(id: "install-xbox") }
        }
        // Games that come as an installer file from their maker (a profile declares it): set apart from the stores.
        // Store launchers (a profile with launcherGames) get a titled group of their own; when all of them are
        // experimental the title says so once, instead of each line.
        let games = GameInstaller.profiles.filter { $0.installer?.launcherGames == nil }
        let launchers = GameInstaller.profiles.filter { $0.installer?.launcherGames != nil }
        let allExperimental = launchers.allSatisfy { $0.installer?.experimental == true }
        if !games.isEmpty {
            Divider()
            ForEach(games) { installerButton($0, markExperimental: true) }
        }
        if !launchers.isEmpty {
            Divider()
            Section(allExperimental ? "Store Launchers (experimental)" : "Store Launchers") {
                ForEach(launchers) { installerButton($0, markExperimental: !allExperimental) }
            }
        }
        Divider()
        Button("Add Game (.exe)…") {
            openWindow(id: "library")
            GameWindows.openAdding(with: openWindow)
        }
        .keyboardShortcut("n", modifiers: .command)
        Button("Import from Heroic…") { openWindow(id: "heroic") }
            .disabled(!HeroicImport.isInstalled)
    }

    private func installerButton(_ profile: BundledProfile, markExperimental: Bool) -> some View {
        let installed = library.game(profile.id)?.isInstalled == true && library.isChecked(profile.id)
        let mark = markExperimental && profile.installer?.experimental == true ? " (experimental)" : ""
        return Button("\(installed ? GameInstaller.installedWord(profile) : "Install") \(profile.name)\(mark)…") {
            openWindow(id: GameInstaller.windowID, value: profile.id)
        }
    }
}

// MARK: Status line

/// The one status of a game: the first match wins.
enum GameStatus: Equatable {
    case running(shown: Bool)
    case installing(String)
    case syncingSaves
    case preparingShaders(String)
    case failed(String)
    case shaderCacheIncomplete
    /// A store launcher's game that is still being downloaded there, or whose folder is gone.
    case launcherInstall(String)
    case notInstalled(String?)
    case played(Date)
    case ready

    @MainActor static func of(_ game: Game) -> GameStatus {
        let engine = Engine.shared, stores = Stores.shared, shaderCache = ShaderCache.shared
        if engine.runningGameID == game.id || Launcher.shared.startingGameID == game.id { return .running(shown: engine.gameWindowShown) }
        // A store launcher's session or one of its games (LauncherSessions): shown as running once a program is seen.
        if LauncherSessions.shared.isRunning(game) || LauncherSessions.shared.isStarting(game) {
            return .running(shown: LauncherSessions.shared.isRunning(game) && !LauncherSessions.shared.isStarting(game))
        }
        if let install = stores.installs[game.id] { return .installing(install.cardText) }
        if Launcher.shared.syncingSaves.contains(game.id) { return .syncingSaves }
        if shaderCache.building[game.id] != nil { return .preparingShaders(shaderCache.buildText[game.id] ?? "Preparing shaders") }
        if let failure = engine.failureNote[game.id] { return .failed(failure) }
        if OfflineShaderBuild.isUnprepared(game) { return .shaderCacheIncomplete }
        if let text = StoreLaunchers.shared.installText(game) { return .launcherInstall(text) }
        if !game.isInstalled {
            return .notInstalled(Launcher.shared.installStores(for: game).first.map(\.store.short))
        }
        if let played = game.lastPlayed { return .played(played) }
        return .ready
    }

    var isWarning: Bool {
        switch self {
        case .failed, .shaderCacheIncomplete: return true
        default: return false
        }
    }
}

struct StatusLine: View {
    var game: Game
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var stores = Stores.shared
    @ObservedObject private var launcher = Launcher.shared
    /// Drawn again when a store launcher's session or its games' programs change.
    @ObservedObject private var launcherSessions = LauncherSessions.shared
    @ObservedObject private var storeLaunchers = StoreLaunchers.shared
    @ObservedObject private var shaderCache = ShaderCache.shared
    /// The tile's "Graphics not prepared" follows the build's files (finding 1).
    @ObservedObject private var graphicsBuild = OfflineShaderBuild.shared

    var body: some View {
        let status = GameStatus.of(game)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                switch status {
                case .running(let shown):
                    Circle().fill(Theme.ember).frame(width: 6, height: 6)
                    Text(shown ? "Running" : "Starting…")
                case .installing(let text):
                    Text(text).lineLimit(2)
                case .syncingSaves:
                    Text("Syncing saves…")
                case .preparingShaders(let text):
                    Text(text).lineLimit(2)
                case .failed(let text):
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.warning)
                    Text(text).foregroundStyle(Theme.warning).lineLimit(2)
                case .shaderCacheIncomplete:
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.warning)
                    Text(OfflineShaderBuild.applies(game) ? "Graphics not prepared" : "Shader cache incomplete").foregroundStyle(Theme.warning)
                case .launcherInstall(let text):
                    Text(text).lineLimit(2)
                case .notInstalled(let store):
                    Text(["Not installed", store].compactMap { $0 }.joined(separator: " · ")).lineLimit(1)
                case .played(let date):
                    TimelineView(.periodic(from: .now, by: 60)) { _ in Text(GameTile.playedText(date)).lineLimit(1) }
                case .ready:
                    Circle().fill(Theme.ready).frame(width: 6, height: 6)
                    Text("Ready")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            if status == .shaderCacheIncomplete {
                Button("Prepare…") { GraphicsPreparationWindow.show(game) }
                    .buttonStyle(QuietButtonStyle())
            }
        }
    }
}

// MARK: Tiles

/// A game's cover in the library (tiles and list rows). A store launcher with a tab colour whose cover is MGT's launcher
/// cover gets that cover drawn in its colour; a cover found or chosen for it, and every game's, show as they are.
struct LibraryCover: View {
    var game: Game
    var compact = false
    @ObservedObject private var covers = Covers.shared
    @AppStorage(StoreLaunchers.tabColorsKey) private var tabColors = ""

    var body: some View {
        if StoreLaunchers.isLauncher(game), covers.showsMadeCover(game),
           let tint = StoreLaunchers.tabColor(of: game.id, in: tabColors) {
            Color.black
                .aspectRatio(Theme.coverAspect, contentMode: .fit)
                .overlay { LauncherCover(title: game.name, icon: covers.launcherIcon(for: game), tint: tint, compact: compact) }
                .clipped()
        } else {
            CoverImage(image: covers.image(for: game), title: game.name, compact: compact)
        }
    }
}

struct GameTile: View {
    var game: Game
    var medium: Bool
    var selected: Bool
    @ObservedObject private var lists = LibraryLists.shared
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var covers = Covers.shared
    @ObservedObject private var drivers = DriverStore.shared
    @ObservedObject private var stores = Stores.shared
    @ObservedObject private var shaderCache = ShaderCache.shared
    @ObservedObject private var graphicsBuild = OfflineShaderBuild.shared
    @State private var hovering = false

    @ObservedObject private var launcher = Launcher.shared
    @ObservedObject private var sessions = LauncherSessions.shared
    private var starting: Bool { launcher.isStarting(game) }
    private var running: Bool { launcher.isRunning(game) || starting }
    private var cacheProgress: Double? { shaderCache.building[game.id] }
    private var install: InstallProgress? { stores.installs[game.id] }
    private var broken: BrokenMark? { GameLibrary.shared.brokenMark(game) }

    var body: some View {
        VStack(alignment: .leading, spacing: medium ? 6 : 9) {
            LibraryCover(game: game)
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(hovering || running ? 0.7 : 0)], startPoint: .center, endPoint: .bottom)
                }
                .overlay {
                    if !medium {
                        if let install {
                            ProgressRing(fraction: install.percent / 100, paused: install.paused)
                        } else if let cacheProgress {
                            ProgressRing(fraction: cacheProgress / 100, paused: false)
                        }
                    }
                }
                .overlay(alignment: .bottom) {
                    if medium, let fraction = install.map({ $0.percent }) ?? cacheProgress {
                        ProgressView(value: fraction, total: 100).tint(Theme.ember).padding(8)
                    }
                }
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 4) {
                        // Same size and corner padding as the gear, so the two line up.
                        FavoriteHeartButton(game: game, onCover: true, revealed: hovering || selected)
                        if medium, GameStatus.of(game).isWarning {
                            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.warning)
                                .help(engine.failureNote[game.id] ?? "Shader cache incomplete")
                        } else if medium, let broken {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).help(broken.line)
                        }
                    }
                    .padding(medium ? 6 : 8)
                }
                .overlay(alignment: .topTrailing) {
                    GameSettingsButton(game: game, onCover: true)
                        .padding(medium ? 6 : 8)
                        .opacity(hovering || selected ? 1 : 0)
                        .allowsHitTesting(hovering || selected)
                        .animation(.easeOut(duration: 0.15), value: hovering || selected)
                }
                // Bottom centre: on the dark fade, clear of the logo most covers have in the middle.
                .overlay(alignment: .bottom) { coverAction.padding(medium ? 7 : 10).focusEffectDisabled() }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: running || selected ? 2 : 1)
                )
                .opacity(game.isInstalled || install != nil ? 1 : 0.5)
                .shadow(color: .black.opacity(0.35), radius: hovering ? 14 : 8, y: hovering ? 8 : 4)
                .scaleEffect(hovering ? 1.015 : 1)
                .animation(.easeOut(duration: 0.15), value: hovering)
                .onHover { hovering = $0 }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { if game.isInstalled && !running { Launcher.shared.play(game, saved: true) } }
                .simultaneousGesture(TapGesture().onEnded { AppState.shared.selectedGameID = game.id })

            if medium {
                Text(game.name.isEmpty ? "Untitled" : game.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
            } else {
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(game.name.isEmpty ? "Untitled" : game.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        StatusLine(game: game)
                        // A store launcher's own tile, first in its tab, says what it is.
                        if StoreLaunchers.isLauncher(game) { DriverBadge(text: "Launcher", warning: false) }
                        if game.shownDriver != .automatic {
                            DriverBadge(text: drivers.badge(for: game.driver), warning: false)
                        }
                        if let broken { DriverBadge(text: "Broken", warning: true).help(broken.line) }
                    }
                    Spacer(minLength: 0)
                    Menu {
                        GameMenuItems(game: game)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("More actions")
                    .accessibilityLabel("Actions for \(game.name)")
                }
            }
        }
        .contextMenu { GameMenuItems(game: game) }
    }

    private var borderColor: Color {
        if running { return Theme.ember }
        if selected { return Theme.ember.opacity(0.7) }
        return hovering ? Theme.fillStrong : Theme.stroke
    }

    /// Play shows on hover; Stop stays while the game runs. Medium tiles also show the status on hover.
    @ViewBuilder private var coverAction: some View {
        if running {
            if medium && !hovering {
                Text(starting ? "Starting…" : "Running")
                    .font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(Theme.ember))
            } else if starting {
                StartingControl(game: game, form: medium ? .stacked : .row).environment(\.colorScheme, .dark)
            } else {
                Button { Launcher.shared.stop(game) } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(EmberButtonStyle())
            }
        } else if let install, hovering || selected {
            // Install, update, verify or repair: the ring shows progress; Cancel (and Pause for downloads) on hover.
            HStack(spacing: 6) {
                if install.paused {
                    Button("Resume") { stores.resumeInstall(game.id) }.buttonStyle(QuietButtonStyle())
                } else if install.canPause {
                    Button("Pause") { stores.pauseInstall(game.id) }.buttonStyle(QuietButtonStyle())
                }
                Button(install.isFirstInstall ? "Cancel" : "Stop") { stores.requestCancel(game.id) }.buttonStyle(QuietButtonStyle())
                    .help("Cancel \(install.verb)")
            }
            .environment(\.colorScheme, .dark)
        } else if hovering, game.isInstalled, install == nil {
            VStack(alignment: .center, spacing: 5) {
                if medium { StatusLine(game: game).environment(\.colorScheme, .dark) }
                Button { Launcher.shared.play(game, saved: true) } label: { Label(StoreLaunchers.startWord(game), systemImage: "play.fill") }
                    .buttonStyle(EmberButtonStyle())
                    .disabled(launcher.playBlocked(game))
            }
        }
    }

    static func playedText(_ date: Date) -> String {
        let seconds = max(0, Date().timeIntervalSince(date))
        switch seconds {
        case ..<60: return "Played just now"
        case ..<3600: return "Played \(Int(seconds / 60))m ago"
        case ..<86_400: return "Played \(Int(seconds / 3600))h ago"
        case ..<(86_400 * 7): return "Played \(Int(seconds / 86_400))d ago"
        case ..<(86_400 * 30): return "Played \(Int(seconds / (86_400 * 7)))w ago"
        default: return "Played \(date.formatted(date: .abbreviated, time: .omitted))"
        }
    }
}

// MARK: Game menu

/// The tile's `⋯` menu and right-click menu.
struct GameMenuItems: View {
    var game: Game
    @AppStorage("librarySort") private var sort = LibrarySort.recent
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var stores = Stores.shared
    @Environment(\.openWindow) private var openWindow

    /// The game as it is saved when an item is chosen: a menu can keep the items it was first made with.
    private var current: Game { GameLibrary.shared.game(game.id) ?? game }

    var body: some View {
        Button(StoreLaunchers.startWord(game)) { Launcher.shared.play(current, saved: true) }
            .disabled(!game.isInstalled || engine.isBusy)
        Button("Test Run") { Launcher.shared.testRun(current) }
            .disabled(!game.isInstalled || engine.isBusy)
        Button("Edit Game…") { GameWindows.open(game.id, with: openWindow) }
        Button("Windows PC…") {
            WindowsPCChooser.shared.gameID = game.id
            openWindow(id: WindowsPCChooser.windowID)
        }
        .help("Choose which Windows PC this game sees")
        Button("Duplicate as Custom") {
            if let copy = GameLibrary.shared.duplicateAsCustom(game.id) { GameWindows.open(copy.id, with: openWindow) }
        }
        .help("A copy of this game with its own settings, to try other settings")
        if sort == .custom { ArrangeMenu(game: game) }
        ListMenuItems(game: game)
        Divider()
        if let install = stores.installs[game.id] {
            Button("Cancel \(install.verb)") { stores.requestCancel(game.id) }
        } else if !game.isInstalled {
            if !game.exePath.isEmpty {
                Button("Check Again") { Task { await MissingGames.checkAgain(game) } }
                    .help("Looks for the game's file again, for a drive that is connected again")
            }
            Button("Install…") { Launcher.shared.showInstall(game) }
        }
        if let store = Launcher.shared.storeName(for: game) {
            Button("Check for Update on \(store)…") { Launcher.shared.checkForUpdate(game) }
                .disabled(!Launcher.shared.canUpdate(game))
                .help(Launcher.shared.canUpdate(game) ? "Downloads only what changed" : "Sign in to \(store) in Settings > Accounts")
            if Launcher.shared.offersVerify(game) {
                Button("Verify and Repair Files") { Launcher.shared.verify(game) }
                    .disabled(!Launcher.shared.canUpdate(game))
            }
        }
        // A game that comes as an installer file from its maker (its profile declares it): its install window from here
        // too, as in the File menu; not while the game runs
        if let profile = GameInstaller.profiles.first(where: { $0.id == game.id || $0.id == game.basedOn }) {
            Button("\(game.isInstalled ? GameInstaller.installedWord(profile) : "Install") \(profile.name)…") {
                openWindow(id: GameInstaller.windowID, value: profile.id)
            }
            .disabled(engine.runningGameID == game.id)
        }
        Button("Show in Finder") { if let url = current.exeURL { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
            .disabled(!game.isInstalled)
        Button("Back Up Saves Now") { Saves.backUp(current, label: "manual") }
        if OfflineShaderBuild.applies(game) {
            Divider()
            Button("Graphics Preparation…") { GraphicsPreparationWindow.show(current) }
        }
        Divider()
        Button("Remove from Library…") { Launcher.shared.remove(game.id) }
    }
}

// MARK: List

/// While something is searched, the matches of one tab that is not shown. `id`: the tab ("" Library).
struct OtherTabMatches: Identifiable {
    let id: String
    let title: String
    let games: [Game]
}

private struct LibraryList: View {
    var entries: [Game]
    var others: [OtherTabMatches] = []
    var noMatch: String?
    var go: (String, Game) -> Void = { _, _ in }
    @ObservedObject private var state = AppState.shared
    @AppStorage("librarySort") private var sort = LibrarySort.recent
    @AppStorage("librarySortAscending") private var ascending = true
    @AppStorage(ListColumnChoice.locationKey) private var showLocation = false
    @AppStorage(ListColumnChoice.sizeKey) private var showSize = false

    var body: some View {
        VStack(spacing: 0) {
            ListColumns(favorite: { Color.clear.frame(height: 1) }, thumbnail: { Color.clear.frame(height: 1) }, name: { Text("Name") }, store: { Text("Store") },
                        graphics: { Text("Graphics") }, status: { Text("Status") }, tested: { Text("Tested") },
                        location: { sortHeader("Location", .location) }, size: { sortHeader("Size", .size) },
                        actions: { Color.clear.frame(height: 1) }, showLocation: showLocation, showSize: showSize)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
                .contextMenu { ListColumnChoice.menu }
                .help("Right-click to choose the columns")
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let noMatch {
                        Text(noMatch).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).padding(.horizontal, 16).padding(.vertical, 10)
                    }
                    ForEach(entries) { game in
                        GameRow(game: game, selected: state.selectedGameID == game.id, showLocation: showLocation, showSize: showSize)
                            .arrangeable(game, enabled: sort == .custom, visible: entries)
                        Divider()
                    }
                    // Matches in the other tabs, under their tab's name; a click opens that tab with the game selected.
                    if !others.isEmpty {
                        Text("In other tabs").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 2)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(others) { group in
                            Text(group.title).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                                .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 4)
                            ForEach(group.games) { game in
                                GameRow(game: game, selected: state.selectedGameID == game.id, showLocation: showLocation, showSize: showSize)
                                    .simultaneousGesture(TapGesture().onEnded { go(group.id, game) })
                                Divider()
                            }
                        }
                    }
                }
            }
            .contextMenu { AddGameMenuItems() }
        }
    }

    /// A header that sorts by its column; a second click turns the order around.
    private func sortHeader(_ title: String, _ column: LibrarySort) -> some View {
        Button {
            if sort == column { ascending.toggle() } else { sort = column; ascending = true }
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if sort == column { Image(systemName: ascending ? "chevron.down" : "chevron.up").font(.system(size: 8, weight: .bold)) }
            }
        }
        .buttonStyle(.plain)
        .help("Sort by \(title.lowercased())")
    }
}

/// Which optional columns the list shows: View › Columns, or right-click the list's header.
enum ListColumnChoice {
    static let locationKey = "listShowsLocation"
    static let sizeKey = "listShowsSize"

    @MainActor @ViewBuilder static var menu: some View {
        Toggle("Location", isOn: Binding(get: { UserDefaults.standard.bool(forKey: locationKey) },
                                         set: { UserDefaults.standard.set($0, forKey: locationKey) }))
        Toggle("Size", isOn: Binding(get: { UserDefaults.standard.bool(forKey: sizeKey) },
                                     set: { UserDefaults.standard.set($0, forKey: sizeKey) }))
        Divider()
        Button("Measure All Sizes") { GameSizes.shared.measureAll() }
            .disabled(GameSizes.shared.measuringAll)
    }
}

private struct ListColumns<F: View, T: View, N: View, S: View, G: View, U: View, E: View, L: View, Z: View, A: View>: View {
    @ViewBuilder var favorite: () -> F
    @ViewBuilder var thumbnail: () -> T
    @ViewBuilder var name: () -> N
    @ViewBuilder var store: () -> S
    @ViewBuilder var graphics: () -> G
    @ViewBuilder var status: () -> U
    @ViewBuilder var tested: () -> E
    @ViewBuilder var location: () -> L
    @ViewBuilder var size: () -> Z
    @ViewBuilder var actions: () -> A
    var showLocation = false
    var showSize = false

    var body: some View {
        HStack(spacing: 14) {
            favorite().frame(width: 22)
            thumbnail().frame(width: 34)
            name().frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
            store().frame(width: 30, alignment: .leading)
            graphics().frame(width: showLocation || showSize ? 168 : 190, alignment: .leading)
            if showLocation { location().frame(minWidth: 110, maxWidth: 210, alignment: .leading) }
            if showSize { size().frame(width: 92, alignment: .leading) }
            status().frame(width: 150, alignment: .leading)
            tested().frame(width: 70, alignment: .leading)
            actions().frame(width: 146, alignment: .trailing)
        }
        .padding(.horizontal, 18)
    }
}

private struct GameRow: View {
    var game: Game
    var selected: Bool
    var showLocation = false
    var showSize = false
    @ObservedObject private var sizes = GameSizes.shared
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var stores = Stores.shared
    @ObservedObject private var covers = Covers.shared
    @ObservedObject private var library = GameLibrary.shared

    @State private var hovering = false
    @ObservedObject private var launcher = Launcher.shared
    /// Drawn again when a store launcher's session or its games' programs change.
    @ObservedObject private var launcherSessions = LauncherSessions.shared

    private var dimmed: Bool { !game.isInstalled && stores.installs[game.id] == nil }

    var body: some View {
        ListColumns(
            favorite: { FavoriteHeartButton(game: game, onCover: false, revealed: hovering || selected) },
            thumbnail: { LibraryCover(game: game, compact: true).clipShape(RoundedRectangle(cornerRadius: 4)) },
            name: { Text(game.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1) },
            store: { StoreTile(store: game.source.store, size: 22) },
            graphics: { Text(graphicsText).font(.system(size: 12)).foregroundStyle(game.driver == .automatic ? Theme.textSecondary : Theme.text).lineLimit(1) },
            status: { StatusLine(game: game) },
            tested: { TestedLabel(game: game) },
            location: { GameLocationText(game: game) },
            size: { GameSizeText(game: game) },
            actions: {
                HStack(spacing: 6) {
                    action
                    GameSettingsButton(game: game, onCover: false)
                        .opacity(hovering || selected ? 1 : 0)
                        .allowsHitTesting(hovering || selected)
                    Menu { GameMenuItems(game: game) } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("More actions")
                        .accessibilityLabel("Actions for \(game.name)")
                }
            },
            showLocation: showLocation, showSize: showSize
        )
        .padding(.vertical, 7)
        .background(selected ? Theme.ember.opacity(0.12) : Color.clear)
        .opacity(dimmed ? 0.55 : 1)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { AppState.shared.selectedGameID = game.id }
        .contextMenu { GameMenuItems(game: game) }
    }

    private var graphicsText: String {
        if game.shownDriver == .automatic {
            return game.isInstalled ? "Automatic · \(Automatic.pick(for: game).title)" : "Automatic"
        }
        return "\(DriverStore.shared.title(for: game.driver)) (changed)"
    }

    @ViewBuilder private var action: some View {
        if launcher.isStarting(game) && !launcher.isRunning(game) {
            StartingControl(game: game, form: .short)
        } else if launcher.isRunning(game) {
            Button("Stop") { Launcher.shared.stop(game) }.buttonStyle(EmberButtonStyle())
        } else if let install = stores.installs[game.id] {
            HStack(spacing: 6) {
                if install.paused {
                    Button("Resume") { stores.resumeInstall(game.id) }.buttonStyle(QuietButtonStyle())
                } else if install.canPause {
                    Button("Pause") { stores.pauseInstall(game.id) }.buttonStyle(QuietButtonStyle())
                }
                Button(install.isFirstInstall ? "Cancel" : "Stop") { stores.requestCancel(game.id) }.buttonStyle(QuietButtonStyle())
                    .help("Cancel \(install.verb)")
            }
        } else if game.isInstalled {
            Button(StoreLaunchers.startWord(game)) { Launcher.shared.play(game, saved: true) }
                .buttonStyle(EmberButtonStyle()).disabled(launcher.playBlocked(game))
        } else {
            Button("Install") { Launcher.shared.showInstall(game) }.buttonStyle(QuietButtonStyle())
        }
    }
}

/// The profile's tested status as one word; a dash for games MGT has no result for.
struct TestedLabel: View {
    var game: Game
    @ObservedObject private var library = GameLibrary.shared

    var body: some View {
        if let mark = library.brokenMark(game) {
            Text("Broken").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.warning).help(mark.line)
        } else if game.startsThrough == nil, let status = library.profile(for: game)?.status, status != .untested, status != .custom {
            Text(status == .testedKnownIssues ? "Issues" : status.label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(status == .testedKnownIssues ? Theme.warning : Theme.ready)
        } else {
            Text("—").foregroundStyle(Theme.textSecondary)
        }
    }
}

// MARK: Status bar

private struct StatusBar: View {
    var installedCount: Int
    @ObservedObject private var engine = Engine.shared
    /// An open launcher counts from its start, before a program of it is seen.
    @ObservedObject private var launcherSessions = LauncherSessions.shared
    @Environment(\.openWindow) private var openWindow

    /// "1 game · 1 launcher · 12 processes" next to Stop All; a warning when only Wine's helpers are left over.
    @ViewBuilder private var processSummary: some View {
        let count = engine.wineProcessCount
        let processes = count == 1 ? "1 process" : "\(count) processes"
        if engine.wineLeftovers {
            Label("No game · \(processes) left over", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11)).foregroundStyle(Theme.warning).lineLimit(1)
                .help(StopAllGames.help)
        } else if count > 0 {
            let running = RunningNow.current.summary
            Text(running.isEmpty ? processes : "\(running) · \(processes)")
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                .help(StopAllGames.help)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            VersionBadge()
            DownloadsBadge()
            if engine.taskTitle != nil || engine.runningGameID != nil {
                ProgressView().controlSize(.mini)
            }
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(text)
            Spacer()
            processSummary
            // Always shown: a hung program may not be found, and the button still cleans up every setup.
            Button(engine.wineLeftovers ? "Clean Up" : "Stop All") {
                StopAllGames.confirm()
            }
            .buttonStyle(QuietButtonStyle(destructive: engine.wineLeftovers))
            .help(StopAllGames.help)
            Button {
                openWindow(id: "log")
            } label: {
                HStack(spacing: 5) {
                    Text("Log")
                    if engine.unseenErrors > 0 {
                        Text("\(engine.unseenErrors)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Theme.error))
                    }
                }
            }
            .buttonStyle(QuietButtonStyle())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(Theme.surfaceRaised)
        .overlay(alignment: .top) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }

    private var text: String {
        if engine.taskTitle == nil && engine.runningGameID == nil && engine.status.isEmpty {
            return "\(installedCount) game\(installedCount == 1 ? "" : "s") installed"
        }
        return engine.status
    }
}

/// The favorite heart on a cover or list row (a heart since 2026-11-16, the star looked like a badge): a
/// favorite's filled heart in the theme colour always shows and removes it; an outline heart shows on the hovered or
/// selected tile or row only, like the gear, and adds it.
struct FavoriteHeartButton: View {
    var game: Game
    var onCover: Bool
    /// The tile or row is hovered or selected.
    var revealed: Bool
    @ObservedObject private var lists = LibraryLists.shared

    var body: some View {
        let favorite = lists.isFavorite(game.id)
        Button { lists.toggleFavorite(game.id) } label: {
            Image(systemName: favorite ? "heart.fill" : "heart")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(favorite ? Theme.ember : (onCover ? Color.white : Theme.textSecondary))
                .symbolEffect(.bounce, value: favorite)
                .frame(width: onCover ? 26 : 22, height: onCover ? 26 : 22)
                .background { if onCover { Circle().fill(.black.opacity(0.55)) } }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .opacity(favorite || revealed ? 1 : 0)
        .allowsHitTesting(favorite || revealed)
        .animation(.easeOut(duration: 0.15), value: revealed)
        .help(favorite ? "Remove from Favorites" : "Add to Favorites")
        .accessibilityLabel(favorite ? "Remove \(game.name) from Favorites" : "Add \(game.name) to Favorites")
    }
}

/// Opens the game's window (same as Edit Game…). Shown on the hovered or selected tile or row only.
struct GameSettingsButton: View {
    var game: Game
    /// On a cover: a small round button with a dark backing so it reads on bright art.
    var onCover: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button { GameWindows.open(game.id, with: openWindow) } label: {
            Image(systemName: "gearshape.fill")
                .font(.system(size: onCover ? 12 : 12, weight: .semibold))
                .foregroundStyle(onCover ? Color.white : Theme.textSecondary)
                .frame(width: onCover ? 26 : 22, height: onCover ? 26 : 22)
                // A quiet dark circle like the heart's: only Play stands out on the cover (it
                // replaces an earlier themed circle).
                .background { if onCover { Circle().fill(.black.opacity(0.55)) } }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help("Game Settings")
        .accessibilityLabel("Settings for \(game.name)")
    }
}

enum StopAllGames {
    /// What runs, in words: "Running: Hogwarts Legacy. Open: Rockstar Games Launcher. 11 Wine helper processes."
    /// Games and launchers by their names, other programs by their .exe.
    @MainActor static var help: String {
        let engine = Engine.shared
        let count = engine.wineProcessCount
        let action = "Stops every game, launcher and Windows program started by MGT Launcher (Option-click skips the question; Game › Stop All, ⌥⇧⌘K, never asks)."
        guard count > 0 else { return "Nothing is running. " + action }
        let running = engine.runningGameID.flatMap { GameLibrary.shared.game($0) }
        let list = RunningNow.current.list
        let helpers = max(0, count - engine.sortedPrograms.programCount)
        let helperText = helpers == 1 ? "1 Wine helper process" : "\(helpers) Wine helper processes"
        guard let list else {
            let closed = running.map { "\($0.name) has closed, but " } ?? "No game is running, but "
            return closed + "\(helperText) \(helpers == 1 ? "is" : "are") still running. " + (engine.wineLeftovers ? "Clean Up stops them." : action)
        }
        return list + (helpers > 0 ? " \(helperText). " : " ") + action
    }

    /// Asks first when a game or program runs (Option-click skips it); leftovers alone or nothing found: no question.
    @MainActor static func confirm() {
        let engine = Engine.shared
        // The count the app keeps up to date in the background (every 3 s): no process scan before the question.
        let count = engine.wineProcessCount
        let now = RunningNow.current
        let somethingToLose = !engine.wineProgramNames.isEmpty || engine.runningGameID != nil || now.hasUnsaved || now.onlyLaunchers
        if count > 0 && somethingToLose && !NSEvent.modifierFlags.contains(.option) {
            // A program seen only by its command line (not sorted yet) is asked about too.
            let message = now.stopMessage.isEmpty ? "Stop all games? Unsaved progress is lost." : now.stopMessage
            let answer = Alerts.show(now.title, message, buttons: ["Stop All", "Cancel"])
            guard answer == 0 else { return }
        }
        engine.stopAllGames()
    }
}

/// Arrange (Custom order): moves the game within what the library shows now.
struct ArrangeMenu: View {
    var game: Game
    @ObservedObject private var state = AppState.shared

    var body: some View {
        let order = LibraryOrder.shared, visible = state.visibleGames
        Menu("Arrange") {
            Button("Move to Beginning") { order.move(game.id, .beginning, visible: visible) }
                .disabled(!order.canMove(game.id, .beginning, visible: visible))
            Button("Move Up") { order.move(game.id, .up, visible: visible) }
                .disabled(!order.canMove(game.id, .up, visible: visible))
            Button("Move Down") { order.move(game.id, .down, visible: visible) }
                .disabled(!order.canMove(game.id, .down, visible: visible))
            Button("Move to End") { order.move(game.id, .end, visible: visible) }
                .disabled(!order.canMove(game.id, .end, visible: visible))
        }
    }
}

private extension View {
    /// Custom order: drag this game and drop it on another to place it in front of that one.
    @ViewBuilder func arrangeable(_ game: Game, enabled: Bool, visible: [Game]) -> some View {
        if enabled {
            draggable(game.id)
                .dropDestination(for: String.self) { ids, _ in
                    guard let id = ids.first, id != game.id else { return false }
                    withAnimation(.easeInOut(duration: 0.2)) { LibraryOrder.shared.place(id, before: game.id, visible: visible) }
                    return true
                }
        } else {
            self
        }
    }
}


// MARK: Favorites and lists

/// Asks for a list name in a small alert; nil when cancelled.
@MainActor
func askListName(title: String, initial: String = "") -> String? {
    let alert = NSAlert.themed()
    alert.messageText = title
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.stringValue = initial
    field.placeholderString = "For example: OpenGL video"
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? nil : name
}

/// The toolbar's choice of what the library shows: All Games, Favorites or one of the user's lists.
private struct ListMenu: View {
    static func shortened(_ title: String) -> String { title.count > 18 ? String(title.prefix(17)) + "…" : title }

    @Binding var selection: String
    /// Installed or all games when no list is chosen (the Installed | All control lives in this menu).
    @Binding var filter: LibraryFilter
    @ObservedObject private var lists = LibraryLists.shared

    private var current: LibraryLists.Selection { LibraryLists.Selection(stored: selection) }

    private var title: String {
        if current == .everything { return filter == .installed ? "Installed" : "All Games" }
        return lists.title(current)
    }

    @ViewBuilder private func item(_ name: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { if checked { Label(name, systemImage: "checkmark") } else { Text(name) } }
    }

    var body: some View {
        Menu {
            item("Installed Games", checked: current == .everything && filter == .installed) {
                selection = LibraryLists.Selection.everything.stored; filter = .installed
            }
            item("All Games", checked: current == .everything && filter == .all) {
                selection = LibraryLists.Selection.everything.stored; filter = .all
            }
            Divider()
            item("Favorites", checked: current == .favorites) { selection = LibraryLists.Selection.favorites.stored }
            if !lists.lists.isEmpty {
                Divider()
                ForEach(lists.lists) { list in
                    item(list.name, checked: current == .list(list.id)) { selection = LibraryLists.Selection.list(list.id).stored }
                }
            }
            Divider()
            Button("New List…") {
                // An empty list would show an empty grid: the current view stays, and a note says how to fill it.
                if let name = askListName(title: "New list") {
                    lists.createList(named: name)
                    let note = "List “\(name)” created. Right-click a game › Add to List."
                    Engine.shared.status = note
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                        if Engine.shared.status == note { Engine.shared.status = "Ready." }
                    }
                }
            }
            if case .list(let id) = current, let list = lists.list(id) {
                Button("Rename “\(list.name)”…") {
                    if let name = askListName(title: "Rename list", initial: list.name) { lists.rename(id, to: name) }
                }
                Button("Delete “\(list.name)”") {
                    lists.delete(id)
                    selection = LibraryLists.Selection.everything.stored
                }
            }
        } label: {
            // A long list name is shortened, so the toolbar keeps its width and Add Game stays in it.
            Label(Self.shortened(title), systemImage: current == .everything ? "square.grid.2x2" : current == .favorites ? "heart" : "list.bullet")
                .labelStyle(.titleAndIcon)
        }
        .fixedSize()
        .help("Which games show: installed or all, your favorites, or one of your lists: \(title)")
        // A list deleted elsewhere falls back to All Games.
        .onAppear { if case .list(let id) = current, lists.list(id) == nil { selection = "" } }
    }
}

/// Favorites and list entries in a game's menus (right-click and ⋯).
struct ListMenuItems: View {
    var game: Game
    @ObservedObject private var lists = LibraryLists.shared
    @AppStorage("libraryList") private var listSelection = ""

    var body: some View {
        Button(lists.isFavorite(game.id) ? "Remove from Favorites" : "Add to Favorites") { lists.toggleFavorite(game.id) }
        Menu("Add to List") {
            // A check mark shows the lists the game is in; choosing one of those takes it out again.
            ForEach(lists.lists) { list in
                Button {
                    if lists.contains(list.id, game.id) { lists.remove(game.id, from: list.id) } else { lists.add(game.id, to: list.id) }
                } label: {
                    if lists.contains(list.id, game.id) { Label(list.name, systemImage: "checkmark") } else { Text(list.name) }
                }
            }
            if !lists.lists.isEmpty { Divider() }
            Button("New List…") {
                if let name = askListName(title: "New list with \(game.name)") { lists.createList(named: name, with: game.id) }
            }
        }
        if case .list(let id) = LibraryLists.Selection(stored: listSelection), let list = lists.list(id), list.games.contains(game.id) {
            Button("Move Up in “\(list.name)”") { lists.move(game.id, in: id, by: -1) }
                .disabled(!lists.canMove(game.id, in: id, by: -1))
            Button("Move Down in “\(list.name)”") { lists.move(game.id, in: id, by: 1) }
                .disabled(!lists.canMove(game.id, in: id, by: 1))
            Button("Remove from “\(list.name)”") { lists.remove(game.id, from: id) }
        }
    }
}
