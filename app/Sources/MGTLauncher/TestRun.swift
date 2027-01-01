import SwiftUI

/// The Test Run settings, applied to Test Run only, never used by Play. Detailed log and the virtual monitor are remembered
/// per game; Run in window is for one Test Run and starts checked each time. The Metal HUD is the game's own setting (its Display section).
struct TestRunChoice: Codable, Equatable {
    var runInWindow = true
    var detailedLog = true
    /// Run on a virtual monitor, and its size (VirtualMonitor.Size.id). Optional: settings saved before them stay readable.
    var virtualMonitor: Bool?
    var monitorSize: String?

    /// The size this game's Test Run uses, nil without the virtual monitor. A store launcher's game starts inside the
    /// launcher's Wine session, which our starter does not open: never there.
    @MainActor func monitor(for game: Game) -> VirtualMonitor.Size? {
        guard virtualMonitor == true, !StoreLaunchers.inLauncherTab(game) else { return nil }
        return VirtualMonitor.size(for: monitorSize, room: VirtualMonitor.room(for: game))
    }

    private static func key(_ id: String) -> String { "testRunSettings.\(id)" }

    static func load(for game: Game) -> TestRunChoice {
        if let data = UserDefaults.standard.data(forKey: key(game.id)),
           var stored = try? JSONDecoder().decode(TestRunChoice.self, from: data) {
            stored.runInWindow = true
            return stored
        }
        return TestRunChoice()
    }

    func save(for game: Game) {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key(game.id)) }
    }

    /// What was chosen while a game was being added goes to the game it became, or away when it was not added (nil).
    /// Nothing chosen: that game keeps the settings it has.
    static func move(from draft: String, to id: String?) {
        guard draft != id, let data = UserDefaults.standard.data(forKey: key(draft)) else { return }
        if let id { UserDefaults.standard.set(data, forKey: key(id)) }
        UserDefaults.standard.removeObject(forKey: key(draft))
    }

    /// Without Run in window no display mode is passed, so the game's own setting applies. With it, LaunchPlanner uses
    /// the profile's display arguments, or the graphics' own window switch where one exists. On a virtual monitor neither is
    /// needed: the game's full screen is the window.
    @MainActor func options(for game: Game) -> LaunchPlanner.RunOptions {
        guard let monitor = monitor(for: game) else {
            return LaunchPlanner.RunOptions(display: runInWindow ? .windowed : nil, detailedLog: detailedLog)
        }
        if let monitorSize, monitorSize != monitor.id {
            Engine.shared.report("\(game.name): the virtual monitor of \(monitorSize) doesn't fit this screen; \(monitor.id) instead")
        }
        return LaunchPlanner.RunOptions(display: nil, detailedLog: detailedLog, virtualMonitor: monitor.id)
    }
}

/// The Test Run button and its settings icon, for the game window.
struct TestRunButton: View {
    /// Whose settings the panel shows.
    var game: Game
    var enabled: Bool
    var settingsEnabled: Bool
    var run: () -> Void
    @State private var showingSettings = false
    @State private var choice: TestRunChoice
    /// Another screen or resolution: the size on the button is worked out again.
    @State private var screenChanges = 0

    init(game: Game, enabled: Bool, settingsEnabled: Bool, run: @escaping () -> Void) {
        self.game = game
        self.enabled = enabled
        self.settingsEnabled = settingsEnabled
        self.run = run
        _choice = State(initialValue: TestRunChoice.load(for: game))
    }

    private var title: String {
        _ = screenChanges
        return choice.monitor(for: game).map { "Test Run (\($0.title))" } ?? "Test Run"
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(title, action: run)
                .buttonStyle(QuietButtonStyle())
                .disabled(!enabled)
                .help("Runs with these settings without saving them. Test Run settings are never used by Play.")
            Button {
                showingSettings.toggle()
            } label: {
                Image(systemName: "gearshape").accessibilityLabel("Test Run settings")
            }
            .buttonStyle(QuietButtonStyle())
            .disabled(!settingsEnabled)
            .help("Test Run settings")
            .popover(isPresented: $showingSettings, arrowEdge: .top) {
                TestRunSettingsPanel(game: game, choice: $choice).quietFocus()
            }
        }
        .onChange(of: game.id) { choice = TestRunChoice.load(for: game) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in screenChanges += 1 }
    }
}

struct TestRunSettingsPanel: View {
    var game: Game
    @Binding var choice: TestRunChoice

    var body: some View {
        let monitor = choice.monitor(for: game)
        let inLauncher = StoreLaunchers.inLauncherTab(game)
        VStack(alignment: .leading, spacing: 12) {
            Text("Test Run settings").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
            CheckRow(title: "Run in window",
                     detail: monitor == nil ? "May not work for every game. If it starts full screen, use the game's own display setting."
                                            : "Not needed on a virtual monitor.",
                     checked: choice.runInWindow && monitor == nil, enabled: monitor == nil) { change { $0.runInWindow.toggle() } }
            VStack(alignment: .leading, spacing: 8) {
                CheckRow(title: "Run on a virtual monitor",
                         detail: inLauncher ? "Not for a store launcher's games: they start inside the launcher."
                             : "The game sees only this screen and opens as a window. For trouble with full screen or resolutions. The game may save the size for Play too.",
                         checked: monitor != nil, enabled: !inLauncher) { change { $0.virtualMonitor = $0.virtualMonitor != true } }
                if let monitor {
                    HStack(spacing: 8) {
                        Text("Screen size").font(.system(size: 12)).foregroundStyle(Theme.text).fixedSize()
                        sizePicker(monitor)
                    }
                    .padding(.leading, 25)
                }
            }
            CheckRow(title: "Detailed log", detail: "May lower the frame rate",
                     checked: choice.detailedLog, enabled: true) { change { $0.detailedLog.toggle() } }
        }
        .padding(14)
        .frame(width: 280, alignment: .leading)
    }

    /// Only sizes the game's screen has room for, by shape.
    private func sizePicker(_ monitor: VirtualMonitor.Size) -> some View {
        let fits = VirtualMonitor.fitting(VirtualMonitor.room(for: game))
        return Picker("Screen size", selection: Binding(get: { monitor.id }, set: { id in change { $0.monitorSize = id } })) {
            ForEach(VirtualMonitor.Shape.allCases, id: \.self) { shape in
                let ofShape = fits.filter { $0.shape == shape }
                if !ofShape.isEmpty {
                    Section(shape.rawValue) { ForEach(ofShape) { Text($0.title).tag($0.id) } }
                }
            }
        }
        // Not its own width: the shapes' titles are wider than the panel has room for beside the label.
        .labelsHidden().pickerStyle(.menu)
    }

    private func change(_ edit: (inout TestRunChoice) -> Void) {
        edit(&choice)
        choice.save(for: game)
    }
}

private struct CheckRow: View {
    var title: String
    var detail: String
    var checked: Bool
    var enabled: Bool
    var toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .top, spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4, style: .continuous).fill(checked ? Theme.ember : Theme.fillStrong)
                    if checked {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                    }
                }
                .frame(width: 16, height: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13)).foregroundStyle(Theme.text)
                    Text(detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .opacity(enabled ? 1 : 0.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}
