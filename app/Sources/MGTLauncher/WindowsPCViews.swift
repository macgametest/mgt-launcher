import SwiftUI

extension View {
    /// The rounded panel of the Advanced section's cards (program, Wine setup, Windows PC).
    func advancedCard() -> some View {
        padding(.horizontal, 14).padding(.vertical, 11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.stroke))
    }
}

// MARK: Rows, the same in the game window and the Windows PCs window

/// A small heading over a group of rows.
struct WindowsPCHeading: View {
    let title: String
    var body: some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            .padding(.top, 12).padding(.bottom, 3)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Why a value is not used as set: a mark in the star's column, explained once in the last row.
struct WindowsPCNote: Equatable {
    let symbol: String
    let text: String

    /// One mark per kind of note, in the order the rows show them; the same text gets the same mark.
    static func marks(_ texts: [String?]) -> [WindowsPCNote] {
        let symbols = ["circle", "diamond", "square", "hexagon", "seal"]
        var notes: [WindowsPCNote] = []
        for text in texts.compactMap({ $0 }) where !notes.contains(where: { $0.text == text }) {
            notes.append(WindowsPCNote(symbol: symbols[min(notes.count, symbols.count - 1)], text: text))
        }
        return notes
    }
}

extension Array where Element == WindowsPCNote {
    func note(for text: String?) -> WindowsPCNote? { text.flatMap { text in first { $0.text == text } } }
}

/// One value: its name, a star when it is the default (or the mark of a note when it is not used as set), the value,
/// "(custom)", and at most one note. A value that is not used as set is dimmed; its mark is explained in the last row.
/// A value that cannot be used at all (`problem`) is amber, and so is its note, which says why.
struct WindowsPCRow<Value: View>: View {
    let title: String
    var isDefault = false
    var custom = false
    var note = ""
    var unused: WindowsPCNote?
    var problem: String?
    /// Gets whether the pointer is over the row, and the colour of the value.
    @ViewBuilder let value: (Bool, Color) -> Value
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                .frame(width: 130, alignment: .leading)
            Group {
                if let unused {
                    Image(systemName: unused.symbol).font(.system(size: 8, weight: .semibold))
                        .help(unused.text).accessibilityLabel(unused.text)
                } else {
                    Image(systemName: "star.fill").font(.system(size: 8))
                        .opacity(isDefault ? 1 : 0)
                        .accessibilityLabel("Default").accessibilityHidden(!isDefault)
                }
            }
            .foregroundStyle(Theme.textSecondary).frame(width: 12)
            value(hovering, problem != nil ? Theme.warning : unused != nil ? Theme.textSecondary : Theme.text)
            if custom {
                Text("(custom)").font(.system(size: 11)).foregroundStyle(Theme.ember).fixedSize().help("Custom for this game")
            }
            if let text = problem ?? (note.isEmpty ? nil : note) {
                Text(text).font(.system(size: 11)).italic()
                    .foregroundStyle(problem == nil ? Theme.textSecondary : Theme.warning)
                    .lineLimit(1).truncationMode(.tail).help(text)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 28)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// A value that opens a menu; its arrows show under the pointer and with keyboard focus.
struct WindowsPCMenu: View {
    let label: String
    let title: String
    let sections: [[String]]
    let name: (String) -> String
    @Binding var selection: String
    let hovering: Bool
    let color: Color
    @FocusState private var focused: Bool

    var body: some View {
        Menu {
            ForEach(sections.indices, id: \.self) { index in
                if index > 0 { Divider() }
                ForEach(sections[index], id: \.self) { value in
                    Toggle(name(value), isOn: Binding(get: { selection == value }, set: { _ in selection = value }))
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 12)).foregroundStyle(color).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary).opacity(hovering || focused ? 1 : 0)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .focused($focused)
        .accessibilityLabel("\(label): \(title)")
    }
}

/// A PC's values in their groups. `windowsRows`: a game's own rows at the top of the Windows group.
struct WindowsPCRows<WindowsRows: View>: View {
    let pc: WindowsPC
    var editable = true
    var custom: Set<WindowsPCField> = []
    var problems: [WindowsPCField: WindowsPCLaunch.Problem] = [:]
    /// The marks of `problems` (and of the view's own rows), from `WindowsPCNote.marks`.
    var notes: [WindowsPCNote] = []
    /// The card shown when none is chosen.
    var automaticCard = ""
    /// The NVIDIA DLSS PC of a game with DLSS on: only NVIDIA RTX cards are offered.
    var rtxOnly = false
    let set: (WindowsPCField, String) -> Void
    @ViewBuilder let windowsRows: () -> WindowsRows
    @ObservedObject private var store = WindowsPCStore.shared

