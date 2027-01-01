import SwiftUI

/// A game's DLL overrides as Wine writes them (`name=n,b;other=n;off=`), one entry per DLL.
struct DLLOverride: Identifiable, Hashable {
    var name: String
    var mode: Mode
    var id: String { name }

    enum Mode: String, CaseIterable, Identifiable {
        case builtin = "b", native = "n", nativeThenBuiltin = "n,b", builtinThenNative = "b,n", off = ""
        var id: String { rawValue }
        var title: String {
            switch self {
            case .builtin: return "Wine's"
            case .native: return "The game's"
            case .nativeThenBuiltin: return "The game's, then Wine's"
            case .builtinThenNative: return "Wine's, then the game's"
            case .off: return "Off"
            }
        }
        /// Wine also takes the long words and `d` for off.
        init(_ text: String) {
            let letters = text.lowercased().replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "native", with: "n").replacingOccurrences(of: "builtin", with: "b")
            switch letters {
            case "b": self = .builtin
            case "n": self = .native
            case "b,n": self = .builtinThenNative
            case "", "d", "disabled": self = .off
            default: self = .nativeThenBuiltin
            }
        }
    }

    static func parse(_ text: String) -> [DLLOverride] {
        var result: [DLLOverride] = []
        for entry in text.split(separator: ";") {
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let mode = Mode(parts.count > 1 ? String(parts[1]) : "n,b")
            for name in parts[0].split(separator: ",") {
                let clean = name.trimmingCharacters(in: .whitespaces).lowercased()
                guard !clean.isEmpty else { continue }
                result.removeAll { $0.name == clean }
                result.append(DLLOverride(name: clean, mode: mode))
            }
        }
        return result
    }

    static func text(_ overrides: [DLLOverride]) -> String {
        overrides.map { "\($0.name)=\($0.mode.rawValue)" }.joined(separator: ";")
    }
}

/// The DLL names a game's overrides can name: those beside the game's programs (read in the background, again each time
/// the DLL overrides window opens) and its Wine's (read once).
@MainActor
final class DLLNames: ObservableObject {
    static let shared = DLLNames()

    /// What was found beside a game's programs. Not complete when a folder couldn't be read (an unplugged drive, no
    /// program chosen): a name that isn't in `names` may be there after all.
    struct Found: Sendable, Equatable {
        var names: Set<String> = []
        var complete = false
    }

    @Published private var found: [[String]: Found] = [:]
    @Published private var wine: [String: Set<String>] = [:]
    private var reading: Set<[String]> = []

    func load(for game: Game, again: Bool = false) {
        let folders = Self.folders(of: game)
        if !folders.isEmpty, again || found[folders] == nil, reading.insert(folders).inserted {
            Task.detached {
                let result = Self.find(in: folders)
                await MainActor.run {
                    DLLNames.shared.reading.remove(folders)
                    if DLLNames.shared.found[folders] != result { DLLNames.shared.found[folders] = result }
                }
            }
        }
        let root = GroupStore.wineRoot(for: game).path
        if wine[root] == nil {
            wine[root] = []
            Task.detached {
                let base = URL(fileURLWithPath: root).appendingPathComponent("lib/wine")
                let names = Set(["x86_64-windows", "i386-windows", "aarch64-windows"].flatMap {
                    Self.dlls(Self.entries(base.appendingPathComponent($0).path) ?? [])
                })
                await MainActor.run { DLLNames.shared.wine[root] = names }
            }
        }
    }

    /// The Wine's names are empty until they are read.
    func names(for game: Game) -> (game: Found, wine: Set<String>) {
        (found[Self.folders(of: game)] ?? Found(), wine[GroupStore.wineRoot(for: game).path] ?? [])
    }

    /// Names that are neither the game's nor the Wine's (only once both lists are read in full).
    func unknown(in text: String, for game: Game) -> [String] {
        let known = names(for: game)
        guard known.game.complete, !known.wine.isEmpty else { return [] }
        return DLLOverride.parse(text).map(\.name).filter { !known.game.names.contains($0) && !known.wine.contains($0) }
    }

    // MARK: Where a game's DLLs are

    /// The folder of the program on the tile and, for a launcher's game, of the main program its launcher recorded
    /// (the tile's can be a starter in another folder).
    private static func folders(of game: Game) -> [String] {
        var result: [String] = []
        for path in [game.exePath, game.launcherProgram ?? ""] where !path.isEmpty {
            let folder = URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL.path
            if !result.contains(folder) { result.append(folder) }
        }
        return result
    }

