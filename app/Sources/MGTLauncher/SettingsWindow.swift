import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Settings window (⌘,). It replaces the Options panel, the Drivers window and the Accounts menu.
struct SettingsWindow: View {
    @ObservedObject private var state = AppState.shared

    var body: some View {
        TabView(selection: $state.settingsTab) {
            ForEach(SettingsTab.allCases) { tab in
                content(tab)
                    .tabItem { Label(tab.title, systemImage: tab.symbol) }
                    .tag(tab)
            }
        }
        .frame(width: 720, height: 640)
    }

    @ViewBuilder private func content(_ tab: SettingsTab) -> some View {
        switch tab {
        case .general: GeneralSettings()
        case .accounts: AccountsSettings()
        case .graphics: GraphicsSettings()
        case .storage: StorageSettings()
        case .about: AboutSettings()
        }
    }
}

private struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
        }
        .defaultScrollAnchor(Self.snapshotBottom ? .bottom : .top)
        .background(Theme.background)
    }

    /// Snapshots only: MGT_SNAPSHOT_OPEN with "settings-bottom" shows the end of the page (Wine setups).
    private static var snapshotBottom: Bool {
        #if DEBUG
        return (ProcessInfo.processInfo.environment["MGT_SNAPSHOT_OPEN"] ?? "").contains("settings-bottom")
        #else
        return false
        #endif
    }
}

private struct SettingsGroup<Content: View>: View {
    var title: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.system(size: 11, weight: .bold)).kerning(0.5).foregroundStyle(Theme.textSecondary)
            VStack(spacing: 0) { content() }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.stroke))
        }
    }
}

private struct SettingsRow<Trailing: View>: View {
    var title: String
    var detail: String?
    var tag: String?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                    if let tag {
                        Text(tag)
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.warning)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .overlay(Capsule().strokeBorder(Theme.warning.opacity(0.6)))
                    }
                }
                if let detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct VersionText: View {
    var text: String
    var body: some View {
        Text(text).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.textSecondary)
    }
}

// MARK: General

private struct GeneralSettings: View {
    @ObservedObject private var state = AppState.shared
    @AppStorage("logDetail") private var detail = LogDetail.normal.rawValue
    @AppStorage("openLogOnFailure") private var openOnFailure = true
    @AppStorage("metalHUD") private var metalHUD = false
    @AppStorage(StopGame.hotKeySetting) private var stopGameHotKey = true
    @AppStorage("cleanUpLeftovers") private var cleanUpLeftovers = true
    @AppStorage(AppIcon.settingKey) private var themedIcon = true

    var body: some View {
        SettingsPage {
            SettingsGroup(title: "Appearance") {
                SettingsRow(title: "Appearance") {
                    EmberSegmented(selection: $state.appearance, options: AppAppearance.allCases.map { ($0, $0.title) })
                }
                Divider()
                SettingsRow(title: "Theme") {
                    ThemeSwatches(selection: $state.theme)
                }
                Divider()
                SettingsRow(title: "Match the Dock icon to the theme") {
                    Toggle("", isOn: $themedIcon).labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.ember)
                        .onChange(of: themedIcon) { _, _ in AppIcon.apply() }
                }
                .help("The icon in Finder and Launchpad always stays Ocean, the default theme.")
            }
            SettingsGroup(title: "Games") {
                SettingsRow(title: "Show Metal HUD", detail: "For every game without its own choice (its window, Display). Uses your Metal HUD settings if this Mac has them.") {
                    Toggle("", isOn: $metalHUD).labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.ember)
                }
                MetalHUDFileRow(enabled: metalHUD)
                Divider()
                SettingsRow(title: "Stop the running game with ⌥⌘K", detail: "Works anywhere while a game runs, also from inside a full-screen game. Stops it at once, without a question. Game › Stop All is ⌥⇧⌘K.") {
                    Toggle("", isOn: $stopGameHotKey).labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.ember)
                        .onChange(of: stopGameHotKey) { _, _ in StopGameHotKey.shared.update() }
                }
                Divider()
                SettingsRow(title: "Clean up after games", detail: "When a game has closed and only Wine's own processes are left running, stop them after 15 seconds. Turn off to look at them, for example while testing a game.") {
                    Toggle("", isOn: $cleanUpLeftovers).labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.ember)
                }
            }
            SettingsGroup(title: "Logging") {
                // The settings stay here; the files (folder, limit, Trim and Clean) are in Wine and Storage, one click away.
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Log detail").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                        HStack(spacing: 6) {
                            Text(LogDetail(rawValue: detail)?.hint ?? "").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Log Files ›") {
                                state.settingsScrollTarget = "logs"
                                state.settingsTab = .storage
                            }
                            .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.ember)
                            .fixedSize()
                            .help("Opens Wine and Storage at Logs: the Logs folder, how much is kept, Trim and Clean")
                        }
                    }
                    Spacer(minLength: 8)
                    EmberSegmented(selection: $detail, options: LogDetail.allCases.map { ($0.rawValue, $0.title) }, compact: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider()
                SettingsRow(title: "Open log when a game fails") {
                    Toggle("", isOn: $openOnFailure).labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.ember)
                }
            }
        }
    }
}