    static var raisedHelp: String {
        "A higher level or shader model lets a game start that asks for one. If the game then uses something this Mac's graphics lack, it may crash or draw wrong."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WindowsPCHeading(title: "Graphics")
            row(.card, "Graphics card", note: pc.card == nil ? automaticCard : "")
                .help("Some games, stores and copy protections count another graphics card as another computer: keep it once a game runs.")
            row(.driverVersion, "Driver version")
                .help("The version the graphics card's Windows driver shows. Change it only for a game that complains about it. Another card goes back to Automatic.")
            row(.memory, "Video memory")
            WindowsPCHeading(title: "DirectX")
            row(.directxLevel, "DirectX level").help(Self.raisedHelp)
            row(.shaderModel, "Shader model").help(Self.raisedHelp)
            row(.ultimate, "DirectX 12 Ultimate", note: "For games that check for it")
            WindowsPCHeading(title: "Windows")
            windowsRows()
        }
    }

    private func row(_ field: WindowsPCField, _ title: String, note: String = "") -> some View {
        let value = pc[field], text = store.title(field, value)
        let selection = Binding(get: { value }, set: { set(field, $0) })
        return WindowsPCRow(title: title, isDefault: value.isEmpty, custom: custom.contains(field), note: note,
                            unused: notes.note(for: problems[field]?.text)) { hovering, color in
            if !editable {
                Text(text).font(.system(size: 12)).foregroundStyle(color).lineLimit(1)
            } else if field == .driverVersion {
                WindowsPCVersionField(value: selection, hovering: hovering, color: color)
            } else if field == .ultimate {
                Toggle(title, isOn: Binding(get: { value == "1" }, set: { selection.wrappedValue = $0 ? "1" : "" }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(Theme.ember)
            } else {
                WindowsPCMenu(label: title, title: text, sections: store.choices(field, current: value, rtxOnly: rtxOnly),
                              name: { store.title(field, $0) }, selection: selection, hovering: hovering, color: color)
            }
        }
    }
}

/// Automatic, the version that is set, or Other…, which asks for one.
struct WindowsPCVersionField: View {
    @Binding var value: String
    let hovering: Bool
    let color: Color
    @State private var asking = false
    @State private var text = ""
    private static let other = "other"

    var body: some View {
        WindowsPCMenu(label: "Driver version", title: value.isEmpty ? "Automatic" : value,
                      sections: [value.isEmpty ? [""] : ["", value], [Self.other]],
                      name: { $0 == Self.other ? "Other…" : $0.isEmpty ? "Automatic" : $0 },
                      selection: Binding(get: { value }, set: { choice in
                          if choice == Self.other { (text, asking) = (value, true) } else { value = choice }
                      }), hovering: hovering, color: color)
            .alert("Driver version", isPresented: $asking) {
                TextField("31.0.23013.1023", text: $text)
                Button("Set") { if let version = WindowsDriverVersion.clean(text) { value = version } }
                    .disabled(WindowsDriverVersion.clean(text) == nil)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Four numbers with dots between them, each up to 65535, but not 65535 for all four.")
            }
    }
}

/// The last row: what the star and the marks shown above mean, and what a view adds at its end.
struct WindowsPCLegend<End: View>: View {
    var notes: [WindowsPCNote] = []
    @ViewBuilder let end: () -> End

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.stroke).frame(height: 1)
            HStack(spacing: 7) {
                Image(systemName: "star.fill").font(.system(size: 8))
                Text("Default").font(.system(size: 11))
                ForEach(notes, id: \.symbol) { note in
                    Image(systemName: note.symbol).font(.system(size: 8, weight: .semibold)).padding(.leading, 9)
                    Text(note.text).font(.system(size: 11)).lineLimit(1)
                }
                Spacer(minLength: 8)
                end()
            }
            .foregroundStyle(Theme.textSecondary)
            .frame(minHeight: 32)
        }
        .padding(.top, 8)
    }
}

// MARK: The game window's panel

/// Advanced › Windows PC, under the Wine setup: the game's PC and its values. A changed value is this game's own;
/// choosing a PC brings the PC's values back. The Windows version and computer name always belong to the game.
struct WindowsPCPanel: View {
    @Binding var game: Game
    /// The Windows version of the game's Wine setup, as a title.
    let setupWindows: String
    @ObservedObject private var store = WindowsPCStore.shared
    @AppStorage("windowsPCPanelOpen") private var open = false
    @State private var choosing = false
    /// The new preset's name while it is asked for.
    @State private var newName: String?