    /// Sub-folders games keep their programs in (as GameSizes.folder, which goes the other way).
    nonisolated private static let programFolders: Set<String> = [
        "binaries", "win32", "win64", "wingdk", "x64", "x86", "bin", "bin32", "bin64", "build", "final", "retail",
        "shipping", "game", "program", "exe"]

    /// The DLLs in the folders themselves and in their program sub-folders that hold an .exe. An Unreal game's are in
    /// <Project>/Binaries/Win64. Only folders with these names are opened, three deep at most: no scan of the game.
    nonisolated static func find(in folders: [String]) -> Found {
        var result = Found(complete: true)
        func read(_ folder: String, depth: Int) {
            guard let entries = entries(folder) else {
                result.complete = false
                return
            }
            if depth == 0 || entries.contains(where: { $0.lowercased().hasSuffix(".exe") }) {
                result.names.formUnion(dlls(entries))
            }
            guard depth < 3 else { return }
            for entry in entries {
                let path = folder + "/" + entry, name = entry.lowercased()
                if programFolders.contains(name) {
                    if isFolder(path) { read(path, depth: depth + 1) }
                } else if depth == 0, name != "engine", isFolder(path + "/Binaries") {
                    read(path + "/Binaries", depth: 1)
                }
            }
        }
        for folder in folders { read(folder, depth: 0) }
        return result
    }

    nonisolated private static func entries(_ folder: String) -> [String]? {
        try? FileManager.default.contentsOfDirectory(atPath: folder)
    }

    nonisolated private static func isFolder(_ path: String) -> Bool {
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &folder) && folder.boolValue
    }

    nonisolated private static func dlls(_ files: [String]) -> [String] {
        files.filter { $0.lowercased().hasSuffix(".dll") }.map { String($0.dropLast(4)).lowercased() }
    }
}

/// The DLL overrides window, always the same size: the game's overrides on the left (a menu for what loads, ⊖), and on
/// the right a search that adds to them, so searching never moves or hides them. Empty search: the DLLs both the game
/// and its Wine have (the ones where a choice matters). A name that is nowhere can still be added. OK writes the field;
/// Cancel doesn't.
struct DLLOverridesSheet: View {
    @Binding var game: Game
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var names = DLLNames.shared
    @State private var overrides: [DLLOverride] = []
    @State private var search = ""
    @FocusState private var searching: Bool

