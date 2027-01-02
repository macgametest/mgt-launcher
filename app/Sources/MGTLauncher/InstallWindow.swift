import AppKit
import CryptoKit
import SwiftUI

/// Install from GOG / Install from Epic: a simple install window, not a store client.
struct InstallWindow: View {
    let store: Store
    @ObservedObject private var stores = Stores.shared
    /// Xbox's sign-in state lives here, not in Stores: without it the window missed a finished sign-in.
    @ObservedObject private var xbox = XboxSupport.shared
    @ObservedObject private var library = GameLibrary.shared
    @ObservedObject private var state = AppState.shared
    @State private var search = ""
    @State private var expanded: String?
    @State private var signingIn = false

    private var owned: [StoreGame] {
        stores.library(store).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    private var matching: [StoreGame] {
        search.isEmpty ? owned : owned.filter { GameSearch.titleMatches($0.title, search) }
    }
    private func isRecommended(_ game: StoreGame) -> Bool {
        guard let profile = library.bundledProfile(title: game.title, store: store, storeID: game.storeID) else { return false }
        return profile.status != .untested && profile.broken(for: store) == nil
    }
    private var storeShort: String { store.short }

    /// This store's items whose library game is downloading, updating or being checked now, or is paused, with when
    /// that started (they come first, oldest on top; rows move only when one starts or ends).
    private var downloadStarts: [String: Date] {
        var starts: [String: Date] = [:]
        for (gameID, progress) in stores.installs where progress.store == store {
            guard let game = library.game(gameID) else { continue }
            for id in storeIDs(game) { starts[id] = progress.started }
        }
        return starts
    }

    /// The store ids a library game is listed under in this window.
    private func storeIDs(_ game: Game) -> [String] {
        let ids: [String?]
        switch store {
        case .gog: ids = [game.gogID, library.profile(for: game)?.store(.gog)?.catalogId]
        case .epic: ids = [game.epicAppName]
        case .amazon: ids = [game.amazonID]
        case .xbox: ids = [game.xboxID]
        }
        return ids.compactMap { $0 }
    }

    /// Store ids of installed games with a newer version (checked in the background when the window opens).
    private var updatable: Set<String> {
        var ids = Set<String>()
        for (gameID, result) in stores.updateChecks {
            guard case .available = result, let game = library.game(gameID), game.source.store == store else { continue }
            ids.formUnion(storeIDs(game))
        }
        return ids
    }

    private var updatedText: String {
        if stores.loading.contains(store) { return "Updating…" }
        guard let updated = stores.libraryUpdated[store], updated > .distantPast else { return "" }
        if Date().timeIntervalSince(updated) < 60 { return "Updated just now" }
        return "Updated " + updated.formatted(.relative(presentation: .named))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !stores.isSignedIn(store) {
                VStack(spacing: 12) {
                    Spacer()
                    Text("Sign in to \(store.title) to see the games you own.").foregroundStyle(Theme.textSecondary)
                    Button("Sign In…") { signingIn = true }.buttonStyle(EmberButtonStyle())
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                HStack(spacing: 10) {
                    TextField("Search your \(storeShort) games", text: $search).textFieldStyle(.mgt)
                    Text(search.isEmpty ? "\(owned.count) games" : "\(matching.count) of \(owned.count) games")
                        .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    Text(updatedText).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    if stores.loading.contains(store) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button {
                            stores.loadLibrary(store)
                            stores.checkInstalledForUpdates(store, again: true)
                        } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(QuietButtonStyle())
                            .help(Stores.windowChecksUpdates(store) ? "Reload the list from \(storeShort) and check installed games for updates"
                                                                    : "Reload the list from \(storeShort)")
                    }
                }
                .padding(14)
                if let error = stores.libraryErrors[store] {
                    Text(error).font(.system(size: 11)).foregroundStyle(Theme.error).padding(.horizontal, 14)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        let starts = downloadStarts
                        let downloading = matching.filter { starts[$0.storeID] != nil }
                            .sorted { (starts[$0.storeID] ?? .distantPast) < (starts[$1.storeID] ?? .distantPast) }
                        if !downloading.isEmpty {
                            heading("Downloading")
                            ForEach(downloading) { row($0, showsPlan: $0.subscription != nil) }
                        }
                        let newer = updatable
                        let updates = matching.filter { starts[$0.storeID] == nil && newer.contains($0.storeID) }
                        if !updates.isEmpty {
                            heading("Updates available · \(updates.count)")
                            ForEach(updates) { row($0, showsPlan: $0.subscription != nil) }
                        }
                        let rest = matching.filter { starts[$0.storeID] == nil && !newer.contains($0.storeID) }
                        let recommended = rest.filter(isRecommended)
                        if !recommended.isEmpty {
                            heading("Recommended · tested with MGT Launcher")
                            ForEach(recommended) { row($0, showsPlan: true) }
                        }
                        let others = rest.filter { !isRecommended($0) }
                        let own = others.filter { $0.subscription == nil }
                        if !own.isEmpty {
                            heading("Your \(storeShort) games")
                            ForEach(own) { row($0) }
                        }
                        // Games a plan gives, not owned ones: a section for each plan.
                        ForEach(Array(Set(others.compactMap(\.subscription))).sorted(), id: \.self) { plan in
                            heading("Included with \(plan)")
                            ForEach(others.filter { $0.subscription == plan }) { row($0) }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
                }
            }
        }
        .background(Theme.background)
        .frame(minWidth: 680, minHeight: 480)
        .navigationTitle("Install from \(storeShort)")
        .sheet(isPresented: $signingIn) { SignInSheet(store: store).quietFocus() }
        .onAppear {
            search = state.installSearch.removeValue(forKey: store) ?? ""
            if stores.isSignedIn(store) {
                stores.openLibrary(store)
                stores.checkInstalledForUpdates(store)
            } else {
                signingIn = true
            }
        }
        .onChange(of: stores.isSignedIn(store)) { _, signedIn in
            if signedIn {
                stores.loadLibrary(store)
                stores.checkInstalledForUpdates(store)
            }
        }
        .onChange(of: state.installSearch[store]) { _, value in
            if let value {
                search = value
                state.installSearch.removeValue(forKey: store)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            StoreIcon(store: store, size: 24)
            Text("Install from \(storeShort)").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
            Spacer()
            if let user = stores.user(store) {
                SignedInName(name: user).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                Button("Sign Out") { stores.signOut(store) }.buttonStyle(QuietButtonStyle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func heading(_ text: String) -> some View {
        Text(text.uppercased()).font(.system(size: 11, weight: .bold)).kerning(0.5)
            .foregroundStyle(Theme.textSecondary).padding(.top, 8)
    }

    /// `showsPlan`: the row names the plan that gives the game (outside the plan's own section).
    private func row(_ game: StoreGame, showsPlan: Bool = false) -> some View {
        InstallRow(game: game, showsPlan: showsPlan, expanded: Binding(
            get: { expanded == game.id },
            set: { expanded = $0 ? game.id : nil }
        ))
    }
}

private struct InstallRow: View {
    let game: StoreGame
    var showsPlan = false
    @Binding var expanded: Bool
    @ObservedObject private var library = GameLibrary.shared
    @ObservedObject private var stores = Stores.shared
    @ObservedObject private var installFolders = InstallFolders.shared
    @State private var folder: URL?
    @State private var includeDLC = true
    @State private var remember = false
    @State private var freeSpace: Int64 = 0
    @State private var pendingSpace: Int64 = 0
    @State private var size: Int64?
    /// The store's tool is being asked for the size (GOG takes about 9 seconds); false again when it answered.
    @State private var checkingSize = false
    @State private var sizeAsked = false

    /// The library game for this store item: one that has this store id, else a game of this title that was in the library
    /// before and has no copy now. Nil: this copy becomes a game of its own, linked to its profile (`newGame`).
    private var existing: Game? {
        let byID = library.profiles.first { profile in
            library.isUsed(profile) && ((game.store == .gog && (profile.gogID == game.storeID || isGOGCatalogCopy(profile)))
                || (game.store == .epic && profile.epicAppName == game.storeID)
                || (game.store == .amazon && profile.amazonID == game.storeID)
                || (game.store == .xbox && profile.xboxID == game.storeID))
        }
        if let byID { return byID }
        guard let profile = library.bundledProfile(titled: game.title), let bundled = library.game(profile.id),
              bundled.exePath.isEmpty, library.isUsed(bundled) else { return nil }
        return bundled
    }
    /// GOG's catalog number of a game the library has from GOG. (Another store's copy has the same profile, and stays itself.)
    private func isGOGCatalogCopy(_ copy: Game) -> Bool {
        guard let ref = library.profile(for: copy)?.store(.gog), ref.catalogId == game.storeID else { return false }
        return copy.gogID.map { $0 == ref.id } ?? (copy.source == .gog)
    }
    private var install: InstallProgress? { existing.flatMap { stores.installs[$0.id] } }
    private var inLibrary: Bool {
        guard let existing else { return false }
        return library.isChecked(existing.id) && existing.isInstalled
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                CachedStoreImage(url: game.imageURL)
                    .frame(width: 36, height: 50)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(game.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                        if showsPlan, let plan = game.subscription {
                            Text(plan).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.textSecondary)
                                .lineLimit(1).fixedSize()
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .overlay(Capsule().strokeBorder(Theme.stroke))
                                .help("Not bought: playable while your \(plan) plan is active")
                        }
                    }
                    hint
                }
                Spacer(minLength: 8)
                actions
            }
            .padding(10)
            if let install, let existing {
                // While the store's tool works, the panel stays open: where the game goes, its progress, and Pause or
                // Resume where Start Install was.
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    locationLine(installingFolder(existing))
                    HStack(spacing: 10) {
                        ProgressView(value: min(max(install.percent, 0), 100), total: 100)
                            .progressViewStyle(.linear).frame(maxWidth: 180)
                        Text(install.text.replacingOccurrences(of: "\n", with: " · ")).font(.system(size: 12))
                            .foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.tail)
                        Spacer()
                        if install.paused {
                            Button("Resume") { stores.resumeInstall(existing.id) }.buttonStyle(EmberButtonStyle())
                        } else if install.canPause {
                            Button("Pause") { stores.pauseInstall(existing.id) }.buttonStyle(QuietButtonStyle())
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Theme.surfaceRaised)
            } else if expanded && !inLibrary {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    locationLine(folder)
                    HStack(spacing: 10) {
                        Button("Change…") { chooseFolder() }.buttonStyle(QuietButtonStyle())
                        Text(spaceText).font(.system(size: 12))
                            .foregroundStyle(notEnoughSpace ? Theme.warning : Theme.textSecondary).lineLimit(1)
                        Spacer()
                        if game.store != .xbox {
                            Toggle("Include DLC", isOn: $includeDLC).toggleStyle(.checkbox)
                                .font(.system(size: 12)).foregroundStyle(Theme.text)
                        }
                        Button("Start Install") { start() }
                            .buttonStyle(EmberButtonStyle())
                            .disabled(folder == nil || notEnoughSpace || missingDrive != nil)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, rememberLabel == nil && missingDrive == nil ? 8 : 4)
                .background(Theme.surfaceRaised)
                if missingDrive != nil || rememberLabel != nil {
                    HStack(spacing: 10) {
                        if let missingDrive {
                            Text("\(missingDrive) is not connected. Connect it, or choose another folder.")
                                .font(.system(size: 11)).foregroundStyle(Theme.warning)
                        } else if let rememberLabel {
                            Toggle(rememberLabel, isOn: $remember).toggleStyle(.checkbox)
                                .font(.system(size: 12)).foregroundStyle(Theme.text)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                    .background(Theme.surfaceRaised)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(expanded ? Theme.ember.opacity(0.7) : Theme.stroke))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onChange(of: expanded) { _, open in if open { prepareExpanded() } }
    }

    private var profile: BundledProfile? {
        existing.flatMap(library.profile(for:)) ?? library.bundledProfile(title: game.title, store: game.store, storeID: game.storeID)
    }

    @ViewBuilder private var hint: some View {
        if game.store == .xbox && !game.windows {
            Text("Not an Xbox PC package MGT Launcher can install").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
        } else if game.antiCheat {
            Text("May not work: uses anti-cheat").font(.system(size: 11)).foregroundStyle(Theme.warning)
        } else if let mark = profile?.broken(for: game.store) {
            Text(mark.line).font(.system(size: 11)).foregroundStyle(Theme.warning).lineLimit(2).help(mark.line)
        } else if let profile, profile.status != .untested, profile.status != .custom {
            Text(profile.status.label).font(.system(size: 11))
                .foregroundStyle(profile.status == .testedKnownIssues ? Theme.warning : Theme.ready)
        } else {
            // The store does not say which graphics API a game uses; the .exe does, once it is on disk.
            Text("Graphics are picked automatically after installing").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
        }
    }

    @ViewBuilder private var actions: some View {
        if let step = stores.imports[game.id] {
            ProgressView().controlSize(.small)
            Text(step).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
        } else if let install, let existing {
            // Progress, Pause and Resume are in the panel below.
            Button(install.isFirstInstall ? "Cancel" : "Stop") { stores.requestCancel(existing.id) }.buttonStyle(QuietButtonStyle())
        } else if inLibrary, let existing, case .available(let installed, let latest)? = stores.updateChecks[existing.id] {
            Text("\(installed.isEmpty ? "Installed" : installed) → \(latest.isEmpty ? "new" : latest)")
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            Button("Update") { Launcher.shared.updateNow(existing) }.buttonStyle(EmberButtonStyle())
                .help("Downloads only what changed; your saves are backed up first")
        } else if inLibrary {
            inLibraryText
        } else if game.store == .xbox && !game.windows {
            EmptyView()
        } else {
            Button("Import from Folder…") { importFromFolder() }.buttonStyle(QuietButtonStyle())
            // Open, the panel's Start Install is the one install button; this one closes the panel again.
            if expanded {
                Button("Cancel") { expanded = false }.buttonStyle(QuietButtonStyle())
            } else {
                Button("Install") { expanded = true }.buttonStyle(EmberButtonStyle())
            }
        }
    }

    /// "In library", with the background update check's answer where this store's window checks.
    @ViewBuilder private var inLibraryText: some View {
        let id = existing?.id ?? ""
        if stores.checkingUpdates.contains(id) {
            Text("In library · checking for update…").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
        } else {
            switch stores.updateChecks[id] {
            case .upToDate?:
                Text("In library · up to date").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            case .failed(let reason)?:
                Text("In library · couldn't check for update").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    .help(reason)
            default:
                Text("In library").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    /// The drive of the chosen folder when it is not connected.
    private var missingDrive: String? { InstallFolders.missingDrive(folder) }

    /// Offers to keep the chosen folder as this store's folder: while none is set, or when another one was chosen.
    private var rememberLabel: String? {
        guard let folder, !installFolders.isDefault(folder, for: game.store) else { return nil }
        return installFolders.folder(for: game.store) == nil
            ? "Always install \(game.store.short) games here" : "Make this the \(game.store.short) folder"
    }

    private var notEnoughSpace: Bool {
        if let size, freeSpace > 0 { return size > freeSpace }
        return false
    }

    private var spaceText: String {
        let format = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        var parts: [String] = []
        if let size {
            // GOG and Epic give both; the download is the smaller one when the store compresses it.
            if let download = stores.downloadSize(store: game.store, id: game.storeID), download != size,
               abs(download - size) >= 100_000_000 {
                parts.append("Download \(format(download)), \(format(size)) on disk")
            } else {
                parts.append("Size \(format(size))")
            }
        } else if checkingSize {
            parts.append("Size: checking…")
        } else if sizeAsked {
            parts.append("\(game.store.short) did not report the size")
        }
        if freeSpace > 0 {
            parts.append("\(format(freeSpace)) free" + (driveName.map { " on \($0)" } ?? "")
                         + (pendingSpace > 0 ? " after running downloads" : ""))
        }
        return parts.joined(separator: " · ")
    }

    /// The chosen folder's drive as macOS names it (a network share by its mount name).
    private var driveName: String? {
        guard let folder else { return nil }
        return (try? folder.resourceValues(forKeys: [.volumeNameKey]))?.volumeName
    }

    /// The folder a running install writes to: the download's record, else the game's install folder.
    private func installingFolder(_ game: Game) -> URL? {
        if let path = stores.downloads[game.id]?.folder { return URL(fileURLWithPath: path, isDirectory: true) }
        if let path = game.installFolder { return URL(fileURLWithPath: path, isDirectory: true) }
        return folder
    }

    /// "Install to  Games › MGT › Epic Games": the whole location, drive first, like Finder's path bar (a
    /// folder name alone is unclear when several drives have one like it). Full path on hover.
    @ViewBuilder private func locationLine(_ url: URL?) -> some View {
        HStack(spacing: 10) {
            Text("Install to").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            Image(systemName: url.map { $0.path.hasPrefix("/Volumes/") } == true ? "externaldrive" : "internaldrive")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            Text(url.map { InstallFolders.shortPath($0) } ?? "No folder chosen")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(url == nil ? Theme.textSecondary : Theme.text)
                .lineLimit(1).truncationMode(.middle)
                .help(url?.path ?? "")
            Spacer(minLength: 0)
        }
    }

    private func prepareExpanded() {
        if folder == nil {
            folder = Launcher.shared.defaultInstallFolder(for: game.store)
        }
        refreshSpace()
        guard size == nil, !checkingSize else { return }
        checkingSize = true
        stores.installSize(store: game.store, id: game.storeID) { found in
            size = found
            checkingSize = false
            sizeAsked = true
        }
    }

    /// The drive's free space less what downloads already running or paused there still need.
    private func refreshSpace() {
        let available = folder.flatMap { DiskSpace.free(at: $0) } ?? 0
        pendingSpace = available > 0 ? folder.map { stores.pendingBytes(onVolumeOf: $0) } ?? 0 : 0
        freeSpace = available > 0 ? max(1, available - pendingSpace) : 0
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Install Here"
        panel.message = "Choose a folder for \(game.title). MGT Launcher puts the game in a sub-folder."
        panel.directoryURL = folder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder = url
        refreshSpace()
    }

    /// The existing library entry, or a new custom one for this store game.
    private func libraryGame() -> Game {
        if var existing {
            // Matched by title: the store it is installed from is recorded on the game.
            if existing.storeID(game.store) == nil && library.profile(for: existing)?.store(game.store) == nil {
                existing.setStoreID(game.store, game.storeID)
                library.save(existing)
            }
            library.setChecked(existing.id, true)
            return existing
        }
        let target = newGame()
        library.addCustom(target)
        storeCover(for: target)
        return target
    }

    /// A custom entry for this store game, not yet in the library.
    private func newGame() -> Game {
        var target = Game()
        target.name = game.title
        target.source = game.store.source
        target.setStoreID(game.store, game.storeID)
        target.driver = NewGameGraphics.choice
        // The store's own id or title says which game it is; once its files are there, its program can too (GameLibrary.save).
        if let profile = library.bundledProfile(title: game.title, store: game.store, storeID: game.storeID), profile.installer == nil {
            target.driver = .automatic
            library.link(profile.id, to: &target)
        }
        return target
    }

    private func storeCover(for added: Game) {
        guard let url = game.imageURL else { return }
        Task {
            if let (data, _) = try? await URLSession.shared.data(from: url), NSImage(data: data) != nil {
                try? Covers.shared.store(data, as: "\(added.id).jpg", for: added, library: library)
            }
        }
    }

    /// The copy must be this store's install; a new game is added only when the import succeeds.
    private func importFromFolder() {
        if let existing {
            Launcher.shared.importFromFolder(existing, store: game.store)
        } else {
            Launcher.shared.importFromFolder(newGame(), store: game.store, isNew: true) { storeCover(for: $0) }
        }
    }

    private func start() {
        guard let folder, BrokenGames.mayInstall(game.title, profile?.broken(for: game.store)) else { return }
        if remember, rememberLabel != nil { installFolders.set(folder, for: game.store) }
        remember = false
        expanded = false
        Launcher.shared.install(libraryGame(), from: game.store, into: folder, includeDLC: includeDLC)
    }
}

/// A store thumbnail kept on disk (cache/store-images, by URL hash), so the list shows its pictures at once next time.
struct CachedStoreImage: View {
    var url: URL?
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFill() } else { Theme.fill }
        }
        .task(id: url) { image = await Self.load(url) }
    }

    private static func file(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return Stores.storeImages.appendingPathComponent(digest)
    }

    private static func load(_ url: URL?) async -> NSImage? {
        guard let url else { return nil }
        let file = file(for: url)
        if let image = NSImage(contentsOf: file) { return image }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, let image = NSImage(data: data) else { return nil }
        try? FileManager.default.createDirectory(at: Stores.storeImages, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        return image
    }
}
