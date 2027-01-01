import SwiftUI

/// Downloads in one place: a label in the library's status bar ("2 downloading · 48%")
/// opens a panel above it with every store download, update and file check, running and paused, and the ones that
/// ended (installed or failed) until they are cleared or the app quits. Downloads run side by side, as before (a queue
/// waits for a later version: FUTURE.md 10). Everything here follows `Stores.installs` and `Stores.ended`; nothing polls.

/// Whether the panel is open; remembered between starts.
enum DownloadsPanelState {
    static let key = "downloadsPanelOpen"
}

/// The status bar's label: hidden while there is nothing to show.
struct DownloadsBadge: View {
    @ObservedObject private var stores = Stores.shared
    @AppStorage(DownloadsPanelState.key) private var open = true

    private var running: [InstallProgress] { stores.installs.values.filter { !$0.paused } }

    private var text: String? {
        let paused = stores.installs.count - running.count
        if !running.isEmpty {
            let percent = Int(running.map(\.percent).reduce(0, +) / Double(running.count))
            let what = running.allSatisfy { $0.action == "Verifying" || $0.action == "Repairing" } ? "checking" : "downloading"
            return "\(running.count) \(what) · \(percent)%" + (paused > 0 ? " · \(paused) paused" : "")
        }
        if paused > 0 { return "\(paused) paused" }
        if !stores.ended.isEmpty {
            let failed = stores.ended.filter { !$0.ok }.count
            return failed > 0 ? "\(failed) download\(failed == 1 ? "" : "s") failed" : "\(stores.ended.count) finished"
        }
        return nil
    }

    var body: some View {
        if let text {
            Button { open.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.circle")
                    Text(text).monospacedDigit()
                    Image(systemName: open ? "chevron.down" : "chevron.up").font(.system(size: 8, weight: .bold))
                }
                .font(.system(size: 11))
                .foregroundStyle(stores.ended.contains { !$0.ok } && running.isEmpty ? Theme.error : Theme.ember)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Capsule().fill(Theme.ember.opacity(0.12)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(open ? "Hide downloads" : "Show downloads")
            .accessibilityLabel("Downloads: \(text)")
        }
    }
}

/// The panel above the status bar, at the library's bottom left.
struct DownloadsPanel: View {
    @ObservedObject private var stores = Stores.shared
    @AppStorage(DownloadsPanelState.key) private var open = true

    /// Running first, then paused, each oldest first; ended ones after them, oldest first.
    private var rows: [(id: String, progress: InstallProgress)] {
        stores.installs.map { (id: $0.key, progress: $0.value) }
            .sorted { a, b in
                if a.progress.paused != b.progress.paused { return !a.progress.paused }
                return a.progress.started < b.progress.started
            }
    }

    var body: some View {
        if open && (!stores.installs.isEmpty || !stores.ended.isEmpty) {
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(rows, id: \.id) { row in
                            DownloadRow(gameID: row.id, progress: row.progress)
                        }
                        ForEach(stores.ended) { ended in
                            EndedRow(ended: ended)
                        }
                    }
                }
                .frame(maxHeight: 300)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 460)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surfaceRaised))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.stroke))
            .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var header: some View {
        let running = stores.installs.values.filter { !$0.paused }
        let paused = stores.installs.count - running.count
        let speed = running.map(\.speedMiB).reduce(0, +) * 1_048_576 / 1_000_000
        var title = running.isEmpty ? (paused > 0 ? "Paused" : "Downloads")
            : "Downloading \(running.count) game\(running.count == 1 ? "" : "s")"
        if running.isEmpty && paused == 0 { title = "Downloads" }
        var detail: [String] = []
        if paused > 0 && !running.isEmpty { detail.append("\(paused) paused") }
        if speed > 0 { detail.append(String(format: "%.1f MB/s", speed)) }
        let pausable = stores.installs.contains { !$0.value.paused && $0.value.pid > 0 }
        let resumable = stores.installs.contains { $0.value.paused }
        return HStack(spacing: 8) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1).fixedSize()
            if !detail.isEmpty {
                Text(detail.joined(separator: " · ")).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).monospacedDigit()
                    .lineLimit(1).fixedSize()
            }
            Spacer()
            if pausable {
                Button("Pause All") { for id in stores.installs.keys { stores.pauseInstall(id) } }
                    .buttonStyle(QuietButtonStyle())
            } else if resumable {
                Button("Resume All") { for (id, p) in stores.installs where p.paused { stores.resumeInstall(id) } }
                    .buttonStyle(QuietButtonStyle())
            }
            if !stores.ended.isEmpty {
                Button("Clear") { stores.clearEnded() }.buttonStyle(QuietButtonStyle())
                    .help("Remove the finished and failed rows")
            }
            Button { open = false } label: { Image(systemName: "chevron.down") }
                .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
                .help("Hide downloads").accessibilityLabel("Hide downloads")
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }
}