    var body: some View {
        let known = names.names(for: game)
        VStack(alignment: .leading, spacing: 14) {
            Text("DLL Overrides · \(game.name)").font(.system(size: 15, weight: .semibold)).lineLimit(1)
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    caption("Your overrides · \(overrides.count)")
                    current(known).modifier(ListBox())
                }
                .frame(width: 396)
                VStack(alignment: .leading, spacing: 6) {
                    caption("Add a DLL")
                    TextField("", text: $search, prompt: Text("Find or type a name"))
                        .accessibilityLabel("Find or type a DLL name")
                        .textFieldStyle(.mgt).font(.system(size: 12, design: .monospaced))
                        .focused($searching)
                    results(known).modifier(ListBox())
                }
            }
            HStack {
                Text("Overrides win over the Graphics choice.").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                // Return while typing a name must not close the window, so OK has it only outside the search field
                // (and keeps its look there).
                Button("OK") {
                    game.dllOverrides = DLLOverride.text(overrides)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(searching ? nil : .defaultAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 448)
        .onAppear {
            overrides = DLLOverride.parse(game.dllOverrides)
            names.load(for: game, again: true)
            searching = true
        }
    }

    private typealias Known = (game: DLLNames.Found, wine: Set<String>)

    // MARK: The overrides

    @ViewBuilder private func current(_ known: Known) -> some View {
        if overrides.isEmpty {
            message("No overrides. Most games need none.")
        } else {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach($overrides) { $entry in
                            row(entry.name, known) {
                                Picker("", selection: $entry.mode) {
                                    ForEach([DLLOverride.Mode.nativeThenBuiltin, .native, .builtinThenNative, .builtin, .off]) {
                                        Text($0.title).tag($0)
                                    }
                                }
                                .pickerStyle(.menu).labelsHidden().controlSize(.small)
                                .frame(width: 176)
                                .accessibilityLabel("What loads for \(entry.name)")
                                let name = entry.name
                                Button { overrides.removeAll { $0.name == name } } label: { Self.icon("minus.circle") }
                                    .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
                                    .help("Remove this override")
                                    .accessibilityLabel("Remove \(name)")
                            }
                        }
                    }
                }
                .onChange(of: overrides.map(\.name)) { old, new in
                    // An added one is the last: show it.
                    if new.count > old.count, !old.isEmpty, let last = new.last { scroll.scrollTo(last) }
                }
            }
        }
    }

    // MARK: The search

    /// A result's id says whether it is added: a lazy list can keep showing a row's old state.
    private struct SearchResult: Identifiable {
        var name: String
        var added: Bool
        var id: String { "\(name)/\(added)" }
    }

    @ViewBuilder private func results(_ known: Known) -> some View {
        let typed = Self.clean(search)
        if typed.contains(where: { "=;,".contains($0) }) {
            message("Type one DLL name, without = ; or commas.")
        } else {
            let found = matches(typed, known)
            if found.isEmpty {
                message("Type to find a DLL.")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(found) { result in
                            row(result.name, known) {
                                if result.added {
                                    Text("Added").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                                } else {
                                    Button { add(result.name) } label: { Self.icon("plus.circle") }
                                        .buttonStyle(.plain).foregroundStyle(Theme.ember)
                                        .help("Add as \(DLLOverride.Mode.nativeThenBuiltin.title)")
                                        .accessibilityLabel("Add \(result.name)")
                                }
                            }
                        }
                    }
                }
                .id(typed)  // a new search starts at the top
            }
        }
    }

    private func matches(_ typed: String, _ known: Known) -> [SearchResult] {
        var result: [String]
        if typed.isEmpty {
            result = known.game.names.intersection(known.wine).sorted()
        } else {
            let hits = known.game.names.union(known.wine).filter { $0.contains(typed) }
            // Names that start with the text first; the text itself last when it is no known name
            result = hits.filter { $0.hasPrefix(typed) }.sorted() + hits.filter { !$0.hasPrefix(typed) }.sorted()
            if !hits.contains(typed) { result.append(typed) }
        }
        let taken = Set(overrides.map(\.name))
        return result.map { SearchResult(name: $0, added: taken.contains($0)) }
    }

    /// As Wine configuration does: a new override tries the game's DLL first, then Wine's.
    private func add(_ name: String) {
        guard !overrides.contains(where: { $0.name == name }) else { return }
        overrides.append(DLLOverride(name: name, mode: .nativeThenBuiltin))
    }

    private static func clean(_ text: String) -> String {
        let name = text.trimmingCharacters(in: .whitespaces).lowercased()
        return name.hasSuffix(".dll") ? String(name.dropLast(4)) : name
    }

    // MARK: Shared parts

    private func row<Controls: View>(_ name: String, _ known: Known, @ViewBuilder controls: () -> Controls) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.text)
                        .lineLimit(1).truncationMode(.middle).help(name)
                    if let place = Self.place(name, known) {
                        Text(place.text).font(.system(size: 11)).lineLimit(1)
                            .foregroundStyle(place.warning ? Theme.warning : Theme.textSecondary)
                            .help(place.warning ? "Not found in the game's folders or in its Wine. It can still be used." : "")
                    }
                }
                Spacer(minLength: 0)
                controls()
            }
            .padding(.horizontal, 10)
            .frame(height: 42)
            Rectangle().fill(Theme.stroke).frame(height: 1)
        }
    }

    /// Where a DLL is; nil while that isn't known (Wine's list not read yet, or a folder of the game can't be read).
    private static func place(_ name: String, _ known: Known) -> (text: String, warning: Bool)? {
        let inGame = known.game.names.contains(name), inWine = known.wine.contains(name)
        guard !known.wine.isEmpty, inGame || known.game.complete else { return nil }
        switch (inGame, inWine) {
        case (true, true): return ("In the game and Wine", false)
        case (true, false): return ("Only in the game", false)
        case (false, true): return ("Only in Wine", false)
        case (false, false): return ("Check the spelling", true)
        }
    }

    /// A row's button: all of its 24 x 24 takes the click, not only the symbol's lines.
    private static func icon(_ name: String) -> some View {
        Image(systemName: name).frame(width: 24, height: 24).contentShape(Rectangle())
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            .multilineTextAlignment(.center).padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Both lists' box: it takes the room there is, whatever is in it.
    private struct ListBox: ViewModifier {
        func body(content: Content) -> some View {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Theme.fill, in: shape)
                .clipShape(shape)
                .overlay(shape.strokeBorder(Theme.stroke))
        }
    }
}
