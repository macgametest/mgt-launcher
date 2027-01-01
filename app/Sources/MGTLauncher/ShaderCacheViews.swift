import AppKit
import SwiftUI

// MARK: - The card in a game's Advanced section

/// Where the game keeps its shader caches: one row with a menu, and a second one, opened with the arrow or by a change,
/// with the cache's size. As low as possible. Leaving a large cache behind asks first. Only for the drivers ShaderCaches
/// knows.
struct ShaderCacheCard: View {
    @Binding var game: Game
    @State private var open = false
    @State private var changed = false
    @State private var problem: String?
    @State private var sizes: [CacheLocation: Int64] = [:]
    @State private var measured = false
    /// After a change: the new place already has a cache for this game.
    @State private var hasCacheThere = false
    /// The look at the present cache's size after a choice; a newer choice cancels it.
    @State private var check: Task<Void, Never>?
    @Environment(\.openWindow) private var openWindow

    /// Leaving a cache larger than this behind asks first.
    private static let largeCache: Int64 = 1_000_000_000

    static func isShown(for game: Game) -> Bool {
        let choice = game.resolvedDriver
        guard let driver = ShaderCaches.driverFolder(choice), !driver.metalOnly else { return false }
        return ShaderCaches.place(for: game, choice: choice) != nil
    }