    private var launcher: Game? { StoreLaunchers.launcher(of: game) }
    /// The launcher whose PC for games this game can follow ("Same as …").
    private var pcLauncher: Game? { StoreLaunchers.pcLauncher(of: game) }
    /// A debug Wine with its own setup is used as it is: no Windows version or computer name is set in it.
    private var setupAsIs: Bool { WineRuntimes.debugSetup(for: game) != nil }
    private var nameInvalid: Bool {
        game.machineName.map { !$0.isEmpty && WindowsPCStore.machineName($0) == nil } ?? false
    }
    private var windowsTitle: String {
        game.windowsVersion.flatMap(WindowsVersion.init(rawValue:))?.title ?? setupWindows
    }
    private var versionProblem: String? {
        guard game.windowsVersion != nil else { return nil }
        if setupAsIs { return "Not used with this Wine" }
        return game.launcherGameFolder != nil ? WindowsPCLaunch.Problem.maybe.text : nil
    }
    /// A name that cannot be used: amber, beside the field.
    private var computerProblem: String? { nameInvalid ? "Use up to 15 letters, digits or hyphens" : nil }
    private var computerUnused: String? {
        !nameInvalid && launcher == nil && setupAsIs && game.machineName != nil ? "Not used with this Wine" : nil
    }

    /// The marks of every row that is not used as set, in the rows' order.
    private func notes(_ launch: WindowsPCLaunch) -> [WindowsPCNote] {
        let graphics: [WindowsPCField] = [.card, .driverVersion, .memory, .directxLevel, .shaderModel, .ultimate]
        return WindowsPCNote.marks(graphics.map { launch.problems[$0]?.text } + [versionProblem, computerUnused])
    }

    var body: some View {
        let pc = store.effectivePC(for: game)
        let custom = store.customFields(game)
        let launch = store.launch(for: game, driver: game.resolvedDriver)
        let notes = notes(launch)
        VStack(alignment: .leading, spacing: 4) {
            header(custom: !custom.isEmpty)
            Text((store.summary(pc) + [windowsTitle] + dlssWords).joined(separator: " · "))
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                .padding(.leading, 20)
            if open {
                WindowsPCRows(pc: pc, custom: custom, problems: launch.problems, notes: notes,
                              automaticCard: store.automaticCard(for: game, driver: game.resolvedDriver),
                              rtxOnly: store.usesDLSSPC(game), set: set) { windowsRows(notes) }
                if launch.mayRaise {
                    Hint("A raised DirectX level or shader model can make a game crash or draw wrong.", warning: true).padding(.top, 6)
                }
                WindowsPCLegend(notes: notes) { saveAsPreset(pc, custom: !custom.isEmpty) }
            }
        }
        .advancedCard()
    }

    /// Why the game has another PC than the chosen one, and which one it gets back.
    private var dlssWords: [String] {
        store.usesDLSSPC(game) ? ["Used while DLSS is on; without DLSS: \(store.chosenPreset(for: game).name)"] : []
    }

