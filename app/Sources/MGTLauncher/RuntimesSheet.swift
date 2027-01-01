import SwiftUI

// MARK: Windows runtimes of one Wine setup

/// One shipped runtime (Resources/redist/redist.json).
struct ShippedRuntime: Identifiable, Decodable {
    var id: String
    var title: String
    var version: String?
    var group: String?
    var covers: [String]?

    static func all() -> [ShippedRuntime] {
        struct List: Decodable { var items: [ShippedRuntime] }
        let url = Paths.resources.appendingPathComponent("redist/redist.json")
        guard let data = try? Data(contentsOf: url), let list = try? JSONDecoder().decode(List.self, from: data) else { return [] }
        return list.items
    }

    static let groups: [(id: String, title: String)] = [("vc", "Visual C++"), ("directx", "DirectX"), ("audio", "Audio and physics")]
}

/// What a setup's .mgt-runtimes.json says about one runtime.
enum RuntimeState: Equatable {
    case installed(date: String?, newer: Bool)
    case byGame
    case notInstalled
    case failed(Int)
    case running
    case waiting

    var text: String {
        switch self {
        case .installed(let date, let newer):
            return newer ? "Newer in this app" : "Installed" + (date.map { " " + RuntimeState.shortDate($0) } ?? "")
        case .byGame: return "Installed by a game"
        case .notInstalled: return "Not installed"
        case .failed(let code): return "Failed (\(code))"
        case .running: return "Installing…"
        case .waiting: return "Waiting"
        }
    }

    static func shortDate(_ stamp: String) -> String {
        let input = DateFormatter()
        input.dateFormat = "yyyy-MM-dd HH:mm"
        guard let date = input.date(from: stamp) else { return "" }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }
}

@MainActor
final class RuntimesModel: ObservableObject {
    let prefix: URL
    let runtimes = ShippedRuntime.all()
    @Published var states: [String: RuntimeState] = [:]
    @Published var selected: Set<String> = []
    @Published var working = false
    @Published var started: Date?
    @Published var message: String?

    init(prefix: URL) {
        self.prefix = prefix
        reload()
    }

    func reload() {
        let url = prefix.appendingPathComponent(".mgt-runtimes.json")
        let record = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let bundled = record["bundled"] as? [String: Any] ?? [:]
        let info = record["bundledInfo"] as? [String: [String: Any]] ?? [:]
        var states: [String: RuntimeState] = [:]
        for runtime in runtimes {
            if let code = (bundled[runtime.id] as? NSNumber)?.intValue {
                if [0, 1638, 3010].contains(code) {
                    let version = info[runtime.id]?["version"] as? String
                    states[runtime.id] = .installed(date: info[runtime.id]?["date"] as? String,
                                                    newer: version != nil && version != runtime.version)
                } else {
                    states[runtime.id] = .failed(code)
                }
            } else if let covers = runtime.covers, covers.contains(where: { (record[$0] as? NSNumber)?.intValue == 0 }) {
                states[runtime.id] = .byGame
            } else {
                states[runtime.id] = .notInstalled
            }
        }
        self.states = states
    }

    var updates: [String] { runtimes.filter { if case .installed(_, true) = states[$0.id] { return true }; return false }.map(\.id) }

    /// Not installed ones are installed, installed ones repaired; two engine runs, each one Wine session.
    func install(then done: @escaping () -> Void) {
        let chosen = runtimes.filter { selected.contains($0.id) }
        let fresh = chosen.filter { if case .installed = states[$0.id] { return false }; if case .byGame = states[$0.id] { return false }; return true }.map(\.id)
        let again = chosen.map(\.id).filter { !fresh.contains($0) }
        guard !chosen.isEmpty, !Engine.shared.isBusy else { return }
        working = true
        started = Date()
        message = nil
        for id in chosen.map(\.id) { states[id] = .waiting }
        let engine = Engine.shared
        engine.taskTitle = "Installing Windows runtimes"
        engine.report("Runtimes: \(chosen.map(\.title).joined(separator: ", ")) in \(prefix.lastPathComponent)")
        var failed = false
        func run(_ ids: [String], repair: Bool, next: @escaping () -> Void) {
            guard !ids.isEmpty else { return next() }
            engine.runTask(["--runtimes", ids.joined(separator: ","), "--prefix", prefix.path] + (repair ? ["--repair"] : []),
                           onLine: { [weak self] line in
                let parts = line.split(separator: " ").map(String.init)
                if parts.count >= 2, parts[0] == "runtime-start" { self?.states[parts[1]] = .running }
                if parts.count >= 3, parts[0] == "runtime-end", let code = Int(parts[2]) {
                    self?.states[parts[1]] = [0, 1638, 3010].contains(code) ? .installed(date: nil, newer: false) : .failed(code)
                    if ![0, 1638, 3010].contains(code) { failed = true }
                }
                if line.hasPrefix("log ") { engine.report(String(line.dropFirst(4))) }
            }) { _ in next() }
        }
        run(fresh, repair: false) {
            run(again, repair: true) { [weak self] in
                engine.taskTitle = nil
                engine.status = failed ? "Some runtimes did not install; see the log." : "The runtimes are installed."
                self?.working = false
                self?.selected = []
                self?.message = failed ? "Some didn't install. The log has the details." : "Done."
                self?.reload()
                done()
            }
        }
    }
}

