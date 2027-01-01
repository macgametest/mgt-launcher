import SwiftUI

// MARK: Winetricks window and Wine's own tools per setup

/// One Winetricks verb (launch.py --winetricks-verbs).
struct WinetricksVerb: Identifiable, Decodable, Hashable {
    var category: String
    var name: String
    var description: String
    var id: String { name }
}

@MainActor
final class WinetricksModel: ObservableObject {
    let prefix: URL
    let title: String
    @Published var verbs: [WinetricksVerb] = []
    @Published var installed: Set<String> = []
    @Published var version = ""
    @Published var selected: Set<String> = []
    @Published var search = ""
    @Published var category = "all"
    @Published var installedOnly = false
    @Published var force = false
    @Published var backUpFirst = true
    @Published var output: [String] = []
    @Published var running = false
    @Published var downloading = false
    @Published var lastSucceeded: [String] = []
    @Published var message: String?

    static let categories: [(id: String, title: String)] = [("all", "All"), ("dlls", "DLLs & components"),
                                                             ("fonts", "Fonts"), ("settings", "Settings"), ("apps", "Apps")]
    /// Verbs the Windows Runtimes sheet also installs (from the app's own bundle, no download).
    static let alsoInRuntimes: Set<String> = ["vcrun2005", "vcrun2008", "vcrun2010", "vcrun2012", "vcrun2013", "vcrun2015",
                                              "vcrun2017", "vcrun2019", "vcrun2022", "d3dx9", "d3dx10", "d3dx11_43",
                                              "d3dcompiler_43", "physx", "openal"]

    init(prefix: URL, title: String) {
        self.prefix = prefix
        self.title = title
        readInstalled()
    }

    var downloaded: Bool { FileManager.default.fileExists(atPath: Paths.tools.appendingPathComponent("winetricks").path) }

    var shown: [WinetricksVerb] {
        verbs.filter { verb in
            (category == "all" || verb.category == category)
                && (!installedOnly || installed.contains(verb.name))
                && (search.isEmpty || verb.name.localizedCaseInsensitiveContains(search)
                    || verb.description.localizedCaseInsensitiveContains(search))
        }
    }

    func readInstalled() {
        let log = (try? String(contentsOf: prefix.appendingPathComponent("winetricks.log"), encoding: .utf8)) ?? ""
        installed = Set(log.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) })
    }

    func loadVerbs() {
        guard downloaded else { return }
        var found: [WinetricksVerb] = []
        message = "Reading Winetricks' list…"
        Engine.shared.runTask(["--winetricks-verbs"], onLine: { [weak self] line in
            if line.hasPrefix("verb "), let data = line.dropFirst(5).data(using: .utf8),
               let verb = try? JSONDecoder().decode(WinetricksVerb.self, from: data) { found.append(verb) }
            if line.hasPrefix("winetricks-version ") { self?.version = String(line.dropFirst("winetricks-version ".count)) }
        }) { [weak self] code in
            self?.verbs = found
            self?.message = code == 0 ? nil : "Winetricks' list could not be read (exit \(code)). The log has details."
        }
    }

    /// Downloads Winetricks (first use, after the user agreed) or its newest release (Update Winetricks).
    func download() {
        downloading = true
        message = "Downloading Winetricks from github.com/Winetricks…"
        Engine.shared.report("Winetricks: downloading the latest release")
        Engine.shared.runTask(["--winetricks-download"], onLine: { [weak self] line in
            if line.hasPrefix("winetricks-version ") { self?.version = String(line.dropFirst("winetricks-version ".count)) }
        }) { [weak self] code in
            self?.downloading = false
            if code == 0 {
                self?.message = nil
                self?.loadVerbs()
            } else {
                self?.message = "Winetricks could not be downloaded (exit \(code)). Check the internet connection and try again."
            }
        }
    }

    func run() {
        let verbs = verbs.map(\.name).filter { selected.contains($0) }
        let engine = Engine.shared
        guard !verbs.isEmpty, !engine.isBusy else { return }
        running = true
        output = []
        lastSucceeded = []
        message = nil
        engine.taskTitle = "Winetricks"
        engine.report("Winetricks in \(title): \(verbs.joined(separator: " "))")
        func start() {
            output.append("Winetricks \(verbs.joined(separator: " "))…")
            engine.runTask(["--winetricks", verbs.joined(separator: ","), "--prefix", prefix.path] + (force ? ["--force"] : []),
                           onLine: { [weak self] line in
                if line.hasPrefix("wt ") { self?.append(String(line.dropFirst(3))) }
                else if line.hasPrefix("Cannot") || line.hasPrefix("Not offered") { self?.append(line) }
            }) { [weak self] code in
                guard let self else { return }
                engine.taskTitle = nil
                self.running = false
                self.readInstalled()
                if code == 0 {
                    self.lastSucceeded = verbs
                    self.selected = []
                    self.message = "Done. Copy as Fix gives these verbs for the game's profile."
                    engine.status = "Winetricks: \(verbs.joined(separator: ", ")) installed in “\(self.title)”."
                } else {
                    self.message = "Winetricks ended with exit \(code). The output above says why."
                    engine.status = "Winetricks did not finish (exit \(code))."
                }
            }
        }
        if backUpFirst {
            append("Backing up “\(title)” first (an instant copy)…")
            engine.runTask(["--backup-setup", title, "--prefix", prefix.path], onLine: { [weak self] line in
                if line.hasPrefix("backup ") { self?.append("Backup: \(URL(fileURLWithPath: String(line.dropFirst(7))).lastPathComponent)") }
            }) { [weak self] code in
                if code == 0 { start() } else {
                    engine.taskTitle = nil
                    self?.running = false
                    self?.message = "The backup could not be made, so Winetricks didn't run."
                }
            }
        } else {
            start()
        }
    }

    /// Cancel: stops the setup's Wine, which ends Winetricks.
    func cancel() {
        let process = Process()
        process.executableURL = Paths.resources.appendingPathComponent("wine/bin/wineserver")
        process.arguments = ["-k"]
        process.environment = ["WINEPREFIX": prefix.path]
        try? process.run()
        append("Cancelled: the setup's Wine was stopped.")
    }

    private func append(_ line: String) {
        output.append(line)
        if output.count > 4000 { output.removeFirst(output.count - 4000) }
    }

    /// The verbs that worked, as an entry for the game's profile (its game fixes list).
    var fixSnippet: String {
        "\"winetricks\": [" + lastSucceeded.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
    }
}

