import AppKit
import SwiftUI

/// Remove with "Back up saves first": the backup ran unseen in the background and
/// the game went only when it ended (1.5 min for a 2.9 GB zip), so Remove looked like it did nothing. This window shows
/// the backup; the removal waits for it, Cancel stops it and keeps the game.
@MainActor
final class RemoveBackup: ObservableObject {
    enum Outcome { case backedUp, failed(String), cancelled }

    let game: Game
    let folders: [String]
    @Published private(set) var writtenBytes: Int64 = 0
    @Published private(set) var stopping = false
    private var process: Process?
    private var timer: Timer?
    private let started = Date()
    private let done: (Outcome) -> Void

    init(game: Game, folders: [String], done: @escaping (Outcome) -> Void) {
        self.game = game
        self.folders = folders
        self.done = done
    }

    func start() {
        let user = Saves.userFolder(game)
        let target = Saves.backupFolder(game)
        let folders = folders
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.measure(target) }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Saves.makeBackup(user: user, folders: folders, into: target, label: "before removing") { process in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.process = process
                    if self.stopping { process.terminate() }
                }
            }
            Task { @MainActor [weak self] in self?.finish(result) }
        }
    }

    func cancel() {
        stopping = true
        process?.terminate()
    }

    /// zip writes into the backup folder while it runs (a temporary file, renamed at the end): the newest file there.
    private func measure(_ folder: URL) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
        let sizes = files.compactMap { url -> Int64? in
            guard let values = try? url.resourceValues(forKeys: keys), let date = values.contentModificationDate,
                  date >= started.addingTimeInterval(-1) else { return nil }
            return Int64(values.fileSize ?? 0)
        }
        writtenBytes = sizes.max() ?? writtenBytes
    }

    private func finish(_ result: Result<URL, Error>) {
        timer?.invalidate()
        switch result {
        case .success(let url):
            Engine.shared.report("Saves: backed up \(game.name) (\(folders.joined(separator: ", "))) to \(url.lastPathComponent)")
            if var saved = GameLibrary.shared.game(game.id) {
                saved.lastBackup = Date()
                GameLibrary.shared.save(saved)
            }
            done(.backedUp)
        case .failure(let error):
            if stopping {
                Engine.shared.report("Saves: the backup of \(game.name) before removing was cancelled; nothing was removed")
                done(.cancelled)
            } else {
                Engine.shared.report("Saves: \(game.name) was not backed up: \(error.localizedDescription)")
                done(.failed(error.localizedDescription))
            }
        }
    }
}

struct RemoveBackupView: View {
    @ObservedObject var job: RemoveBackup

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Backing up \(job.game.name)'s saves")
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
            Text("\(job.game.name) is uninstalled when the backup is done.")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            ProgressView().progressViewStyle(.linear)
            HStack {
                Text(job.stopping ? "Stopping…"
                     : job.writtenBytes > 0 ? "\(ByteCountFormatter.string(fromByteCount: job.writtenBytes, countStyle: .file)) written"
                     : "Starting…")
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).monospacedDigit()
                Spacer()
                Button("Cancel") { job.cancel() }.buttonStyle(QuietButtonStyle()).disabled(job.stopping)
            }
            Text(job.folders.joined(separator: "\n"))
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                .lineLimit(4).truncationMode(.middle)
                .help(job.folders.joined(separator: "\n"))
        }
        .padding(18)
        .frame(width: 380, alignment: .leading)
    }
}

/// The window of one Remove backup; its close button cancels the backup.
@MainActor
final class RemoveBackupWindow: NSObject, NSWindowDelegate {
    private static var open: [RemoveBackupWindow] = []
    private let window: NSWindow
    private let job: RemoveBackup

    private init(job: RemoveBackup) {
        self.job = job
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Remove \(job.game.name)"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: RemoveBackupView(job: job).themed())
        WindowPlaces.center(window)
    }

    /// Backs up `folders`, then calls `done` on the main actor; the window is closed by then.
    static func run(_ game: Game, folders: [String], done: @escaping (RemoveBackup.Outcome) -> Void) {
        var controller: RemoveBackupWindow?
        let job = RemoveBackup(game: game, folders: folders) { outcome in
            if let controller {
                controller.window.delegate = nil
                controller.window.close()
                open.removeAll { $0 === controller }
            }
            done(outcome)
        }
        controller = RemoveBackupWindow(job: job)
        open.append(controller!)
        controller!.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        job.start()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        job.cancel()
        return false   // closes when zip has stopped
    }
}
