import AppKit
import SwiftUI

/// Check Games (View menu, Cmd-R): only when the user asks, every library game's files are checked off the main
/// thread, one at a time with a 2 s limit, so an unplugged or sleeping drive is reported instead of waited on. Games on
/// a drive that isn't mounted are known without touching any disk.
@MainActor
final class GameCheck: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    @Published private(set) var current = ""
    @Published private(set) var summary: String?
    @Published private(set) var missing = 0
    /// The games whose saved install folder was an old one and is right now.
    @Published private(set) var corrected: [String] = []
    private var task: Task<Void, Never>?

    func start() {
        let games = GameLibrary.shared.games.filter { !$0.exePath.isEmpty }
        running = true
        done = 0
        total = games.count
        summary = nil
        missing = 0
        corrected = []
        task = Task { [weak self] in
            // Mounted volumes once: a game under /Volumes/<name> on a volume that isn't there is missing, no disk access.
            let mounted = Set((FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? []).map(\.path))
            var found = 0, offline = 0, gone = 0
            for game in games {
                guard let self, !Task.isCancelled else { return }
                self.current = game.name
                let parts = game.exePath.split(separator: "/")
                let volume = parts.count > 1 && parts[0] == "Volumes" ? "/Volumes/\(parts[1])" : nil
                if let volume, !mounted.contains(volume) {
                    GameFiles.shared.markMissing(game.exePath)
                    offline += 1
                } else if await GameFiles.shared.check(game.exePath) {
                    found += 1
                    if await GameLibrary.shared.correctInstallFolder(game.id) { self.corrected.append(game.name) }
                } else {
                    gone += 1
                }
                self.done += 1
            }
            guard let self else { return }
            var text = "\(games.count) \(games.count == 1 ? "game" : "games") checked: \(found) found"
            if offline > 0 { text += ", \(offline) on a drive that isn't connected" }
            if gone > 0 { text += ", \(gone) not found" }
            self.summary = text + "."
            self.missing = offline + gone
            self.running = false
            GameLibrary.shared.objectWillChange.send()
        }
    }

    func cancel() {
        task?.cancel()
        running = false
        summary = "Stopped after \(done) of \(total) games."
        GameLibrary.shared.objectWillChange.send()
    }
}

/// Games last known as missing get a new look by themselves when a disk is connected, and one at a time from Check
/// Again (a missing game's menu and window). Only those games, one at a time with the 2 s limit; a game on a drive that
/// still isn't mounted is skipped without touching any disk. Nothing runs at start or when the app comes to the front.
@MainActor
enum MissingGames {
    private static var observer: NSObjectProtocol?
    private static var task: Task<Void, Never>?
    private static var again = false

    static func watchDisks() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification,
                                                                     object: nil, queue: .main) { note in
            let disk = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.lastPathComponent
            MainActor.assumeIsolated { recheck(after: disk) }
        }
    }

    /// Checks again every missing library game whose drive is there now; a disk mounted meanwhile runs it once more.
    static func recheck(after disk: String?) {
        if task != nil { again = true; return }
        task = Task {
            repeat {
                again = false
                await recheckOnce(after: disk)
            } while again
            task = nil
        }
    }

    private static func recheckOnce(after disk: String?) async {
        let missing = GameLibrary.shared.games.filter { !$0.exePath.isEmpty && GameFiles.shared.isKnownMissing($0.exePath) }
        guard !missing.isEmpty else { return }
        var back: [String] = []
        for game in missing where InstallFolders.missingDrive(URL(fileURLWithPath: game.exePath)) == nil {
            if await GameFiles.shared.check(game.exePath) { back.append(game.name) }
        }
        guard !back.isEmpty else { return }
        let names = back.count <= 3 ? back.joined(separator: ", ") : "\(back.prefix(3).joined(separator: ", ")) and \(back.count - 3) more"
        Engine.shared.report("\(disk.map { "Disk “\($0)” connected: " } ?? "")\(back.count) \(back.count == 1 ? "game is" : "games are") there again (\(names))")
        GameLibrary.shared.objectWillChange.send()
    }

    /// Check Again: one game's file, now. Says so when it is still not there.
    @discardableResult
    static func checkAgain(_ game: Game) async -> Bool {
        guard !game.exePath.isEmpty else { return false }
        let found = await GameFiles.shared.check(game.exePath)
        GameLibrary.shared.objectWillChange.send()
        if !found {
            let name = game.name.isEmpty ? "The game" : game.name
            let url = URL(fileURLWithPath: game.exePath)
            let message = InstallFolders.missingDrive(url).map { "The drive “\($0)” is not connected. Connect it, then check again." }
                ?? "Its file is not at \(game.exePath). If the game is on an external drive, connect it; Browse… in its window chooses another place."
            Alerts.notify("\(name) is still not found", message, style: .informational)
        }
        return found
    }
}

struct CheckGamesSheet: View {
    @StateObject private var check = GameCheck()
    @AppStorage("libraryShows") private var filter = LibraryFilter.installed
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var problems: [(id: String, name: String, problems: [String])] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Check Games").font(.headline).foregroundStyle(Theme.text)
            if let summary = check.summary {
                Text(summary).font(.system(size: 12)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                if !check.corrected.isEmpty {
                    Text("Saved install folder corrected: \(check.corrected.joined(separator: ", ")).")
                        .font(.system(size: 12)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                }
                if !problems.isEmpty {
                    Text("\(problems.count) \(problems.count == 1 ? "game's record doesn't" : "games' records don't") add up:")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(problems, id: \.id) { item in
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text)
                                        ForEach(item.problems, id: \.self) { line in
                                            Text(line).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    Spacer()
                                    Button("Open") { GameWindows.open(item.id, with: openWindow) }
                                        .buttonStyle(QuietButtonStyle(small: true))
                                        .help("Open \(item.name)'s window: Browse… there picks the right .exe and folder")
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            } else {
                ProgressView(value: Double(check.done), total: Double(max(check.total, 1))).tint(Theme.ember)
                Text(check.current.isEmpty ? "Starting…" : "Checking \(check.current)…")
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                Text("Each game's folder is looked at once; a drive that doesn't answer within 2 seconds counts as not connected.")
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if check.running {
                    Button("Cancel") { check.cancel() }.keyboardShortcut(.cancelAction)
                } else {
                    if check.missing > 0 && filter != .all {
                        Button("Show Them") { filter = .all; dismiss() }.buttonStyle(QuietButtonStyle())
                    }
                    Button("Done") { dismiss() }.buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .background(Theme.background)
        .quietFocus()
        .onAppear {
            check.start()
            problems = LibraryRecord.problems(GameLibrary.shared)
        }
        .onChange(of: check.running) { _, running in
            if !running { problems = LibraryRecord.problems(GameLibrary.shared) }
        }
    }
}