/// The window for one setup; its value is "<setup folder>|<title>".
struct WinetricksWindow: View {
    @StateObject private var model: WinetricksModel
    @ObservedObject private var engine = Engine.shared
    @State private var asked = false

    init(value: String) {
        let parts = value.split(separator: "|", maxSplits: 1).map(String.init)
        _model = StateObject(wrappedValue: WinetricksModel(prefix: URL(fileURLWithPath: parts.first ?? ""),
                                                           title: parts.count > 1 ? parts[1] : "Wine setup"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Winetricks — \(model.title)").font(.headline).foregroundStyle(Theme.text)
                    Text("Changes apply to every game in this Wine setup. Graphics verbs aren't offered: MGT Launcher picks graphics per launch.")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if model.downloaded {
                    Text(model.version.isEmpty ? "" : "Winetricks \(model.version)").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    Button("Update Winetricks") { model.download() }.buttonStyle(QuietButtonStyle(small: true))
                        .disabled(model.downloading || model.running)
                        .help("Downloads Winetricks' newest release from github.com/Winetricks")
                }
            }
            if !model.downloaded {
                downloadPrompt
            } else {
                HStack(spacing: 8) {
                    TextField("Search", text: $model.search).textFieldStyle(.mgt).frame(width: 200)
                    Picker("", selection: $model.category) {
                        ForEach(WinetricksModel.categories, id: \.id) { Text($0.title).tag($0.id) }
                    }
                    .labelsHidden().fixedSize()
                    Toggle("Installed only", isOn: $model.installedOnly).toggleStyle(.checkbox)
                    Spacer()
                    Text("\(model.selected.count) selected").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
                List(model.shown) { verb in
                    HStack(spacing: 8) {
                        Toggle("", isOn: Binding(get: { model.selected.contains(verb.name) },
                                                 set: { if $0 { model.selected.insert(verb.name) } else { model.selected.remove(verb.name) } }))
                            .toggleStyle(.checkbox).labelsHidden().disabled(model.running)
                        Text(verb.name).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.text).frame(width: 150, alignment: .leading)
                        Text(verb.description).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        Spacer()
                        if WinetricksModel.alsoInRuntimes.contains(verb.name) {
                            Text("Also in Windows Runtimes").font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                        }
                        if model.installed.contains(verb.name) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.ready).help("Installed in this setup")
                        }
                    }
                }
                .frame(minHeight: 220)
                HStack(spacing: 14) {
                    Toggle("Install again (--force)", isOn: $model.force).toggleStyle(.checkbox)
                    Toggle("Back up the setup first", isOn: $model.backUpFirst).toggleStyle(.checkbox)
                        .help("An instant copy in Backups/Wine setups (no extra space until they differ), so the change can be undone")
                    Spacer()
                }
                .font(.system(size: 12)).disabled(model.running)
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(model.output.enumerated()), id: \.offset) { index, line in
                                Text(line).font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                                    .textSelection(.enabled).id(index)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }
                    .frame(height: 140)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.fill))
                    .onChange(of: model.output.count) { _, count in reader.scrollTo(count - 1, anchor: .bottom) }
                }
            }
            HStack {
                if let message = model.message {
                    Text(message).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }
                Spacer()
                if !model.lastSucceeded.isEmpty {
                    Button("Copy as Fix") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.fixSnippet, forType: .string)
                        model.message = "Copied: \(model.fixSnippet)"
                    }
                    .buttonStyle(QuietButtonStyle())
                    .help("The verbs that worked, for the game's profile, so other MGT users can get this fix")
                }
                if model.running {
                    Button("Cancel") { model.cancel() }.buttonStyle(QuietButtonStyle())
                }
                Button("Run Selected") { model.run() }.buttonStyle(EmberButtonStyle())
                    .disabled(model.selected.isEmpty || model.running || engine.isBusy || !model.downloaded)
                    .help(engine.isBusy && !model.running ? "Wait until the current game or task has finished" : "")
            }
        }
        .padding(18)
        .frame(minWidth: 760, minHeight: 600)
        .themed()
        .onAppear { if model.downloaded && model.verbs.isEmpty { model.loadVerbs() } }
    }

    private var downloadPrompt: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Download Winetricks?").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
            Text("Winetricks isn't part of MGT Launcher. It's downloaded once from its official site (github.com/Winetricks, about 1 MB) and kept in the MGT Launcher folder. Winetricks itself downloads what a verb needs (from Microsoft and others) when you run it.")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            Button(model.downloading ? "Downloading…" : "Download") { model.download() }
                .buttonStyle(EmberButtonStyle()).disabled(model.downloading)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surfaceRaised))
    }
}