    private var choice: DriverChoice { game.resolvedDriver }
    private var location: CacheLocation { ShaderCaches.location(of: game) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "internaldrive").font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                Text("Shader cache location").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).fixedSize()
                Spacer(minLength: 8)
                Picker("Shader cache location", selection: Binding(get: { location }, set: choose)) {
                    ForEach(CacheLocation.allCases) { Text(menuTitle($0)).tag($0) }
                }
                .pickerStyle(.menu).controlSize(.small).labelsHidden().fixedSize()
                .help("Where this game's compiled shaders are kept: in MGT Launcher's cache folder, or next to the game's .exe. "
                      + "\(ShaderCaches.defaultLocation(of: game).title) is the default for this game. A change counts from the next start: "
                      + "the shaders are prepared again in the new place. The old cache isn't moved or deleted. "
                      + "Uninstalling a game can delete the cache in its folder.")
                Button {
                    open.toggle()
                    if !open { changed = false; problem = nil }
                } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .semibold))
                        .frame(width: 16, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
                .help(open ? "Hide the cache's size" : "Show the cache's size")
                .accessibilityLabel(open ? "Hide shader cache details" : "Show shader cache details")
            }
            if open { details }
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.stroke))
        .onDisappear { check?.cancel() }
        .task(id: "\(open) \(game.id) \(choice.rawValue) \(location.rawValue) \(game.exePath)") { await measure() }
    }

    private var details: some View {
        let here = place(location)
        let other: CacheLocation = location == .shared ? .gameFolder : .shared
        let text = line
        return HStack(spacing: 8) {
            Text(text)
                .font(.system(size: 11)).foregroundStyle(problem == nil ? Theme.textSecondary : Theme.warning)
                .lineLimit(1).truncationMode(.tail).help(text)
            if !changed, problem == nil, let size = sizes[other], size > 0, let there = place(other) {
                Button("Show") { reveal(there.cache) }
                    .buttonStyle(.link).font(.system(size: 11)).fixedSize()
                    .help("Shows this game's cache in the other location in Finder")
            }
            Spacer(minLength: 6)
            // The window lists only MGT Cache, so it has nothing to show for a cache in the game folder (a
            // view of that one is still to be made).
            if location == .shared {
                Button("Manage MGT Cache…") { openWindow(id: ShaderCacheWindow.windowID) }
                    .controlSize(.small).fixedSize()
                    .help("Opens the Shader Cache window: every cache in MGT Cache, with delete buttons.")
            }
            Button("Show in Finder") { if let here { reveal(here.cache) } }
                .controlSize(.small).fixedSize()
                .disabled((sizes[location] ?? 0) == 0)
        }
    }

    /// Short: the second row stays one line beside its buttons.
    private var line: String {
        if let problem { return problem }
        if changed {
            return hasCacheThere ? "Uses its existing cache at the next start." : "Prepares shaders again at the next start."
        }
        let title = DriverStore.shared.title(for: choice)
        guard measured else { return "\(title), reading the size…" }
        let preferred = ShaderCaches.defaultLocation(of: game)
        let other: CacheLocation = location == .shared ? .gameFolder : .shared
        let there = sizes[other] ?? 0
        let here = sizes[location].flatMap { $0 > 0 ? Self.size($0) : nil }
        // With the other location's size there is no room for the driver's name.
        var text = there > 0 ? here ?? "No cache yet" : "\(title), \(here ?? "no cache yet")"
        // Only a profile's own default is worth a word.
        let named = GameLibrary.shared.profile(for: game)?.cacheLocation != nil
        if named, location == preferred { text += " · default" }
        if there > 0 {
            text += " · \(other.title)\(named && other == preferred ? " (default)" : ""): \(Self.size(there))"
        }
        return text
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private func menuTitle(_ location: CacheLocation) -> String {
        let named = GameLibrary.shared.profile(for: game)?.cacheLocation != nil
        return named && location == ShaderCaches.defaultLocation(of: game) ? "\(location.title) (default)" : location.title
    }

    /// Nil when the game can't have its cache there.
    private func place(_ location: CacheLocation) -> ShaderCaches.Place? {
        ShaderCaches.place(for: game, choice: choice, at: location).flatMap { $0.location == location ? $0 : nil }
    }

    private func choose(_ wanted: CacheLocation) {
        check?.cancel()
        check = nil
        guard wanted != location else { return }
        open = true
        changed = false
        if wanted == .gameFolder {
            guard let place = place(.gameFolder) else {
                problem = "This game's own folder isn't known."
                return
            }
            if let found = ShaderCaches.problem(with: place) {
                problem = found
                return
            }
        }
        problem = nil
        let from = location, driver = choice, id = game.id, program = game.exePath
        guard let here = place(from)?.cache else {
            apply(wanted, hasCacheThere: false)
            return
        }
        let there = place(wanted)?.cache
        let limit = Self.largeCache
        check = Task {
            // A cancelled task must stop the count too, which a detached one alone doesn't.
            let count = Task.detached(priority: .userInitiated) {
                (SharedCacheFolder.isLarger(here, than: limit), there.map { SharedCacheFolder.isLarger($0, than: 0) } ?? false)
            }
            let (isLarge, hasOther) = await withTaskCancellationHandler { await count.value } onCancel: { count.cancel() }
            // Only for the game and settings it was chosen for.
            @MainActor func stillWanted() -> Bool { game.id == id && location == from && choice == driver && game.exePath == program }
            guard !Task.isCancelled, stillWanted() else { return }
            guard isLarge else {
                apply(wanted, hasCacheThere: hasOther)
                return
            }
            let size = measured ? sizes[from].flatMap { $0 > limit ? Self.size($0) : nil } ?? "over 1 GB" : "over 1 GB"
            let name = game.name.isEmpty ? "this game" : game.name
            // Cancel is the first button, so Return changes nothing.
            Alerts.ask("Change the cache location of \(name) to \(wanted.title)?",
                       (hasOther ? "\(wanted.title) already has a cache for this game. The next start goes on with that one."
                            : "The next start prepares the shaders again. This can take a while, and the game may stutter until that is done.")
                       + "\n\nThe cache in \(from.title) (\(size)) isn't moved or deleted. If you change back, the game can use it again.",
                       buttons: ["Cancel", "Change Location"]) { answer in
                MainActor.assumeIsolated {
                    guard answer == 1, stillWanted() else { return }
                    apply(wanted, hasCacheThere: hasOther)
                }
            }
        }
    }

    private func apply(_ wanted: CacheLocation, hasCacheThere other: Bool) {
        hasCacheThere = other
        changed = true
        // The default isn't kept as a choice, so the game follows its profile.
        game.cacheLocation = wanted == ShaderCaches.defaultLocation(of: game) ? nil : wanted.rawValue
    }

    private func measure() async {
        guard open else { return }
        var folders: [CacheLocation: URL] = [:]
        for location in CacheLocation.allCases { folders[location] = place(location)?.cache }
        measured = false
        let found = await Task.detached(priority: .utility) { folders.mapValues { SharedCacheFolder.measure($0).bytes } }.value
        guard !Task.isCancelled else { return }
        sizes = found
        measured = true
    }

    private func reveal(_ folder: URL) { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
}

// MARK: - The Shader Cache window

/// The shared folder's caches as last read: shown at once, and read again in the background.
@MainActor
final class SharedCacheList: ObservableObject {
    static let shared = SharedCacheList()

    private struct Saved: Codable { var root: String; var caches: [SharedCache] }
    private static var file: URL { Paths.sizesFile("shader-cache-sizes.json") }

    @Published private(set) var root = ShaderCaches.root
    @Published private(set) var caches: [SharedCache] = []
    @Published private(set) var reading = false
    @Published private(set) var deleting = false
    private var again = false

    private init() {
        // Paths relative to the data folder when inside it (the data folder is movable).
        if let saved = (try? Data(contentsOf: Self.file)).flatMap({ try? JSONDecoder().decode(Saved.self, from: $0) }),
           DataFolderPath.resolved(saved.root) == root.path {
            caches = saved.caches.map { var cache = $0; cache.path = DataFolderPath.resolved(cache.path); return cache }
            // Paths saved before they were relative: written once in the new form.
            if saved.root.hasPrefix("/") && DataFolderPath.stored(root.path) != root.path
                || saved.caches.contains(where: { DataFolderPath.stored(DataFolderPath.resolved($0.path)) != $0.path }) {
                let fresh = Saved(root: DataFolderPath.stored(root.path),
                                  caches: caches.map { var cache = $0; cache.path = DataFolderPath.stored(cache.path); return cache })
                if let data = try? JSONEncoder().encode(fresh) { try? DataFolderPath.write(data, to: Self.file) }
            }
        }
    }

    func refresh() {
        if root != ShaderCaches.root {
            root = ShaderCaches.root
            caches = []
        }
        guard !reading else {
            again = true
            return
        }
        reading = true
        let folder = root
        Task {
            let found = await Task.detached(priority: .utility) { SharedCacheFolder.read(folder) }.value
            reading = false
            if folder == root {
                caches = found
                let saved = Saved(root: DataFolderPath.stored(folder.path),
                                  caches: found.map { var cache = $0; cache.path = DataFolderPath.stored(cache.path); return cache })
                if let data = try? JSONEncoder().encode(saved) { try? DataFolderPath.write(data, to: Self.file) }
            }
            if again {
                again = false
                refresh()
            }
        }
    }

    /// The games a cache belongs to: the ones noted at their starts, and the library's with this .exe name.
    func games(of cache: SharedCache) -> [String] {
        let library = GameLibrary.shared.games.filter {
            $0.exeURL?.lastPathComponent.caseInsensitiveCompare(cache.name) == .orderedSame && !$0.startsByLauncherLink
        }.map(\.name)
        var seen = Set<String>()
        return (library + cache.games).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Nothing is deleted or changed while anything runs: a game's helpers can use a cache of another name.
    private func whenNothingRuns(_ then: @escaping @MainActor () -> Void) {
        let busy = { Engine.shared.runningGameID != nil || Engine.shared.isBusy }
        Task {
            let running = busy() ? true : await Task.detached { ShaderCaches.wineIsRunning() }.value
            if running || busy() {
                Alerts.notify("Close games and store launchers first",
                              "A running game, store launcher or installer may be using a shader cache. If you just closed one, try again in a few seconds.")
            } else {
                then()
            }
        }
    }

    func delete(_ wanted: [SharedCache], title: String) {
        guard !wanted.isEmpty, !deleting else { return }
        let size = ShaderCacheCard.size(wanted.reduce(0) { $0 + $1.bytes })
        var seen = Set<String>()
        let names = wanted.flatMap { games(of: $0).isEmpty ? [$0.name] : games(of: $0) }.filter { seen.insert($0).inserted }
        let listed = names.prefix(12).joined(separator: ", ") + (names.count > 12 ? " and \(names.count - 12) more" : "")
        whenNothingRuns {
            Alerts.ask(title, "\(size) goes to the Trash. This affects: \(listed).\n\nThe games' files and saves aren't touched. The next "
                       + "start prepares the shaders again, and a game may stutter until that is done.",
                       buttons: ["Move to Trash", "Cancel"]) { answer in
                MainActor.assumeIsolated {
                    guard answer == 0 else { return }
                    // The question may have been open for a while.
                    SharedCacheList.shared.whenNothingRuns { SharedCacheList.shared.trash(wanted) }
                }
            }
        }
    }

    private func trash(_ wanted: [SharedCache]) {
        // The folder may have been changed while the question was open.
        guard !deleting, root == ShaderCaches.root else { return }
        deleting = true
        let folder = root
        Task {
            let kept = await Task.detached(priority: .userInitiated) {
                SharedCacheFolder.trash(wanted, root: folder) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
            }.value
            deleting = false
            Engine.shared.report("Shader cache: \(wanted.count - kept.count) of \(wanted.count) moved to the Trash"
                                 + (kept.isEmpty ? "" : "; kept: \(kept.joined(separator: "; "))"))
            if !kept.isEmpty {
                Alerts.notify("Some caches were kept", kept.prefix(10).joined(separator: "\n"))
            }
            StorageUsage.shared.remeasure(.shaderCache)
            refresh()
        }
    }

    func changeFolder() {
        whenNothingRuns { [self] in
            let old = root
            var buttons = ["Choose a Folder…", "Cancel"]
            if !ShaderCaches.usesDefaultRoot { buttons.insert("Use Default", at: 1) }
            let answer = Alerts.show("Change the MGT Cache folder?",
                                     "Nothing is moved or deleted. Games that use MGT Cache prepare their shaders again in the new "
                                     + "folder. The old caches stay where they are:\n\(old.path)", buttons: buttons)
            guard buttons.indices.contains(answer), buttons[answer] != "Cancel" else { return }
            var parent: URL?
            if buttons[answer] != "Use Default" {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                panel.prompt = "Choose"
                panel.message = "MGT Launcher makes “\(ShaderCaches.rootName)” in the folder you choose."
                guard panel.runModal() == .OK, let url = panel.url else { return }
                parent = url
            }
            if let problem = ShaderCaches.changeRoot(to: parent) {
                Alerts.show("The MGT Cache folder was not changed", problem)
                return
            }
            refresh()
            guard root != old, ShaderCaches.isRoot(old) else { return }
            if Alerts.show("The MGT Cache folder was changed", "New caches go to:\n\(root.path)\n\nThe old ones are still here:\n\(old.path)",
                           buttons: ["OK", "Show Old Folder"], style: .informational) == 1 {
                NSWorkspace.shared.activateFileViewerSelecting([old])
            }
        }
    }
}

/// The shared folder's shader caches by driver, with delete buttons. Caches in game folders aren't listed.
struct ShaderCacheWindow: View {
    static let windowID = "shader-cache"

    @ObservedObject private var list = SharedCacheList.shared
    @State private var selection: Set<String> = []
    @State private var closed: Set<String> = []

    private struct Section: Identifiable {
        var driver: String
        var caches: [SharedCache]
        var bytes: Int64 { caches.reduce(0) { $0 + $1.bytes } }
        var id: String { driver }
    }

    /// The largest driver first, and the largest cache first in each.
    private var sections: [Section] {
        Dictionary(grouping: list.caches.filter { Self.canShow($0.driver) }, by: \.driver)
            .map { Section(driver: $0.key, caches: $0.value.sorted { ($1.bytes, $0.name) < ($0.bytes, $1.name) }) }
            .sorted { ($1.bytes, $0.driver) < ($0.bytes, $1.driver) }
    }

    /// A driver this copy of the app doesn't have (a debug build's) is never named.
    private static func canShow(_ driver: String) -> Bool {
        if driver == ShaderCaches.mgtDXMTName { return GraphicsRuntime.hasMGTDXMT }
        return driver.hasPrefix("custom-") ? AppUpdate.isDebug : DriverChoice(rawValue: driver).isInThisApp
    }

    private static func title(_ driver: String) -> String {
        if driver == ShaderCaches.mgtDXMTName { return DriverText.mgtDXMT }
        // Left over from an older version of the app; nothing uses them any more.
        if driver == "mullion", !GraphicsRuntime.hasMullion { return "DirectX (older caches, not used any more)" }
        guard driver.hasPrefix("custom-") else { return DriverStore.shared.title(for: DriverChoice(rawValue: driver)) }
        let name = String(driver.dropFirst("custom-".count))
        return DriverStore.shared.customDriver(cachedAs: name)?.name ?? name
    }

    var body: some View {
        let sections = sections
        let shown = sections.flatMap(\.caches)
        let chosen = shown.filter { selection.contains($0.id) }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(Self.total(shown)).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                        Text("in MGT Cache").font(.system(size: 13)).foregroundStyle(Theme.text)
                        if list.reading { ProgressView().controlSize(.mini) }
                    }
                    Text((list.root.path as NSString).abbreviatingWithTildeInPath)
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                        .lineLimit(1).truncationMode(.middle).help(list.root.path)
                }
                Spacer(minLength: 8)
                Button("Change…") { list.changeFolder() }.disabled(list.deleting)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([list.root]) }
                    .disabled(!ShaderCaches.isRoot(list.root))
            }
            ScrollView {
                VStack(spacing: 0) {
                    if sections.isEmpty {
                        Text(list.reading ? "Reading the caches…"
                             : "No caches here yet. They appear after the next start of a game that uses MGT Cache.")
                            .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity).padding(24)
                    }
                    ForEach(sections) { section in
                        header(section)
                        if !closed.contains(section.driver) {
                            ForEach(section.caches) { row($0) }
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.stroke))
            }
            HStack(spacing: 8) {
                Text(list.deleting ? "Moving to the Trash…" : chosen.isEmpty ? "Nothing selected" : "\(chosen.count) selected, \(Self.total(chosen))")
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Refresh") { list.refresh() }.disabled(list.reading || list.deleting)
                Button("Delete All…") { list.delete(shown, title: "Delete all caches in MGT Cache?") }
                    .disabled(shown.isEmpty || list.deleting)
                Button("Delete Selected…") {
                    list.delete(chosen, title: chosen.count == 1 ? "Delete \(Self.name(chosen[0], list))'s \(Self.title(chosen[0].driver)) cache?"
                                                                 : "Delete \(chosen.count) shader caches?")
                }
                .buttonStyle(.borderedProminent).tint(Theme.ember)
                .disabled(chosen.isEmpty || list.deleting)
            }
            Text("Folders are named after the .exe. Games whose .exe has the same name share a cache. Caches in game folders aren't listed here.")
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(minWidth: 600, minHeight: 380)
        .background(Theme.background)
        .onAppear { list.refresh() }
    }

    private func header(_ section: Section) -> some View {
        let isClosed = closed.contains(section.driver)
        let count = section.caches.count
        return HStack(spacing: 8) {
            Button {
                if isClosed { closed.remove(section.driver) } else { closed.insert(section.driver) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isClosed ? "chevron.right" : "chevron.down").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary).frame(width: 12)
                    Text(Self.title(section.driver)).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                    Text("\(count) \(count == 1 ? "cache" : "caches")").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    Spacer(minLength: 8)
                    Text(ShaderCacheCard.size(section.bytes)).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(Theme.text)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button("Delete…") { list.delete(section.caches, title: "Delete all \(Self.title(section.driver)) caches?") }
                .controlSize(.small).disabled(list.deleting)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(Theme.surfaceRaised)
    }

    private func row(_ cache: SharedCache) -> some View {
        let isSelected = selection.contains(cache.id)
        let name = Self.name(cache, list)
        return Button {
            if isSelected { selection.remove(cache.id) } else { selection.insert(cache.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Theme.ember : Theme.textSecondary)
                Text(name).font(.system(size: 12)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                Text(cache.lastUsed.map { $0.formatted(.relative(presentation: .named)) } ?? "")
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize()
                Text(ShaderCacheCard.size(cache.bytes)).font(.system(size: 12)).monospacedDigit().foregroundStyle(Theme.text)
                    .frame(minWidth: 70, alignment: .trailing)
            }
            .padding(.leading, 30).padding(.trailing, 12).padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(isSelected ? Theme.fill : .clear)
        }
        .buttonStyle(.plain)
        .help("\(name)\n\(cache.name)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: cache.path)]) }
        }
    }

    private static func name(_ cache: SharedCache, _ list: SharedCacheList) -> String {
        let games = list.games(of: cache)
        return games.isEmpty ? cache.name : games.joined(separator: ", ")
    }

    private static func total(_ caches: [SharedCache]) -> String { ShaderCacheCard.size(caches.reduce(0) { $0 + $1.bytes }) }
}