    private func header(custom: Bool) -> some View {
        HStack(spacing: 8) {
            Button(action: toggle) {
                HStack(spacing: 7) {
                    Image(systemName: "desktopcomputer").font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                    Text("Windows PC").font(.system(size: 13, weight: .semibold)).fixedSize()
                    Text(store.preset(for: game).name).font(.system(size: 13)).lineLimit(1)
                    if custom { Text("(custom)").font(.system(size: 13)).foregroundStyle(Theme.ember).fixedSize() }
                    if let launcher = pcLauncher, game.windowsPC == nil, !store.usesDLSSPC(game) {
                        Text("(same as \(StoreLaunchers.shortName(launcher)))").font(.system(size: 13))
                            .foregroundStyle(Theme.textSecondary).lineLimit(1)
                            .help("This game has no PC of its own: it gets the PC chosen in the \(StoreLaunchers.tabTitle(launcher)) tab's Settings")
                    }
                    Spacer(minLength: 8)
                }
                .foregroundStyle(Theme.text)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityValue(open ? "Expanded" : "Collapsed")
            Button("Choose…") { choosing = true }
                .buttonStyle(QuietButtonStyle())
                .help("Choose this game's PC; its values replace the custom ones")
                .popover(isPresented: $choosing, arrowEdge: .bottom) {
                    WindowsPCsView(gameName: game.name, current: store.chosenPreset(for: game).id,
                                   use: { id in choose(id); choosing = false }, cancel: { choosing = false },
                                   follow: WindowsPCsView.follow(for: game) { follow(); choosing = false })
                        .frame(width: WindowsPCsView.popoverSize.width, height: WindowsPCsView.popoverSize.height)
                        .themed().quietFocus()
                }
            Button(action: toggle) {
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary).rotationEffect(.degrees(open ? 90 : 0))
                    .padding(5).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityHidden(true).help(open ? "Hide" : "Show")
        }
    }

    @ViewBuilder private func windowsRows(_ notes: [WindowsPCNote]) -> some View {
        WindowsPCRow(title: "Windows version", isDefault: game.windowsVersion == nil,
                     note: game.windowsVersion == nil ? "From the Wine setup" : "", unused: notes.note(for: versionProblem)) { hovering, color in
            WindowsPCMenu(label: "Windows version", title: windowsTitle, sections: [[""], WindowsVersion.allCases.map(\.rawValue)],
                          name: { WindowsVersion(rawValue: $0)?.title ?? "The Wine setup's (\(setupWindows))" },
                          selection: Binding(get: { game.windowsVersion ?? "" }, set: { game.windowsVersion = $0.isEmpty ? nil : $0 }),
                          hovering: hovering, color: color)
        }
        .help("The Windows version this game sees. Other games in the setup keep theirs.")
        if let launcher {
            // The launcher's Wine session names the computer for all its games.
            let name = launcher.machineName.flatMap(WindowsPCStore.machineName) ?? WindowsPCStore.defaultMachineName
            WindowsPCRow(title: "Computer name", isDefault: name == WindowsPCStore.defaultMachineName, note: "Set by the launcher") { _, color in
                Text(name).font(.system(size: 12)).foregroundStyle(color)
            }
        } else {
            WindowsPCRow(title: "Computer name", isDefault: game.machineName == nil,
                         note: game.machineName == nil ? "" : "Some games treat a new name as a new PC",
                         unused: notes.note(for: computerUnused), problem: computerProblem) { hovering, color in
                WindowsPCNameField(name: $game.machineName, hovering: hovering, color: color)
            }
        }
    }

    @ViewBuilder private func saveAsPreset(_ pc: WindowsPC, custom: Bool) -> some View {
        if custom, let name = newName {
            let problem = store.nameProblem(name)
            WindowsPCPresetNameField(text: Binding(get: { name }, set: { newName = $0 }), submit: { save(pc) })
            Text("\(name.count)/\(WindowsPCName.limit)").font(.system(size: 11)).monospacedDigit()
                .foregroundStyle(name.isEmpty || problem == nil ? Theme.textSecondary : Theme.warning)
                .help(problem ?? "")
            Button("Cancel") { newName = nil }.buttonStyle(QuietButtonStyle(small: true))
            Button("Save") { save(pc) }.buttonStyle(QuietButtonStyle(small: true)).disabled(problem != nil).help(problem ?? "")
        } else if custom {
            Button("Save as preset…") { newName = "" }
                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Theme.ember)
                .help("Saves these values as a preset that other games can use too")
        }
    }

    private func toggle() { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } }

    private func set(_ field: WindowsPCField, _ value: String) {
        store.setCustomValues(store.preset(for: game).setting(field, to: value, in: store.customValues(game)), in: &game)
    }

    /// Always the PC's id, Wine default's too: no choice would be the one the game's profile names.
    private func choose(_ id: String) {
        game.windowsPC = id
        game.windowsPCCustom = [:]
        if id == WindowsPCStore.dlssID { game.dlssPCCustom = [:] }
        newName = nil
    }

    /// No PC of its own: the game follows its launcher's PC for games.
    private func follow() {
        game.windowsPC = nil
        game.windowsPCCustom = [:]
        newName = nil
    }

    private func save(_ pc: WindowsPC) {
        guard let name = newName, store.nameProblem(name) == nil else { return }
        choose(store.add(pc, name: name).id)
    }
}

/// A preset's name: typing stops at the limit.
struct WindowsPCPresetNameField: View {
    @Binding var text: String
    let submit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text, prompt: Text("Preset name"))
            .textFieldStyle(.mgt).font(.system(size: 12)).frame(width: 150)
            .focused($focused)
            .onSubmit(submit)
            .onChange(of: text) { if text.count > WindowsPCName.limit { text = String(text.prefix(WindowsPCName.limit)) } }
            .onAppear { focused = true }
            .accessibilityLabel("New preset's name, up to \(WindowsPCName.limit) characters")
    }
}

/// The computer name, edited in place; its pencil shows under the pointer and while typing.
struct WindowsPCNameField: View {
    @Binding var name: String?
    let hovering: Bool
    let color: Color
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            TextField("", text: Binding(
                get: { name ?? "" },
                set: { text in
                    let value = text.uppercased()
                    name = value.isEmpty || value == WindowsPCStore.defaultMachineName ? nil : value
                }), prompt: Text(WindowsPCStore.defaultMachineName).foregroundStyle(color))
                .textFieldStyle(.plain).font(.system(size: 12)).foregroundStyle(color)
                .focused($focused).focusEffectDisabled()
                .frame(width: 120)
                .accessibilityLabel("Computer name")
            Image(systemName: "pencil").font(.system(size: 9)).foregroundStyle(Theme.textSecondary)
                .opacity(hovering || focused ? 1 : 0).accessibilityHidden(true)
        }
        .overlay(alignment: .bottom) { if focused { Rectangle().fill(Theme.ember).frame(height: 1).offset(y: 3) } }
    }
}