// MARK: Wine and Storage

/// Wine setups, shader caches and logs: where they are and how much space they take (Settings › Wine and Storage).
private struct StorageSettings: View {
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var shaderCaches = SharedCacheList.shared
    @ObservedObject private var logs = LogsState.shared
    @Environment(\.openWindow) private var openWindow
    @AppStorage(LogLimits.settingKey) private var logLimit = LogLimits.defaultMB

    private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private var limitDetail: String {
        let used = logs.bytes.map { "Logs use \(Self.size($0)). " } ?? ""
        return used + "Over the limit, Trim and Clean appear here. One game's log stops at \(LogLimits.title(LogLimits.sessionBytes >> 20))."
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SettingsGroup(title: "Space used") { StorageBar() }
                    SettingsGroup(title: "Wine setups") { WindowsSetupsList() }
                    SettingsGroup(title: "Shader cache") {
                        SettingsRow(title: "MGT Cache", detail: (shaderCaches.root.path as NSString).abbreviatingWithTildeInPath) {
                            Button("Change…") { shaderCaches.changeFolder() }.buttonStyle(QuietButtonStyle()).fixedSize()
                                .disabled(shaderCaches.deleting)
                                .help("Chooses another folder for the games that use MGT Cache. Nothing is moved: they prepare their shaders again there.")
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([shaderCaches.root]) }
                                .buttonStyle(QuietButtonStyle()).fixedSize().disabled(!ShaderCaches.isRoot(shaderCaches.root))
                            Button("Manage MGT Cache…") { openWindow(id: ShaderCacheWindow.windowID) }.buttonStyle(QuietButtonStyle()).fixedSize()
                                .help("Opens the Shader Cache window: every cache in MGT Cache, with delete buttons")
                        }
                    }
                    SettingsGroup(title: "Logs") { logRows }
                        .id("logs")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
            }
            .background(Theme.background)
            .onAppear {
                logs.measure()
                scroll(proxy)
            }
            .onChange(of: state.settingsScrollTarget) { _, _ in scroll(proxy) }
        }
    }

    @ViewBuilder private var logRows: some View {
        SettingsRow(title: "Keep logs up to", detail: limitDetail) {
            EmberSegmented(selection: $logLimit, options: LogLimits.choicesMB.map { ($0, LogLimits.title($0)) }, compact: true)
        }
        .onChange(of: logLimit) { _, _ in
            Engine.pruneSessions()
            logs.measure()
        }
        Divider()
        SettingsRow(title: "Logs folder", detail: (Paths.logs.path as NSString).abbreviatingWithTildeInPath) {
            Button("Change…") { logs.changeFolder() }.buttonStyle(QuietButtonStyle()).fixedSize()
                .help("Chooses another folder for MGT Launcher's logs. Nothing is moved.")
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Paths.logs]) }
                .buttonStyle(QuietButtonStyle()).fixedSize()
            Button("Show Log…") { openWindow(id: "log") }.buttonStyle(QuietButtonStyle()).fixedSize()
                .help("Opens the Log window (⌘L): each game's log and MGT Launcher's own")
        }
        if logs.isOver || logs.busy != nil {
            Divider()
            HStack(spacing: 10) {
                if let busy = logs.busy {
                    Text(busy).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                } else {
                    Label("Logs use \(Self.size(logs.bytes ?? 0)), more than the \(LogLimits.title(logLimit)) you set.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.error)
                }
                Spacer(minLength: 8)
                Button("Trim") { logs.trim() }.buttonStyle(QuietButtonStyle()).fixedSize().disabled(logs.busy != nil)
                    .help("Deletes the oldest logs until they are under the limit. The newest game log and trace stay.")
                Button("Clean…") { logs.clean() }.buttonStyle(QuietButtonStyle()).fixedSize().disabled(logs.busy != nil)
                    .help("Deletes all logs except MGT Launcher's own, after a question")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Theme.error.opacity(0.08))
        }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let target = state.settingsScrollTarget else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            withAnimation { proxy.scrollTo(target, anchor: .top) }
            state.settingsScrollTarget = nil
        }
    }
}

