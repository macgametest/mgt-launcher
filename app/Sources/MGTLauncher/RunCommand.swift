import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: What is run

/// One command of Run a Command, as its window is filled in.
struct RunCommandEntry: Codable, Equatable {
    /// A file on the Mac, a Windows path (C:\…), or the name of a program Windows has (regedit).
    var command = ""
    var arguments = ""
    var variables: [String: String] = [:]
    /// The Wine setup's folder.
    var setup = ""

    static let extensions = ["exe", "msi", "bat", "cmd"]

    private static func isWindowsPath(_ text: String) -> Bool { text.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil }

    /// The command without the spaces and quotes around it, a ~ written out.
    var target: String {
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return text.hasPrefix("~") ? (text as NSString).expandingTildeInPath : text
    }

    /// The file on the Mac; nil for a Windows path or a program's name.
    var file: URL? { target.hasPrefix("/") ? URL(fileURLWithPath: target) : nil }

    /// "setup.exe", "regedit".
    var name: String { target.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? target }

    /// Why it can't run; nil: it can.
    var problem: String? {
        let text = target
        if text.isEmpty { return "Choose a file, or type a Windows tool's name." }
        if Self.isWindowsPath(text) { return nil }
        if let file {
            var folder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &folder) else { return "There is no file at this place." }
            if folder.boolValue || !Self.extensions.contains(file.pathExtension.lowercased()) { return "Only .exe, .msi, .bat and .cmd files run here." }
            return nil
        }
        return text.range(of: #"^[\w .+-]+$"#, options: .regularExpression) != nil ? nil
            : "Not a file and not a Windows program's name. Arguments go into their own field."
    }

    /// What decides which Wine and setup run is the launcher's (launch.py leaves these out too).
    static let refusedVariables: Set<String> = ["WINEPREFIX", "WINELOADER", "WINESERVER", "WINEARCH"]
}

/// The last ten commands, newest first, in Settings/run-commands.json. Arguments and values can hold a key: the file is
/// the user's alone (mode 600), and an exported launcher data file leaves it out (LauncherData.alwaysLeftOut).
@MainActor
final class RunCommandHistory: ObservableObject {
    static let shared = RunCommandHistory()
    nonisolated static let relativePath = "Settings/run-commands.json"
    static let limit = 10
    @Published private(set) var entries: [RunCommandEntry] = []
    private var file: URL { Paths.support.appendingPathComponent(Self.relativePath) }

    private init() {
        guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([RunCommandEntry].self, from: data) else { return }
        entries = saved.map { Self.paths($0) { DataFolderPath.resolved($0) } }
    }

    /// Paths into the data folder are saved relative, so they follow it to another place.
    private static func paths(_ entry: RunCommandEntry, _ change: (String) -> String) -> RunCommandEntry {
        var entry = entry
        entry.setup = change(entry.setup)
        if entry.command.hasPrefix("/") || entry.command.hasPrefix("Wine Setups/") { entry.command = change(entry.command) }
        return entry
    }

    func add(_ entry: RunCommandEntry) {
        entries = Array(([entry] + entries.filter { $0 != entry }).prefix(Self.limit))
        save()
    }

    func clear() {
        entries = []
        try? FileManager.default.removeItem(at: file)
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(entries.map { Self.paths($0) { DataFolderPath.stored($0) } }) else { return }
        _ = Paths.settingsFolder
        // Made with its rights, then put in place: it is never readable by others.
        let new = file.path + ".new"
        try? FileManager.default.removeItem(atPath: new)
        guard FileManager.default.createFile(atPath: new, contents: data, attributes: [.posixPermissions: 0o600]), rename(new, file.path) == 0 else {
            Engine.shared.report("Run a Command: the recent commands could not be saved")
            return
        }
    }
}

// MARK: The window's content

/// What the Run a Command window shows. One window; each place that opens it may choose the setup.
@MainActor
final class RunCommandModel: ObservableObject {
    static let shared = RunCommandModel()
    static let windowID = "run-command"