/// "Runtimes…" (game window, next to Run an Installer…) and "Windows Runtimes…" (Settings › Wine setups): the shipped
/// runtimes of one setup, their state, and Install / Reinstall Selected. Load order stays per game (DLL overrides).
struct RuntimesSheet: View {
    let title: String
    @StateObject private var model: RuntimesModel
    @ObservedObject private var engine = Engine.shared
    @Environment(\.dismiss) private var dismiss

    init(prefix: URL, title: String) {
        self.title = title
        _model = StateObject(wrappedValue: RuntimesModel(prefix: prefix))
    }

    private var sharedBy: Int {
        GameLibrary.shared.games.filter { $0.prefixURL.standardizedFileURL.path == model.prefix.standardizedFileURL.path }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Windows Runtimes — \(title)").font(.headline).foregroundStyle(Theme.text)
                Text(sharedBy > 1 ? "Shared by \(sharedBy) games. Changes apply to all of them."
                                  : "Changes apply to every game that uses this Wine setup.")
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            }
            if model.runtimes.isEmpty {
                Text("This copy of the app has no shipped runtimes.").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(ShippedRuntime.groups, id: \.id) { group in
                        let rows = model.runtimes.filter { $0.group == group.id }
                        if !rows.isEmpty {
                            Text(group.title.uppercased()).font(.system(size: 10, weight: .semibold)).kerning(0.5)
                                .foregroundStyle(Theme.textSecondary)
                            ForEach(rows) { runtime in row(runtime) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 260)
            if model.working, let started = model.started {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Installing… \(WelcomeTime.clock(context.date.timeIntervalSince(started))) so far").monospacedDigit()
                    }
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
            } else if let message = model.message {
                Text(message).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
            HStack {
                Button("Select Updates") { model.selected = Set(model.updates) }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(model.updates.isEmpty || model.working)
                Spacer()
                Button(model.working ? "Close" : "Cancel") { dismiss() }
                    .buttonStyle(QuietButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Install / Reinstall Selected") { model.install {} }
                    .buttonStyle(EmberButtonStyle())
                    .disabled(model.selected.isEmpty || model.working || engine.isBusy)
                    .help(engine.isBusy && !model.working ? "Wait until the current game or task has finished" : "")
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func row(_ runtime: ShippedRuntime) -> some View {
        let state = model.states[runtime.id] ?? .notInstalled
        return HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { model.selected.contains(runtime.id) },
                                 set: { if $0 { model.selected.insert(runtime.id) } else { model.selected.remove(runtime.id) } })) {
                Text(runtime.title).foregroundStyle(Theme.text)
            }
            .toggleStyle(.checkbox)
            .disabled(model.working)
            Spacer()
            Text(runtime.version ?? "").font(.system(size: 11)).foregroundStyle(Theme.textSecondary).frame(width: 90, alignment: .leading)
            HStack(spacing: 4) {
                switch state {
                case .running: ProgressView().controlSize(.mini)
                case .installed(_, false), .byGame: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.ready)
                case .installed(_, true): Image(systemName: "arrow.up.circle.fill").foregroundStyle(Theme.ember)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.error)
                default: EmptyView()
                }
                Text(state.text).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
            .frame(width: 150, alignment: .leading)
        }
        .font(.system(size: 12))
    }
}

/// "0:07", "1:23" (shared by the setup screen and the Runtimes sheet).
enum WelcomeTime {
    /// The credits line, built from what is in this copy of the app: a part left out of release builds
    /// (DXVK) is named only when its files are here.
    static var builtOn: String {
        var parts = ["Wine", "FEX"]
        if GraphicsRuntime.carriesD3DMetal { parts.append("Apple's D3DMetal and CrossArchitecture") }
        parts.append("MGT DXMT")
        if GraphicsRuntime.hasMullion { parts.append("Mullion") }
        if GraphicsRuntime.hasDXVK { parts.append("DXVK") }
        parts += ["MGT Kiln", "MTLd3D", "WineMetalGL", "MoltenVK", "KosmicKrisp", "GStreamer", "Legendary"]
        return "Built on " + parts.joined(separator: ", ") + " and nile."
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}
