import AppKit
import SwiftUI

/// D3DMetal's frame limit on a display. It keeps each frame on the screen for at least 1/limit seconds and the display
/// shows the next one at a refresh, so only the refresh rate and its whole parts hold; a limit in between drops to the
/// next lower one. Measured at 60 Hz on 4.0b4: 45 gives 30, 59 to 240 give 60. A display with a variable refresh rate
/// may hold others too (not measured), so nothing is claimed for one.
struct FrameLimit: Equatable {
    static let lowest = 30
    static let highest = 1000

    /// Frames a second.
    var refreshRate: Int
    var isVariable = false

    /// The limits the display holds, from 30 up, lowest first: 60 Hz has 30 and 60; 144 Hz 36, 48, 72 and 144. A part
    /// that is no whole number is rounded up, so that it does not drop to the next one.
    var presets: [Int] {
        (1...max(1, refreshRate / Self.lowest)).map { Int((Double(refreshRate) / Double($0)).rounded(.up)) }.reversed()
    }

    /// The frames a second a limit gives. One a hair under a step still gets it (59 gives 60).
    func result(of limit: Int) -> Int {
        let refreshes = max(1, (Double(refreshRate) / Double(max(limit, 1)) - 0.02).rounded(.up))
        return Int((Double(refreshRate) / refreshes).rounded())
    }

    /// What a limit that doesn't hold gives; nil: it holds, or it is not known.
    func note(for limit: Int) -> String? {
        guard !isVariable, !presets.contains(limit), result(of: limit) != limit else { return nil }
        return "\(limit) gives \(result(of: limit)) fps on a \(refreshRate) Hz display."
    }
}

extension FrameLimit {
    /// The one of the screen a game opens on.
    @MainActor init(on screen: NSScreen?) {
        guard let screen, screen.maximumFramesPerSecond > 0 else { self.init(refreshRate: 60); return }
        self.init(refreshRate: screen.maximumFramesPerSecond,
                  isVariable: screen.maximumRefreshInterval - screen.minimumRefreshInterval > 0.0005)
    }
}

/// Tells the game windows whenever macOS reports a change of the displays: another resolution or refresh rate, one connected or
/// taken away.
@MainActor final class Displays: ObservableObject {
    static let shared = Displays()
    @Published private(set) var changes = 0

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Self.shared.changes += 1 }
        }
    }
}

/// The Frame limit menu: off, what the display holds, and a number of one's own.
struct FrameLimitMenu: View {
    @Binding var limit: Int?
    /// The game's display.
    let display: FrameLimit
    @State private var choosing = Self.snapshotCustom

    private var choices: [Int] { Set(display.presets + (limit.map { [$0] } ?? [])).sorted() }

    var body: some View {
        Menu {
            Picker("", selection: $limit) {
                Text("Off").tag(Int?.none)
                ForEach(choices, id: \.self) { Text("\($0) fps").tag(Int?.some($0)) }
            }
            .pickerStyle(.inline).labelsHidden()
            Divider()
            Button("Custom…") { choosing = true }
        } label: {
            Text(limit.map { "\($0) fps" } ?? "Off")
        }
        .fixedSize()
        .accessibilityLabel("Frame limit")
        .popover(isPresented: $choosing, arrowEdge: .bottom) { CustomFrameLimit(limit: $limit, display: display) }
    }

    /// Debug builds: MGT_SNAPSHOT_FRAME_LIMIT=1 opens Custom, for snapshots.
    private static var snapshotCustom: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["MGT_SNAPSHOT_FRAME_LIMIT"] == "1"
        #else
        false
        #endif
    }
}

/// A frame limit typed as a number, with what the display makes of it.
private struct CustomFrameLimit: View {
    @Binding var limit: Int?
    let display: FrameLimit
    @State private var text: String
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    init(limit: Binding<Int?>, display: FrameLimit) {
        _limit = limit
        self.display = display
        _text = State(initialValue: limit.wrappedValue.map(String.init) ?? "")
    }

    private var value: Int? {
        Int(text.trimmingCharacters(in: .whitespaces)).flatMap { (FrameLimit.lowest...FrameLimit.highest).contains($0) ? $0 : nil }
    }

    private var hint: String {
        guard let value else { return "A number from \(FrameLimit.lowest) up." }
        if let note = display.note(for: value) { return note }
        return display.isVariable ? "The most frames a second." : "Your \(display.refreshRate) Hz display holds \(value) fps."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("", text: $text).textFieldStyle(.mgt).frame(width: 72).focused($focused).onSubmit(set)
                    .accessibilityLabel("Frames a second")
                Text("fps").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 8)
                Button("Set", action: set).buttonStyle(QuietButtonStyle()).disabled(value == nil)
            }
            Text(hint).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 270, alignment: .leading)
        .onAppear { focused = true }
    }

    private func set() {
        guard let value else { return }
        limit = value
        dismiss()
    }
}