    @Published var entry = RunCommandEntry()
    @Published var adding = VariableEntry()
    /// The game it was opened from (its tile shows Stop while the command runs), and its setup when that is in no list.
    @Published private(set) var gameID: String?
    private var ownSetup: WindowsSetupRow?

    /// The toolbar and the File menu: the command stays as it was left, the setup used last.
    func open(with openWindow: OpenWindowAction) {
        gameID = nil
        ownSetup = nil
        if !setups.contains(where: { $0.id == entry.setup }) {
            let last = RunCommandHistory.shared.entries.first?.setup
            entry.setup = setups.first { $0.id == last }?.id ?? Paths.prefix.path
        }
        openWindow(id: Self.windowID)
    }

    /// A Wine setup's Manage menu.
    func open(in row: WindowsSetupRow, with openWindow: OpenWindowAction) {
        gameID = nil
        ownSetup = nil
        entry.setup = row.id
        openWindow(id: Self.windowID)
    }

    /// A game's window: in the game's setup.
    func open(for game: Game, with openWindow: OpenWindowAction) {
        gameID = game.id
        ownSetup = game.prefixKind == .separate ? WindowsSetupRow(url: game.prefixURL, title: game.setupName, kind: .separate) : nil
        entry.setup = game.prefixURL.path
        openWindow(id: Self.windowID)
    }

    /// The setups to choose from: the shared ones (prepared when needed), then the user's.
    var setups: [WindowsSetupRow] {
        [PrefixKind.newer, .older].map { WindowsSetupRow(url: $0 == .newer ? Paths.prefix : Paths.olderPrefix, title: $0.title, kind: $0) }
            + WineSetupStore.shared.setups.filter { !$0.isMissing }.map { WindowsSetupRow(url: $0.url, title: $0.displayName, custom: $0) }
            + (ownSetup.map { [$0] } ?? [])
    }
    var setup: WindowsSetupRow? { setups.first { $0.id == entry.setup } }

    /// How many games beside the one it was opened from use the chosen setup.
    var otherGames: Int {
        GameLibrary.shared.games.filter { $0.id != gameID && $0.prefixURL.path == entry.setup }.count
    }

    /// Keeps the command in Recent and runs it; false: something is missing.
    func run() -> Bool {
        guard entry.problem == nil, let row = setup else { return false }
        RunCommandHistory.shared.add(entry)
        Launcher.shared.runCommand(entry, in: row, gameID: gameID)
        return true
    }

    /// Add a Game with the program, its arguments, variables and setup filled in; false when such a window is open already.
    func addToLibrary(open: (String, String) -> Void) -> Bool {
        guard let file = entry.file, let row = setup else { return false }
        let entry = entry
        return GameWindows.openAdding(exe: file.path, open: open) { game in
            game.launchArguments = entry.arguments
            game.extraEnvironment = entry.variables
            if let custom = row.custom {
                game.prefixChoice = .custom
                game.wineSetupID = custom.id
            } else if let kind = row.kind, PrefixKind.shared.contains(kind) {
                game.prefixChoice = kind
            }
        }
    }

    func use(_ recent: RunCommandEntry) {
        entry = recent
        if setup == nil { entry.setup = Paths.prefix.path }
    }
}

extension Launcher {
    /// Runs a command once in a Wine setup. A setup that isn't there yet is prepared first, in the Preparing window.
    func runCommand(_ entry: RunCommandEntry, in row: WindowsSetupRow, gameID: String?) {
        guard !Engine.shared.isBusy, entry.problem == nil else { return }
        if WineSetupArchiveJobs.shared.isExporting(row.url) {
            Alerts.show("“\(row.title)” is being exported", "Programs can run in it when the export has finished.")
            return
        }
        let type = row.custom?.type
        var create = ["--check", "--prefix", row.url.path] + (type.map { ["--setup-type", $0.rawValue] } ?? [])
        if row.kind == .newer || row.kind == .older { create = ["--check"] + (row.kind == .older ? ["--older"] : []) }
        if let custom = row.custom { create += ["--windows-version", custom.windowsVersion.rawValue] }
        guard SetupPreparation.shared.ensureSetup(url: row.url, title: row.title, arguments: create, then: { [weak self] ready in
            if ready { self?.runCommand(entry, in: row, gameID: gameID) }
        }) else { return }
        Engine.shared.report("Run a Command: \(entry.name) in \(row.title) (\(row.url.path))")
        var arguments = ["--run-command", entry.target, "--prefix", row.url.path]
        if let type { arguments += ["--setup-type", type.rawValue] }
        let words = entry.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        // One word with "=", or the engine takes /S or -q for an option of its own.
        if !words.isEmpty { arguments.append("--command-args=\(words)") }
        for (name, value) in entry.variables.sorted(by: { $0.key < $1.key }) { arguments.append("--env=\(name)=\(value)") }
        let request = LaunchRequest(gameID: gameID ?? "wine-setup", title: entry.name, arguments: arguments,
                                    driverName: "", customDriver: false, watchDoomCrash: false,
                                    exeName: entry.name, prefixPath: row.url.path, isInstaller: true)
        Engine.shared.launch(request) { _ in }
    }
}

