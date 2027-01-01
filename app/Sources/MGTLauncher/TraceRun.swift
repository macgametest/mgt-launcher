import AppKit
import SwiftUI

/// Run with Trace and Run with Log (debug builds): a start with Wine's and the drivers' logging for that start only.
/// launch.py applies a preset (engine/<kind>-presets.json, the user's file in Application Support/MGT Launcher over it)
/// and writes each run into its own folder in Logs/Traces or Logs/Runs.
/// - Trace: a Test Run with Wine's heavier channels; it takes the full game path (an open store launcher is closed).
/// - Log: a Test Run with light channels and the drivers' own logs; a store launcher's game starts inside the open
///   launcher, as Test Run does.
struct RunPresets {
    struct Preset: Identifiable, Hashable {
        let id: String
        let title: String
        let help: String
    }

    /// "engine/trace-presets.json" or "engine/log-presets.json" in the app's Resources.
    let shippedFile: String
    /// The user's file in the data folder ("Trace Presets.json").
    let userName: String
    /// The folder in Logs each run gets its own folder in.
    let folder: String
    let fallbackID: String
    /// The user's file the first time Edit Presets… opens it.
    let example: String

    static let trace = RunPresets(
        shippedFile: "engine/trace-presets.json", userName: "Trace Presets.json", folder: "Traces", fallbackID: "standard",
        example: """
        {
          "comment": "Your own Run with Trace presets. An entry with the id of a shipped preset (standard, light, graphics, video, protection, network, audio, files, full) replaces its fields; a new id adds a menu entry. Fields: title, help, winedebug, dxvk, env (more variables). Channels that can carry sign-in data are always switched off. After an edit: Reload Presets in the menu.",
          "presets": [
            {"id": "example", "title": "Example: Standard with DirectInput", "help": "An example entry; change or remove it.",
             "winedebug": "+timestamp,+pid,+tid,+loaddll,+process,+seh,err+all,+dinput,fixme-all", "dxvk": "info"}
          ]
        }

        """)

    static let log = RunPresets(
        shippedFile: "engine/log-presets.json", userName: "Log Presets.json", folder: "Runs", fallbackID: "wine",
        example: """
        {
          "comment": "Your own Run with Log presets. An entry with the id of a shipped preset (wine, graphics, calls, gpu, kk-shaders, fex, hangs, input, network) replaces its fields; a new id adds a menu entry. Fields: title, help, winedebug (light channels; heavy ones belong to Run with Trace), driverLogs (true: the graphics driver's log into the run's folder), dxvk, env (more variables; {folder} is the run's folder, {folderWindows} the same as Windows programs see it). Channels that can carry sign-in data are always switched off. After an edit: Reload Presets in the menu.",
          "presets": [
            {"id": "example", "title": "Example: Wine with DirectSound", "help": "An example entry; change or remove it.",
             "winedebug": "+timestamp,+pid,+tid,+loaddll,+process,+seh,err+all,+dsound,fixme-all"}
          ]
        }

        """)

    var logsFolder: URL { Paths.logs.appendingPathComponent(folder, isDirectory: true) }
    var userFile: URL { Paths.settingsFile(userName) }

    /// The default preset's id and the presets in menu order, read as launch.py reads them (the user's file adds or
    /// replaces entries by id).
    func load() -> (defaultID: String, presets: [Preset]) {
        func read(_ url: URL) -> [String: Any]? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        var order: [String] = []
        var byID: [String: [String: Any]] = [:]
        var defaultID = fallbackID
        for (index, url) in [Paths.resources.appendingPathComponent(shippedFile), userFile].enumerated() {
            guard let json = read(url) else { continue }
            for entry in json["presets"] as? [[String: Any]] ?? [] {
                guard let id = entry["id"] as? String, !id.isEmpty else { continue }
                if byID[id] == nil { order.append(id) }
                byID[id] = (byID[id] ?? [:]).merging(entry) { _, new in new }
            }
            if let chosen = json["default"] as? String, index == 0 || byID[chosen] != nil { defaultID = chosen }
        }
        let presets = order.compactMap { id -> Preset? in
            guard let entry = byID[id] else { return nil }
            return Preset(id: id, title: entry["title"] as? String ?? id, help: entry["help"] as? String ?? "")
        }
        return (presets.contains { $0.id == defaultID } ? defaultID : presets.first?.id ?? fallbackID, presets)
    }

