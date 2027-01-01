import SwiftUI

/// Shown from the Play click until the game runs (then Stop): "Starting…" with a spinner, and Cancel, which ends this
/// game's start only.
struct StartingControl: View {
    enum Form {
        case row
        /// Cancel under the text (small tiles).
        case stacked
        /// Without the text (the list, whose Status column says it).
        case short
    }

    var game: Game
    var form = Form.row

    var body: some View {
        let layout = form == .stacked ? AnyLayout(VStackLayout(spacing: 5)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                if form != .short {
                    Text("Starting…").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                }
            }
            .fixedSize()
            Button("Cancel") { Launcher.shared.cancelStart(game) }
                .buttonStyle(QuietButtonStyle())
                .help("Stop waiting for this game")
                .accessibilityLabel("Cancel the start of \(game.name)")
        }
    }
}
