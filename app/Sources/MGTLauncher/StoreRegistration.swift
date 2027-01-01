import AppKit
import SwiftUI

/// Registers a copy of an Epic or Amazon game with the store's tool (Legendary, nile), step by step in a small
/// window: the tool's record of the game is removed first, wherever it points (no game file is touched),
/// then the tool registers the chosen folder (`legendary import`, `nile import`). The window shows each step, the
/// tool's latest line while it works, and the end: registered, refused (with the tool's own reason) or no answer
/// within the time limit (the tool is then stopped). One registration per game at a time.
@MainActor
final class StoreRegistration: ObservableObject {
    enum StepState { case waiting, running, done, failed, skipped }
    enum Outcome: Equatable { case registered, failed(String), timedOut }

    let store: Store
    let id: String
    let title: String
    let folder: URL
    let oldFolder: URL?
    @Published var removeState: StepState = .waiting
    @Published var importState: StepState = .waiting
    @Published var detail = ""
    @Published var outcome: Outcome?

    private var process: Process?
    private var timer: Task<Void, Never>?
    private var completion: (Bool) -> Void
    private static var running: [String: StoreRegistration] = [:]

    /// Legendary only fetches Epic's file list; nile checks every file of the game first.
    var timeLimit: Int { store == .amazon ? 1200 : 60 }
    var timeLimitText: String { store == .amazon ? "\(timeLimit / 60) minutes" : "\(timeLimit) seconds" }

    private init(store: Store, id: String, title: String, folder: URL, completion: @escaping (Bool) -> Void) {
        self.store = store
        self.id = id
        self.title = title
        self.folder = folder
        self.oldFolder = Stores.shared.storeRecordFolder(store, id: id)
        self.completion = completion
    }

    private static func key(_ store: Store, _ id: String) -> String { "\(store.rawValue):\(id)" }

    /// Whether this game is being registered now (its window is then brought to the front instead).
    static func isRunning(_ store: Store, _ id: String) -> Bool {
        guard running[key(store, id)] != nil else { return false }
        StoreRegistrationWindow.bringToFront(key(store, id))
        return true
    }

    /// Starts registering `folder` and shows the window. Completion: true when the store's tool registered it.
    static func start(store: Store, id: String, title: String, folder: URL, completion: @escaping (Bool) -> Void = { _ in }) {
        guard !isRunning(store, id) else { return }
        let job = StoreRegistration(store: store, id: id, title: title, folder: folder, completion: completion)
        running[key(store, id)] = job
        StoreRegistrationWindow.show(job, key: key(store, id))
        job.run()
    }

    /// Game window, "Launch with Epic login" turned on: the same check as at Play, offered as a choice.
    static func offer(for game: Game) {
        let stores = Stores.shared
        guard game.source == .epic, let id = game.epicAppName, let root = stores.storeRoot(of: game, store: .epic),
              !isRunning(.epic, id), !stores.storeRecordMatches(.epic, id: id, root: root) else { return }
        let text = mismatchText(store: .epic, id: id, title: game.name, root: root)
        guard stores.epicSignedIn else {
            Alerts.show("This copy is not registered with Epic", text + "\n\nSign in to Epic to register it. Until then the game starts without your Epic login.",
                        style: .informational)
            return
        }
        let answer = Alerts.show("Register this copy with Epic?", text + "\n\n" + registerNote(store: .epic, id: id),
                                 buttons: ["Register", "Not Now"], style: .informational)
        if answer == 0 { start(store: .epic, id: id, title: game.name, folder: root) }
    }

    /// "Epic has X at A, not at this copy (B)." / "Epic does not know this copy of X (B)."
    static func mismatchText(store: Store, id: String, title: String, root: URL) -> String {
        if let registered = Stores.shared.storeRecordFolder(store, id: id) {
            return "\(store.short) has \(title) at \(registered.path), not at this copy (\(root.path))."
        }
        return "\(store.short) does not know this copy of \(title) (\(root.path))."
    }

    static func registerNote(store: Store, id: String) -> String {
        (Stores.shared.storeRecordFolder(store, id: id) == nil ? "" : "\(store.short)'s old record is removed first. ")
            + (store == .amazon ? "Amazon checks the game's files, which can take a few minutes. " : "")
            + "No game files are moved or deleted."
    }

    var isFinished: Bool { outcome != nil }