/// A cover thumbnail for a panel row.
private struct RowCover: View {
    let gameID: String
    let title: String
    @ObservedObject private var covers = Covers.shared

    var body: some View {
        CoverImage(image: GameLibrary.shared.game(gameID).flatMap { covers.image(for: $0) }, title: title, compact: true)
            .frame(width: 30, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

private struct DownloadRow: View {
    let gameID: String
    let progress: InstallProgress
    @ObservedObject private var stores = Stores.shared

    private var location: URL? {
        if let path = stores.downloads[gameID]?.folder { return URL(fileURLWithPath: path, isDirectory: true) }
        return GameLibrary.shared.game(gameID)?.installFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            RowCover(gameID: gameID, title: progress.title)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(progress.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    Tag(progress.store.short)
                    Tag(progress.paused ? "Paused" : progress.action)
                }
                Bar(fraction: progress.percent / 100, color: progress.paused ? Theme.textSecondary : Theme.ember)
                Text(detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1).monospacedDigit()
                    .truncationMode(.middle)
                    .help(location?.path ?? "")
            }
            Spacer(minLength: 4)
            if progress.paused {
                IconButton("play.fill", help: "Resume") { stores.resumeInstall(gameID) }
            } else if progress.pid > 0 {
                IconButton("pause.fill", help: "Pause") { stores.pauseInstall(gameID) }
            }
            IconButton("xmark", help: progress.isFirstInstall ? "Cancel the download" : "Stop") { stores.requestCancel(gameID) }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .overlay(alignment: .top) { Rectangle().fill(Theme.stroke).frame(height: 1) }
        .contentShape(Rectangle())
        .onTapGesture { AppState.shared.selectedGameID = gameID }
    }

    /// "41.2 of 66.4 GB · 22.0 MB/s · 19 min left · Games › Xbox Games"
    private var detail: String {
        var parts = progress.text.replacingOccurrences(of: "\n", with: " · ").components(separatedBy: " · ")
        // The first part repeats what the tags say ("Installing 4%", "Paused · 4%"): keep only the percent.
        if let first = parts.first, let percent = first.split(separator: " ").last, first.hasSuffix("%") {
            parts[0] = String(percent)
        }
        parts.removeAll { $0 == "Paused" }
        if let location { parts.append(InstallFolders.shortPath(location)) }
        return parts.joined(separator: " · ")
    }
}

private struct EndedRow: View {
    let ended: Stores.EndedDownload
    @ObservedObject private var stores = Stores.shared
    @Environment(\.openWindow) private var openWindow

    private var game: Game? { GameLibrary.shared.game(ended.id) }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            RowCover(gameID: ended.id, title: ended.title)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(ended.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    Tag(ended.store.short)
                }
                if ended.ok {
                    Label("\(ended.action == "Updating" ? "Updated" : "Installed") \(ended.at.formatted(date: .omitted, time: .shortened))",
                          systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                } else {
                    Text("Did not finish" + (ended.reason.map { ": \($0)" } ?? "."))
                        .font(.system(size: 11)).foregroundStyle(Theme.error).lineLimit(2)
                        .help(ended.reason ?? "")
                }
            }
            Spacer(minLength: 4)
            if ended.ok, let game, game.isInstalled {
                Button("Play") { _ = Launcher.shared.play(game, saved: true) }.buttonStyle(QuietButtonStyle())
            } else if !ended.ok {
                Button("Log") { openWindow(id: "log") }.buttonStyle(QuietButtonStyle())
                if ended.action == "Installing", let game {
                    Button("Try Again") { Launcher.shared.install(game, from: ended.store) }.buttonStyle(QuietButtonStyle())
                }
            }
            IconButton("xmark", help: "Clear") { stores.clearEnded(ended.id) }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .overlay(alignment: .top) { Rectangle().fill(Theme.stroke).frame(height: 1) }
        .contentShape(Rectangle())
        .onTapGesture { AppState.shared.selectedGameID = ended.id }
    }
}

/// A thin progress bar in the theme's colour (the system bar draws grey while the window is not the key one).
private struct Bar: View {
    let fraction: Double
    let color: Color
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.stroke)
                Capsule().fill(color).frame(width: max(4, geo.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 5)
    }
}

private struct Tag: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(Theme.stroke))
    }
}

private struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    init(_ symbol: String, help: String, action: @escaping () -> Void) {
        self.symbol = symbol; self.help = help; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).frame(width: 22, height: 22)
                .background(Circle().fill(Theme.stroke))
        }
        .buttonStyle(.plain).foregroundStyle(Theme.text)
        .help(help).accessibilityLabel(help)
    }
}