    /// The folder of the newest run (launch.py writes its name into <folder>/.last; a full path written before is
    /// read by its last part, so a moved Logs folder still finds it).
    var lastFolder: URL? {
        guard let path = try? String(contentsOf: logsFolder.appendingPathComponent(".last"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
        let url = logsFolder.appendingPathComponent((path as NSString).lastPathComponent, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Opens the user's presets file, made with an example entry the first time.
    func editUserFile() {
        if !FileManager.default.fileExists(atPath: userFile.path) {
            try? example.write(to: userFile, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(userFile)
    }
}

/// The old name, for the session log's copy into the trace folder.
enum TracePresets {
    static var lastFolder: URL? { RunPresets.trace.lastFolder }
}

/// "Run with Trace" or "Run with Log" with a menu of presets beside it. A click runs the default preset.
struct RunWithPresetsButton: View {
    /// Asked when a preset is chosen: a menu keeps the items it was first made with, and a game kept in them would start
    /// with the settings from when its window opened.
    var game: () -> Game
    var enabled: Bool
    var kind: RunPresets
    var title: String
    var helpText: String
    var start: (Game, String) -> Void
    @State private var presets: (defaultID: String, presets: [RunPresets.Preset]) = ("", [])

    var body: some View {
        Menu {
            ForEach(presets.presets) { preset in
                Button(preset.id == presets.defaultID ? "\(preset.title) (default)" : preset.title) {
                    start(game(), preset.id)
                }
                .help(preset.help)
            }
            Divider()
            Button("Show Last \(kind.folder == "Runs" ? "Log" : "Trace") in Finder") {
                if let folder = kind.lastFolder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            }
            .disabled(kind.lastFolder == nil)
            Button("Edit Presets…") { kind.editUserFile() }
            Button("Reload Presets") {
                // Every open game window's menus read the files again (an agent may have changed them).
                NotificationCenter.default.post(name: .mgtReloadPresets, object: nil)
                Engine.shared.report("log \(title): presets reloaded from disk (\(kind.load().presets.count))")
            }
            .help("Read the presets again from disk, after an edit outside the app (\(kind.userName))")
        } label: {
            Text(title)
        } primaryAction: {
            start(game(), presets.defaultID)
        }
        .menuStyle(.button)
        .fixedSize()
        // a pull-down menu keeps the items it was first made with: made again when the list changes (Reload Presets)
        .id(presets.presets)
        .disabled(!enabled)
        .onAppear { presets = kind.load() }
        .onReceive(NotificationCenter.default.publisher(for: .mgtReloadFromDisk)) { _ in presets = kind.load() }
        .onReceive(NotificationCenter.default.publisher(for: .mgtReloadPresets)) { _ in presets = kind.load() }
        .help("\(helpText) (\(presets.presets.first { $0.id == presets.defaultID }?.title ?? "default")). The arrow lists the other presets.")
    }
}

extension RunWithPresetsButton {
    static func trace(game: @escaping () -> Game, enabled: Bool) -> RunWithPresetsButton {
        RunWithPresetsButton(game: game, enabled: enabled, kind: .trace, title: "Run with Trace",
                             helpText: "Debug: a Test Run with Wine's trace; each run gets its own folder in Logs/Traces. An open store launcher is closed first",
                             start: { game, preset in Launcher.shared.traceRun(game, preset: preset) })
    }

    static func log(game: @escaping () -> Game, enabled: Bool) -> RunWithPresetsButton {
        RunWithPresetsButton(game: game, enabled: enabled, kind: .log, title: "Run with Log",
                             helpText: "Debug: a Test Run with Wine's and the graphics driver's logs at normal speed, also inside an open store launcher; each run gets its own folder in Logs/Runs",
                             start: { game, preset in Launcher.shared.logRun(game, preset: preset) })
    }
}

extension Notification.Name {
    /// Debug builds: the game window's reload button read the records, drivers and presets from disk again.
    static let mgtReloadFromDisk = Notification.Name("MGTReloadFromDisk")
    /// Debug builds: Reload Presets in the Run with Trace or Run with Log menu.
    static let mgtReloadPresets = Notification.Name("MGTReloadPresets")
}