    private func run() {
        let limit = timeLimit
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(limit) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.timedOut()
        }
        guard oldFolder != nil else {
            removeState = .skipped
            return register()
        }
        removeState = .running
        if store == .amazon {
            Stores.forgetRecord(id)
            removeState = Stores.amazonInstalled(id) == nil ? .done : .failed
            Engine.shared.report("Amazon: nile's old record of \(title) (\(oldFolder?.path ?? "")) removed; no game files touched")
            return register()
        }
        Stores.shared.epicDropRecord(app: id, title: title) { [weak self] gone in
            guard let self, self.outcome == nil else { return }
            self.removeState = gone ? .done : .failed
            self.register()
        }
    }

    private func register() {
        importState = .running
        let onLine: (String) -> Void = { [weak self] line in Task { @MainActor in self?.show(line) } }
        if store == .amazon {
            detail = "Checking the game's files with Amazon…"
            process = Stores.shared.amazonImport(id: id, folder: folder, onLine: onLine) { [weak self] ok in
                self?.ended(ok, reason: Stores.shared.amazonImportReason)
            }
        } else {
            detail = "Asking Epic for the game's file list…"
            process = Stores.shared.epicImport(app: id, folder: folder, onLine: onLine) { [weak self] ok in
                self?.ended(ok, reason: Stores.shared.epicImportReason)
            }
        }
    }

    private func ended(_ ok: Bool, reason: String?) {
        guard outcome == nil else { return }
        importState = ok ? .done : .failed
        let tool = store == .amazon ? "nile" : "Legendary"
        finish(ok ? .registered : .failed(reason ?? "\(tool) gave no reason. The Log window has its answer."))
    }

    /// The tool's latest progress or "INFO" line as live feedback; nothing that could carry sign-in data.
    private func show(_ line: String) {
        let folded = line.lowercased()
        guard outcome == nil, !folded.contains("token"), !folded.contains("code=") else { return }
        if let range = line.range(of: "] INFO: ") {
            detail = String(line[range.upperBound...])
        } else if line.contains("Progress:") {
            detail = line.trimmingCharacters(in: CharacterSet(charactersIn: "= ").union(.whitespaces))
        }
    }

    private func timedOut() {
        guard outcome == nil else { return }
        process?.terminate()
        if removeState == .running { removeState = .failed }
        if importState == .running { importState = .failed }
        finish(.timedOut)
    }

    private func finish(_ result: Outcome) {
        timer?.cancel()
        outcome = result
        detail = ""
        Self.running.removeValue(forKey: Self.key(store, id))
        let name = store.short
        switch result {
        case .registered: Engine.shared.report("\(name): \(title) registered at \(folder.path)")
        case .failed(let reason): Engine.shared.report("\(name): \(title) not registered at \(folder.path): \(reason)")
        case .timedOut: Engine.shared.report("\(name): \(title) not registered at \(folder.path): no answer within \(timeLimitText)")
        }
        completion(result == .registered)
    }
}

private struct StoreRegistrationView: View {
    @ObservedObject var job: StoreRegistration
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Registering \(job.title) with \(job.store.short)").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
            VStack(alignment: .leading, spacing: 10) {
                step(job.removeState, job.oldFolder.map { "Remove \(job.store.short)'s old record (\($0.path))" } ?? "No old record to remove")
                step(job.importState, "Register \(job.folder.path)")
                if !job.detail.isEmpty {
                    Text(job.detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                        .lineLimit(2).padding(.leading, 26)
                }
            }
            if let outcome = job.outcome {
                Text(message(outcome)).font(.system(size: 12))
                    .foregroundStyle(outcome == .registered ? Theme.ready : Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if job.outcome == nil {
                    Text("Stops by itself after \(job.timeLimitText) without an answer.")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Button(job.isFinished ? "Close" : "Working…", action: close)
                    .buttonStyle(EmberButtonStyle())
                    .disabled(!job.isFinished)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func message(_ outcome: StoreRegistration.Outcome) -> String {
        let name = job.store.short
        let old = job.oldFolder == nil ? "" : " \(name)'s old record stays removed."
        switch outcome {
        case .registered:
            return "Registered at \(job.folder.path)." + (job.store == .epic ? " The game starts with your Epic login." : " The game starts with Amazon's settings.")
        case .failed(let reason): return "\(name) did not register this copy: \(reason)\(old)"
        case .timedOut: return "\(name) did not answer within \(job.timeLimitText), so it was stopped. Nothing is registered.\(old) Try again later."
        }
    }

    @ViewBuilder private func step(_ state: StoreRegistration.StepState, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                switch state {
                case .running: ProgressView().controlSize(.small)
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.ready)
                case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.warning)
                case .skipped: Image(systemName: "minus.circle").foregroundStyle(Theme.textSecondary)
                case .waiting: Image(systemName: "circle").foregroundStyle(Theme.textSecondary)
                }
            }
            .frame(width: 16)
            Text(text).font(.system(size: 12)).foregroundStyle(state == .waiting ? Theme.textSecondary : Theme.text)
                .lineLimit(2).truncationMode(.middle)
        }
    }
}

/// The window of one registration; it closes only once the registration has ended.
@MainActor
final class StoreRegistrationWindow: NSObject, NSWindowDelegate {
    private static var open: [StoreRegistrationWindow] = []
    private let window: NSWindow
    private let job: StoreRegistration
    private let key: String

    private init(job: StoreRegistration, key: String) {
        self.job = job
        self.key = key
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Register with \(job.store.short)"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: StoreRegistrationView(job: job) { [weak self] in
            self?.window.close()
        }.themed())
        WindowPlaces.center(window)
    }

    static func show(_ job: StoreRegistration, key: String) {
        let controller = StoreRegistrationWindow(job: job, key: key)
        open.append(controller)
        controller.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    static func bringToFront(_ key: String) {
        open.first { $0.key == key }?.window.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { job.isFinished }

    func windowWillClose(_ notification: Notification) {
        Self.open.removeAll { $0 === self }
    }
}