/// Settings › Wine setups › Manage › Advanced: Wine's own tools and a backup.
@MainActor
enum SetupTools {
    static func open(_ tool: String, title: String, in url: URL, label: String) {
        let engine = Engine.shared
        guard !engine.isBusy else {
            Alerts.show("MGT Launcher is busy", "Wait until the current game or task has finished.")
            return
        }
        engine.taskTitle = title
        engine.status = "\(title) is open for “\(label)”. Games in it can start when it's closed."
        engine.report("\(title) in \(label)")
        engine.runTask(["--wine-tool", tool, "--prefix", url.path], onLine: { line in
            if line.hasPrefix("log ") { engine.report(String(line.dropFirst(4))) }
        }) { _ in
            engine.taskTitle = nil
            engine.status = "\(title) closed."
        }
    }

    static func backUp(_ url: URL, label: String) {
        let engine = Engine.shared
        guard !engine.isBusy else {
            Alerts.show("MGT Launcher is busy", "Wait until the current game or task has finished.")
            return
        }
        engine.taskTitle = "Backing up a Wine setup"
        var made: URL?
        engine.runTask(["--backup-setup", label, "--prefix", url.path], onLine: { line in
            if line.hasPrefix("backup ") { made = URL(fileURLWithPath: String(line.dropFirst(7))) }
        }) { code in
            engine.taskTitle = nil
            if code == 0, let made {
                engine.status = "Backed up “\(label)” to Backups/Wine setups."
                if Alerts.show("“\(label)” is backed up",
                               "An instant copy in the MGT Launcher folder, Backups/Wine setups/\(made.lastPathComponent). It takes no extra space until the two differ. To go back, replace the setup's folder with this copy while MGT Launcher is closed.",
                               buttons: ["OK", "Show in Finder"], style: .informational) == 1 {
                    NSWorkspace.shared.activateFileViewerSelecting([made])
                }
            } else {
                engine.status = "The backup of “\(label)” could not be made."
            }
        }
    }
}