/// One bar of what MGT Launcher uses: Wine setups, shader caches, logs and the rest, from the last measurement.
private struct StorageBar: View {
    @ObservedObject private var usage = StorageUsage.shared

    private static func color(_ part: StorageUsage.Part) -> Color {
        switch part {
        case .wineSetups: return Theme.ember
        case .shaderCache: return Color(nsColor: .systemBlue)
        case .logs: return Color(nsColor: .systemPurple)
        case .other: return Color(nsColor: .systemGray)
        }
    }

    private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private var when: String {
        if usage.waitingForGame { return "Measures when the game has ended" }
        if usage.isRefreshing { return "Measuring… \(StorageUsage.Part.allCases.count - usage.measuring.count + 1) of \(StorageUsage.Part.allCases.count)" }
        guard let measured = usage.measured else { return "Not measured yet" }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        let text = formatter.string(from: measured)
        return "Measured " + (text.hasPrefix("Today") || text.hasPrefix("Yesterday") ? text.lowercasedFirst : text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Text(usage.total.map { "MGT Launcher uses \(Self.size($0))" } ?? "Space used")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                Text(when).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 8)
                Button(usage.isRefreshing ? "Measuring…" : "Refresh") { usage.refresh() }
                    .buttonStyle(QuietButtonStyle()).fixedSize()
                    .help(usage.isRefreshing ? "Stops measuring" : "Measures again in the background; nothing waits for it. Waits while a game runs.")
            }
            GeometryReader { geometry in
                let total = max(usage.total ?? 0, 1)
                HStack(spacing: 2) {
                    ForEach(StorageUsage.Part.allCases) { part in
                        if let bytes = usage.parts[part], bytes > 0 {
                            Rectangle().fill(Self.color(part))
                                .opacity(usage.away.contains(part) || usage.measuring.contains(part) ? 0.35 : 1)
                                .frame(width: max(3, geometry.size.width * CGFloat(bytes) / CGFloat(total)))
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 12)
            .background(Theme.fill)
            .clipShape(Capsule())
            HStack(spacing: 16) {
                ForEach(StorageUsage.Part.allCases) { part in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(Self.color(part)).frame(width: 9, height: 9)
                        Text(part.title).font(.system(size: 11)).foregroundStyle(Theme.text)
                        Text(usage.parts[part].map { Self.size($0) + (usage.away.contains(part) ? " (disk not connected)" : "") } ?? "–")
                            .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).monospacedDigit()
                    }
                }
            }
        }
        .padding(14)
    }
}

// MARK: Accounts

private struct AccountsSettings: View {
    @ObservedObject private var stores = Stores.shared
    @ObservedObject private var installFolders = InstallFolders.shared
    @AppStorage("syncCloudSaves") private var syncSaves = true
    @State private var signIn: Store?

