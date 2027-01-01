import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One log per game launch (Logs/Sessions), newest first, plus MGT Launcher's own log.
struct LogWindow: View {
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var log = LogStore.shared
    /// An older session file larger than this shows only its end (the whole file is in Finder).
    private static let tailBytes = 4 << 20
    /// At most this many lines are drawn; a long log shows its newest ones.
    private static let shownLimit = 5_000
    @State private var fileTruncated = false
    @State private var sessions: [URL] = []
    @State private var selection: String = "current"
    @State private var fileLines: [String] = []
    @State private var filter = "all"
    @State private var search = ""
    @AppStorage("logFollow") private var follow = true

    private var isCurrent: Bool { selection == "current" }
    private var isApp: Bool { selection == "app" }

    private var sourceLines: [String] {
        if isCurrent { return log.sessionLines }
        if isApp { return log.appLines.isEmpty ? fileLines : log.appLines }
        return fileLines
    }

    /// The newest matching lines, at most shownLimit, found from the end so a long log is not scanned to the start.
    private var shownLines: [String] {
        var shown: [String] = []
        for line in sourceLines.reversed() {
            let kind = Engine.kind(of: line)
            switch filter {
            case "errors": if kind != .error { continue }
            case "warnings": if kind == .info { continue }
            default: break
            }
            if !search.isEmpty && !line.localizedCaseInsensitiveContains(search) { continue }
            shown.append(line)
            if shown.count >= Self.shownLimit { break }
        }
        return shown.reversed()
    }

    var body: some View {
        let shown = shownLines
        let source = sourceLines
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("Session", selection: $selection) {
                    Text(engine.sessionURL.map { "Latest: " + Self.title($0) } ?? "Latest game (none yet)").tag("current")
                    Text("MGT Launcher (setup, stores, saves)").tag("app")
                    if !sessions.isEmpty { Divider() }
                    ForEach(sessions.filter { $0 != engine.sessionURL }, id: \.path) { url in
                        Text(Self.title(url)).tag(url.path)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 360)
                EmberSegmented(selection: $filter, options: [("all", "All"), ("warnings", "Warnings"), ("errors", "Errors")], compact: true)
                TextField("Search", text: $search)
                    .textFieldStyle(.mgt)
                    .frame(maxWidth: 220)
                Spacer()
                Toggle("Follow new lines", isOn: $follow)
                    .toggleStyle(.checkbox)
                    .foregroundStyle(Theme.text)
            }
            .padding(12)
            LogText(lines: shown, follow: follow)
                .background(Theme.logBackground)
                .overlay(alignment: .center) {
                    if shown.isEmpty {
                        Text(source.isEmpty ? "Nothing logged yet." : "No lines match.")
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            HStack(spacing: 8) {
                Text(footer(shown: shown.count, source: source.count))
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([selectedURL ?? Paths.logs]) }
                    .buttonStyle(QuietButtonStyle())
                Button("Copy") { copy() }.buttonStyle(QuietButtonStyle()).disabled(shown.isEmpty)
                Button("Save…") { save() }.buttonStyle(QuietButtonStyle()).disabled(shown.isEmpty)
                Button("Clear") { clear() }.buttonStyle(QuietButtonStyle()).disabled(source.isEmpty)
            }
            .padding(12)
            .background(Theme.surfaceRaised)
        }
        .background(Theme.background)
        .frame(minWidth: 760, minHeight: 440)
        .onAppear {
            engine.unseenErrors = 0
            reloadSessions()
        }
        .onChange(of: selection) { _, _ in loadFile() }
        .onChange(of: engine.sessionURL) { _, _ in
            reloadSessions()
            selection = "current"
        }
        .onChange(of: engine.unseenErrors) { _, count in
            if count > 0, NSApp.keyWindow?.title == "Log" { engine.unseenErrors = 0 }
        }
    }

    private var selectedURL: URL? {
        if isCurrent { return engine.sessionURL }
        if isApp { return Paths.appLog }
        return URL(fileURLWithPath: selection)
    }

    private func footer(shown: Int, source: Int) -> String {
        var text = shown >= Self.shownLimit ? "The newest \(shown) of \(source) lines" : "\(shown) of \(source) lines"
        if fileTruncated { text += " · the end of a large file; Show in Finder has all of it" }
        return text
    }

    static func title(_ url: URL) -> String {
        // "2026-10-25 14-03-11 DOOM (2016).log" → "DOOM (2016) — 2026-10-25 14:03"
        let name = url.deletingPathExtension().lastPathComponent
        let parts = name.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count == 3 else { return name }
        let time = parts[1].replacingOccurrences(of: "-", with: ":").prefix(5)
        let install = url.deletingLastPathComponent().lastPathComponent == "Installs" ? "Install: " : ""
        return "\(install)\(parts[2]) — \(parts[0]) \(time)"
    }

    private func reloadSessions() {
        // Game logs and install logs (Logs/Installs), newest first: both names begin with their date.
        let installs = Paths.logs.appendingPathComponent("Installs", isDirectory: true)
        sessions = [Paths.sessions, installs]
            .flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
            .filter { $0.pathExtension == "log" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        if log.sessionLines.isEmpty, engine.sessionURL == nil, let newest = sessions.first {
            selection = newest.path
        }
        loadFile()
    }

    /// Reads a session file in the background, only its last tailBytes (a 300 MB trace log took 16 GB as lines).
    private func loadFile() {
        guard !isCurrent, let url = selectedURL else {
            fileLines = []
            fileTruncated = false
            return
        }
        let limit = Self.tailBytes
        DispatchQueue.global(qos: .userInitiated).async {
            var truncated = false
            var lines: [String] = []
            if let handle = try? FileHandle(forReadingFrom: url) {
                let size = (try? handle.seekToEnd()) ?? 0
                let start = size > UInt64(limit) ? size - UInt64(limit) : 0
                truncated = start > 0
                try? handle.seek(toOffset: start)
                let data = (try? handle.readToEnd()) ?? Data()
                try? handle.close()
                let text = String(decoding: data, as: UTF8.self)
                lines = text.split(whereSeparator: \.isNewline).map(String.init)
                if truncated, !lines.isEmpty { lines.removeFirst() }   // a cut line
            }
            DispatchQueue.main.async {
                guard selectedURL == url else { return }
                fileLines = lines
                fileTruncated = truncated
            }
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(shownLines.joined(separator: "\n"), forType: .string)
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (selectedURL?.deletingPathExtension().lastPathComponent ?? "MGT Launcher log") + ".txt"
        panel.allowedContentTypes = [.plainText]
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        let text = shownLines.joined(separator: "\n") + "\n"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try text.write(to: url, atomically: true, encoding: .utf8) } catch {
            Alerts.show("The log was not saved", error.localizedDescription)
        }
    }

    /// The live log is cleared in the window; an older session's file is deleted after asking.
    private func clear() {
        if isCurrent || isApp {
            engine.clearCurrentLog()
            if isApp { try? Data().write(to: Paths.appLog) }
            fileLines = []
            return
        }
        guard let url = selectedURL else { return }
        let answer = Alerts.show("Delete this log?", Self.title(url), buttons: ["Delete", "Cancel"])
        guard answer == 0 else { return }
        try? FileManager.default.removeItem(at: url)
        selection = "current"
        reloadSessions()
    }
}