// MARK: The window

struct RunCommandWindow: View {
    @ObservedObject private var model = RunCommandModel.shared
    @ObservedObject private var history = RunCommandHistory.shared
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var setupStore = WineSetupStore.shared
    @ObservedObject private var library = GameLibrary.shared
    @State private var targeted = false
    @State private var refusal: String?
    /// Run was pressed with something missing: what, until it is right.
    @State private var tried = false
    @FocusState private var focus: Field?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    private enum Field { case command, name, value }
    private static let caption: CGFloat = 92

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                row("Command") {
                    HStack(spacing: 8) {
                        TextField("", text: $model.entry.command, prompt: Text("A file, or regedit, winecfg, cmd"))
                            .textFieldStyle(.mgt).font(.system(size: 12, design: .monospaced)).focused($focus, equals: .command)
                            .accessibilityLabel("Command")
                        Button("Choose…", action: choose).buttonStyle(QuietButtonStyle())
                    }
                    if tried || !model.entry.command.isEmpty, let problem = model.entry.problem {
                        Hint(problem, warning: tried)
                    } else {
                        Hint("Drop a file here, or type a Windows tool: regedit, winecfg, cmd")
                    }
                }
                row("Arguments") {
                    TextField("", text: $model.entry.arguments).textFieldStyle(.mgt).font(.system(size: 12, design: .monospaced))
                        .accessibilityLabel("Arguments")
                }
                row("Wine setup") {
                    Picker("", selection: $model.entry.setup) {
                        ForEach(model.setups) { Text($0.title).tag($0.id) }
                    }
                    .labelsHidden().fixedSize().accessibilityLabel("Wine setup")
                    let others = model.otherGames
                    if others > 0 {
                        Hint("\(others) \(model.gameID == nil ? "" : "other ")\(others == 1 ? "game uses" : "games use") this setup. What a program changes in it can't be undone.", warning: true)
                    }
                }
                Divider()
                row("Variables") { variables }
            }
            .padding(20)
            Divider()
            bar
        }
        .frame(width: 600)
        .background(Theme.background)
        .overlay { if targeted { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.ember, lineWidth: 2).padding(4) } }
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { Task { @MainActor in model.entry.command = url.path } }
            }
            return true
        }
        .onAppear { focus = .command }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).frame(width: Self.caption, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) { content() }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Variables

    @ViewBuilder private var variables: some View {
        ForEach(model.entry.variables.keys.sorted(), id: \.self) { key in
            HStack(spacing: 6) {
                Text(key).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                    .frame(width: 180, alignment: .leading).textSelection(.enabled)
                Text("=").foregroundStyle(Theme.textSecondary)
                TextField("", text: Binding(get: { model.entry.variables[key] ?? "" }, set: { model.entry.variables[key] = $0 }))
                    .textFieldStyle(.mgt).font(.system(size: 11, design: .monospaced)).accessibilityLabel("Value of \(key)")
                Button { model.entry.variables[key] = nil } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.plain).foregroundStyle(Theme.textSecondary).help("Remove \(key)").accessibilityLabel("Remove \(key)")
            }
        }
        HStack(spacing: 6) {
            TextField("", text: $model.adding.name, prompt: Text("NAME")).textFieldStyle(.mgt).accessibilityLabel("Variable name")
                .font(.system(size: 11, design: .monospaced)).frame(width: 180).focused($focus, equals: .name)
                .onSubmit { addVariable() }
                .onChange(of: model.adding.name) { refusal = nil; if model.adding.splitName() { focus = .value } }
            Text("=").foregroundStyle(Theme.textSecondary)
            TextField("", text: $model.adding.value, prompt: Text("value")).textFieldStyle(.mgt).accessibilityLabel("Variable value")
                .font(.system(size: 11, design: .monospaced)).focused($focus, equals: .value)
                .onSubmit { addVariable() }
                .onChange(of: model.adding.value) { before, _ in refusal = nil; if model.adding.splitValue(before: before) { focus = .value } }
            Button("Add") { addVariable() }.buttonStyle(QuietButtonStyle()).help("Add this variable (Return in either field)")
        }
        if let refusal { Hint(refusal, warning: true) }
        if !model.adding.waiting.isEmpty { Hint("\(model.adding.waiting.count) more from the paste: Return adds the one in the fields and brings the next.") }
    }

    /// False: what is in the fields was refused.
    @discardableResult private func addVariable() -> Bool {
        if RunCommandEntry.refusedVariables.contains(model.adding.name.trimmingCharacters(in: .whitespaces).uppercased()) {
            refusal = "The Wine setup above decides this one."
            return false
        }
        switch model.adding.take() {
        case .add(let variable):
            model.entry.variables[variable.name] = variable.value
            focus = model.adding.name.isEmpty ? .name : .value
        case .refused(let reason):
            refusal = reason
            return false
        case .nothing:
            break
        }
        return true
    }

    // MARK: Buttons

    private var bar: some View {
        HStack(spacing: 8) {
            Menu("Recent") {
                ForEach(Array(history.entries.enumerated()), id: \.offset) { _, entry in
                    Button([entry.name, entry.arguments].filter { !$0.isEmpty }.joined(separator: " ").prefix(70) + "") { model.use(entry) }
                }
                Divider()
                Button("Clear") { history.clear() }
            }
            .fixedSize().disabled(history.entries.isEmpty)
            .help("The last commands, with their arguments, variables and Wine setup")
            Button("Add to Library…", action: addToLibrary).buttonStyle(QuietButtonStyle())
                .disabled(model.entry.file?.pathExtension.lowercased() != "exe" || model.entry.problem != nil)
                .help("Keeps an .exe in your library, with its graphics and settings")
            Spacer(minLength: 8)
            if let busy { Text(busy).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
            Button("Cancel") { dismiss() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
            Button("Run", action: run).buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction).disabled(engine.isBusy)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(Theme.surfaceRaised)
    }

    private var busy: String? {
        engine.isBusy ? "Waits until \(engine.current?.title ?? engine.taskTitle ?? "the current task") has ended" : nil
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        panel.message = "Choose a Windows program, installer or batch file (.exe, .msi, .bat or .cmd)."
        panel.allowedContentTypes = RunCommandEntry.extensions.compactMap { UTType(filenameExtension: $0) }
        if let folder = model.entry.file?.deletingLastPathComponent() { panel.directoryURL = folder }
        guard panel.runModal() == .OK, let file = panel.url else { return }
        model.entry.command = file.path
    }

    private func run() {
        // Return in the variable fields adds; what is still in them when Run is pressed belongs to the command.
        if focus == .name || focus == .value, !model.adding.name.isEmpty || !model.adding.value.isEmpty { addVariable(); return }
        guard addVariable() else { return }
        tried = true
        guard model.entry.problem == nil, model.setup != nil else { return }
        tried = false
        dismiss()
        _ = model.run()
    }

    private func addToLibrary() {
        guard addVariable() else { return }
        if model.addToLibrary(open: { openWindow(id: $0, value: $1) }) { dismiss() } else {
            Alerts.show("Add a Game is already open", "Finish or close that window first, then choose Add to Library… again.")
        }
    }
}