    var body: some View {
        SettingsPage {
            SettingsGroup(title: "Stores") {
                ForEach(Store.offered) { store in
                    if store != Store.offered.first { Divider() }
                    // Account on the title line, the install folder on a line of its own: Forget /
                    // Change… belong to the folder, not to the sign-in.
                    HStack(alignment: .top, spacing: 10) {
                        StoreIcon(store: store, size: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(store.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                                Spacer()
                                if stores.user(store) != nil {
                                    Button("Sign Out") { stores.signOut(store) }.buttonStyle(QuietButtonStyle())
                                } else {
                                    Button("Sign In…") { signIn = store }.buttonStyle(QuietButtonStyle())
                                }
                            }
                            if store == .xbox {
                                Text("Microsoft can stop it working at any time.")
                                    .font(.system(size: 11)).foregroundStyle(Theme.warning)
                                    .lineLimit(1).truncationMode(.tail)
                            }
                            Group {
                                if let user = stores.user(store) { SignedInName(name: user) } else { Text("Not signed in") }
                            }
                            .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                            .lineLimit(1).truncationMode(.tail)
                            Divider().padding(.top, 6).padding(.bottom, 4)
                            installFolderLine(store)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
            }
            SettingsGroup(title: "Cloud saves") {
                SettingsRow(title: "Sync Epic cloud saves", detail: "Before launch and after quitting, for Epic games that support it.") {
                    Toggle("", isOn: $syncSaves).labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.ember)
                }
            }
            CoverSourceSettings()
        }
        .sheet(item: $signIn) { SignInSheet(store: $0).quietFocus() }
    }

    /// The store's default install folder (InstallFolders), with its own small buttons.
    @ViewBuilder private func installFolderLine(_ store: Store) -> some View {
        let folder = installFolders.folder(for: store)
        let missing = folder.flatMap { InstallFolders.missingDrive($0) }
        HStack(spacing: 6) {
            Image(systemName: missing == nil ? "folder" : "exclamationmark.triangle")
                .font(.system(size: 11)).foregroundStyle(missing == nil ? Theme.textSecondary : Theme.warning)
            Text("Default install folder").font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize()
            Group {
                if let folder {
                    Text(missing.map { "\($0) not connected · \(InstallFolders.shortPath(folder))" } ?? InstallFolders.shortPath(folder))
                        .foregroundStyle(missing == nil ? Theme.text : Theme.warning)
                        .help(folder.path)
                } else {
                    Text("Not set · asked at each install").foregroundStyle(Theme.textSecondary)
                }
            }
            .font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if folder != nil {
                Button("Change…") { chooseInstallFolder(store) }
                    .buttonStyle(QuietButtonStyle(small: true))
                    .help("Where new \(store.short) games are installed. Each game gets its own folder inside it.")
                Button("Forget") { installFolders.forget(store) }
                    .buttonStyle(QuietButtonStyle(small: true))
                    .help("\(store.short) installs ask for a folder again. Nothing on disk changes.")
            } else {
                Button("Choose…") { chooseInstallFolder(store) }
                    .buttonStyle(QuietButtonStyle(small: true))
                    .help("Where new \(store.short) games are installed. Each game gets its own folder inside it.")
            }
        }
    }

    private func chooseInstallFolder(_ store: Store) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Use This Folder"
        panel.message = "Where new \(store.title) games are installed. Each game gets its own folder inside it."
        panel.directoryURL = installFolders.folder(for: store) ?? Launcher.shared.defaultInstallFolder()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        installFolders.set(url, for: store)
    }
}

/// SteamGridDB, a cover source after GOG and Epic (in place of Steam), with the user's own API key. The key is shown only as
/// "saved"; the field takes a new one.
private struct CoverSourceSettings: View {
    @State private var hasKey = SteamGridDB.hasKey
    @State private var entry = ""
    @State private var note: String?
    @State private var checking = false

    var body: some View {
        SettingsGroup(title: "Covers") {
            SettingsRow(title: "SteamGridDB",
                        detail: hasKey ? "Key saved. Covers for games that are on neither GOG nor Epic come from SteamGridDB."
                                       : "Optional. For covers of games that are on neither GOG nor Epic: sign in at SteamGridDB with Steam, create an API key, and paste it here.") {
                if hasKey {
                    Button("Remove Key") { SteamGridDB.removeKey(); hasKey = false; note = nil }.buttonStyle(QuietButtonStyle())
                } else {
                    Button("Get a Key…") { NSWorkspace.shared.open(SteamGridDB.keyPage) }.buttonStyle(QuietButtonStyle())
                }
            }
            Divider()
            HStack(spacing: 8) {
                SecureField(hasKey ? "Paste a new key to replace it" : "API key", text: $entry)
                    .textFieldStyle(.mgt).font(.system(size: 12, design: .monospaced))
                Button(checking ? "Checking…" : "Save") { save() }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(checking || entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            if let note {
                Text(note).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.bottom, 10)
            }
        }
    }

    private func save() {
        let key = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        checking = true
        note = nil
        Task {
            let result = await SteamGridDB.check(key)
            checking = false
            switch result {
            case .refused:
                note = "SteamGridDB did not accept this key. Check that it was copied whole."
            case .works, .unreachable:
                do {
                    try SteamGridDB.saveKey(key)
                    hasKey = true
                    entry = ""
                    note = result == .works ? "Key saved and working." : "Key saved. SteamGridDB could not be reached to check it."
                } catch {
                    note = "The key could not be saved: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: Graphics

private struct GraphicsSettings: View {
    @ObservedObject private var drivers = DriverStore.shared
    @ObservedObject private var library = GameLibrary.shared
    @AppStorage(NewGameGraphics.key) private var newGames = DriverChoice.automatic.rawValue

    private var ruleText: String {
        var parts: [String] = []
        if Automatic.usesD3DMetal {
            parts.append("64-bit DirectX 11 and 12 games get \(drivers.title(for: .d3dMetal))")
            if GraphicsRuntime.hasMGTDXMT { parts.append("DirectX 10 games get \(drivers.title(for: .mgtDXMT))") }
        } else if GraphicsRuntime.hasMGTDXMT { parts.append("DirectX 10–12 games get \(drivers.title(for: .mgtDXMT))") }
        let fallback = drivers.title(for: .wineD3D)
        if GraphicsRuntime.hasMTLd3D { parts.append("DirectX 8 and 9 games get \(drivers.title(for: .mtld3d))") }
        parts.append(GraphicsRuntime.hasMTLd3D ? "OpenGL games get \(fallback)"
            : GraphicsRuntime.hasMGTDXMT ? "DirectX 9 and OpenGL games get \(fallback)" : "DirectX and OpenGL games get \(fallback)")
        parts.append("Vulkan games get \(drivers.title(for: .kosmicKrisp))")
        if GraphicsRuntime.hasKiln { parts.append("id Tech's Vulkan games with a profile get \(drivers.title(for: .kiln))") }
        return parts.joined(separator: ", ") + "."
    }

    var body: some View {
        SettingsPage {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("New games use").font(.system(size: 13)).foregroundStyle(Theme.text).fixedSize()
                VStack(alignment: .leading, spacing: 5) {
                    Picker("New games use", selection: $newGames) {
                        Text("Automatic (recommended)").tag(DriverChoice.automatic.rawValue)
                        Divider()
                        ForEach(GraphicsOptions.fixed(for: nil), id: \.self) { choice in
                            Text(drivers.title(for: choice)).tag(choice.rawValue)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    if newGames == DriverChoice.automatic.rawValue {
                        Text(ruleText).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            SettingsGroup(title: "DirectX & OpenGL") {
                if GraphicsRuntime.hasD3DMetal {
                    SettingsRow(title: DriverText.d3dMetal, detail: "DirectX 11–12 · Apple · 64-bit games · " + (Automatic.usesD3DMetal ? "Automatic uses it for them" : "not tested on macOS 26, Automatic uses \(DriverText.mgtDXMT)")) {
                        VersionText(text: GraphicsRuntime.d3dMetalVersion)
                    }
                    Divider()
                }
                if GraphicsRuntime.hasMGTDXMT {
                    SettingsRow(title: DriverText.mgtDXMT, detail: "DirectX 10–12 · DLSS, ray tracing"
                        + (Automatic.usesD3DMetal ? " · Automatic uses it for DirectX 10" : " · Automatic uses it")) {
                        VersionText(text: GraphicsRuntime.mgtDXMTVersion.split(separator: " ").first.map(String.init) ?? "")
                    }
                    Divider()
                }
                if GraphicsRuntime.hasWineMetalGL {
                    SettingsRow(title: DriverText.openGLMetal, detail: "OpenGL 4.6 · OpenGL games, and the fallback when nothing else fits") {
                        VersionText(text: GraphicsRuntime.wineMetalGLVersion)
                    }
                } else {
                    SettingsRow(title: DriverText.wineD3D, detail: "Direct3D 9–11 on Apple's OpenGL · Direct3D 9 games and fallback") {
                        VersionText(text: "Wine \(Engine.shared.wineVersion.split(separator: " ").first.map(String.init) ?? "")")
                    }
                }
                if GraphicsRuntime.hasMTLd3D {
                    Divider()
                    SettingsRow(title: DriverText.mtld3d, detail: "DirectX 8–9 · 32-bit and 64-bit games · Automatic uses it for them") {
                        VersionText(text: GraphicsRuntime.mtld3dVersion)
                    }
                }
                if GraphicsRuntime.hasDXVKKosmicKrisp {
                    Divider()
                    SettingsRow(title: DriverText.dxvkKosmicKrisp, detail: "DXVK on KosmicKrisp · 32-bit and 64-bit games · choose it in a game's Graphics menu, Automatic never does", tag: "Experimental") {
                        VersionText(text: GraphicsRuntime.dxvkVersion)
                    }
                }
                if GraphicsRuntime.hasDXVKMoltenVK {
                    Divider()
                    SettingsRow(title: DriverText.dxvkMoltenVK, detail: "DXVK on MoltenVK · choose it in a game's Graphics menu", tag: "Experimental") {
                        VersionText(text: GraphicsRuntime.dxvkVersion)
                    }
                }
            }
            SettingsGroup(title: "Vulkan") {
                SettingsRow(title: DriverText.kosmicKrisp, detail: "Mesa on Metal 4 · the default for Vulkan games") {
                    VersionText(text: "Mesa \(DriverStore.kosmicKrispVersion)")
                }
                if GraphicsRuntime.hasKiln {
                    Divider()
                    SettingsRow(title: DriverText.kiln, detail: "\(DriverText.kilnInfo) · tuned for id Tech games") {
                        VersionText(text: AppUpdate.isDebug ? GraphicsRuntime.kilnVersion : "")
                    }
                }
                Divider()
                SettingsRow(title: "Custom drivers",
                            detail: drivers.custom.isEmpty ? "None added. Your own arm64 Vulkan driver appears in every game's Graphics menu." : nil) {
                    Button("Add Driver File…") { _ = drivers.importDriver() }.buttonStyle(QuietButtonStyle())
                }
                ForEach(drivers.custom) { driver in
                    Divider()
                    SettingsRow(title: driver.name, detail: customDetail(driver)) {
                        HStack(spacing: 6) {
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([Paths.driverFolder(driver.name)])
                            }
                            .buttonStyle(QuietButtonStyle())
                            if !Paths.isBundledDriver(driver.name) {
                                Button("Remove…") { drivers.remove(driver.name) }.buttonStyle(QuietButtonStyle(destructive: true))
                            }
                        }
                    }
                }
            }
        }
    }

    private func customDetail(_ driver: CustomDriver) -> String {
        let users = library.profiles.filter { $0.driver == .custom(driver.name) }.map(\.name)
        return driver.summary + (users.isEmpty ? "" : " · used by \(users.joined(separator: ", "))")
    }
}

// MARK: About

private struct AboutSettings: View {
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var updates = AppUpdate.shared
    @Environment(\.openWindow) private var openWindow
    @State private var showCredits = false
    @AppStorage(AppUpdate.dailyKey) private var dailyCheck = true
    @ObservedObject private var profiles = ProfileUpdates.shared

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }

    var body: some View {
        SettingsPage {
            SettingsGroup(title: "MGT Launcher") {
                SettingsRow(title: "Version") { VersionText(text: AppUpdate.displayVersion) }
                if !AppUpdate.isPrerelease {   // a pre-release's version names its build
                    Divider()
                    SettingsRow(title: "Build") { VersionText(text: build) }
                }
                Divider()
                SettingsRow(title: "Wine", detail: "Built in (ARM64), updated with the app") {
                    VersionText(text: engine.wineVersion.isEmpty ? "missing" : engine.wineVersion)
                }
                Divider()
                SettingsRow(title: "FEX", detail: "Built in · runs the Windows code of 32-bit and 64-bit games") {
                    VersionText(text: GraphicsRuntime.fexVersion.isEmpty ? "missing" : GraphicsRuntime.fexVersion)
                }
                if GraphicsRuntime.hasCrossArchitecture {
                    Divider()
                    SettingsRow(title: Translator.crossArchitectureTitle, detail: "Apple · runs the Windows code of 64-bit games in place of FEX") {
                        VersionText(text: GraphicsRuntime.crossArchitectureVersion)
                    }
                }
                Divider()
                SettingsRow(title: "Updates", detail: updates.result) {
                    HStack(spacing: 6) {
                        if let url = updates.releaseURL {
                            Link("Open Release", destination: url).font(.system(size: 12)).foregroundStyle(Theme.ember)
                        }
                        Button(updates.checking ? "Checking…" : "Check for Updates") { updates.check() }
                            .buttonStyle(QuietButtonStyle())
                            .disabled(updates.checking)
                    }
                }
                Divider()
                SettingsRow(title: "Check for updates daily", detail: "Asks GitHub once a day. Nothing is installed by itself. Off: only when you check.") {
                    Toggle("", isOn: $dailyCheck).labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.ember)
                }
                Divider()
                SettingsRow(title: "Game profiles", detail: "The settings tested for each game. Number \(profiles.number)\(profiles.plan.map { "; newer ones are there: \($0.counts)" } ?? "").") {
                    Button("Check for Profiles…") {
                        openWindow(id: ProfileUpdates.windowID)
                        profiles.look()
                    }
                    .buttonStyle(QuietButtonStyle()).disabled(profiles.looking)
                }
                Divider()
                SettingsRow(title: "Check for game profiles daily", detail: "Asks macgametest.com, or GitHub, for one file. No account, no game names, nothing about your Mac. Off: only when you check.") {
                    Toggle("", isOn: Binding(get: { profiles.daily }, set: { profiles.daily = $0 }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.ember)
                }
            }
            HStack(spacing: 8) {
                Button("Credits & Licenses") { showCredits = true }.buttonStyle(QuietButtonStyle())
                Button("Show Welcome") { openWindow(id: "library"); Welcome.shared.show() }
                .buttonStyle(QuietButtonStyle())
            }
        }
        .sheet(isPresented: $showCredits) { CreditsView().quietFocus() }
    }
}

/// Round colour swatches with the name under each; the chosen one has a ring.
private struct ThemeSwatches: View {
    @Binding var selection: AppTheme

    var body: some View {
        HStack(spacing: 12) {
            ForEach(AppTheme.allCases) { theme in
                Button { selection = theme } label: {
                    VStack(spacing: 4) {
                        Circle()
                            .fill(theme.swatch)
                            .frame(width: 20, height: 20)
                            .overlay(Circle().strokeBorder(Theme.text.opacity(selection == theme ? 0.9 : 0), lineWidth: 2).padding(-4))
                            .padding(4)
                        Text(theme.title)
                            .font(.system(size: 10))
                            .foregroundStyle(selection == theme ? Theme.text : Theme.textSecondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(theme.title) theme")
                .accessibilityAddTraits(selection == theme ? .isSelected : [])
            }
        }
    }
}


/// Settings › Games: the Metal HUD config file. A reference to the user's own plist, never copied or changed,
/// so edits apply at the next launch; used whenever the HUD is on.
enum MetalHUDFile {
    static let key = "metalHUDConfigFile"
}

private struct MetalHUDFileRow: View {
    var enabled: Bool
    @AppStorage(MetalHUDFile.key) private var path = ""

    private var missing: Bool { !path.isEmpty && !FileManager.default.fileExists(atPath: path) }

    var body: some View {
        HStack(spacing: 8) {
            Text("Metal HUD config file").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            Text(path.isEmpty ? "Not specified" : URL(fileURLWithPath: path).lastPathComponent + (missing ? " (not found)" : ""))
                .font(.system(size: 12, weight: path.isEmpty ? .regular : .medium))
                .foregroundStyle(missing ? Theme.error : path.isEmpty ? Theme.textSecondary : Theme.text)
                .lineLimit(1).truncationMode(.middle)
                .help(path.isEmpty ? "Metal's own settings, or the one this Mac sets with launchctl" : path)
            Spacer()
            Button(path.isEmpty ? "Choose…" : "Change…") { choose() }.buttonStyle(QuietButtonStyle(small: true))
            if !path.isEmpty {
                Button("Forget") { path = "" }.buttonStyle(QuietButtonStyle(small: true))
                    .help("Stop using this file; the file itself stays")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 14)
        .padding(.bottom, 8)
        .opacity(enabled ? 1 : 0.5)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.propertyList]
        panel.message = "Choose a Metal HUD config file (.plist). MGT Launcher reads it at each launch and never changes it."
        if !path.isEmpty { panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent() }
        if panel.runModal() == .OK, let url = panel.url { path = url.path }
    }
}
