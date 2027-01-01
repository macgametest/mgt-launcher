import AppKit
import SwiftUI

private struct CreditEntry: Identifiable, Decodable {
    let id = UUID()
    let text: String
    var url: URL?

    private enum CodingKeys: String, CodingKey { case text, url }
}

private struct CreditBlock: Identifiable, Decodable {
    let id = UUID()
    let heading: String
    let lines: [CreditEntry]

    private enum CodingKeys: String, CodingKey { case heading, lines }
}

/// The credits ship as Resources/Credits.json, so the release build can check them like the other notices; the
/// app's own block (its version) is added here.
private let creditBlocks: [CreditBlock] = {
    let file = Paths.resources.appendingPathComponent("Credits.json")
    let shipped = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([CreditBlock].self, from: $0) } ?? []
    // Apple's files, unchanged; their licence lies beside them (drivers/d3dmetal).
    let apple = GraphicsRuntime.carriesD3DMetal ? [CreditBlock(heading: "Apple's Game Porting Toolkit", lines: [
        CreditEntry(text: "Apple's licence · D3DMetal (DirectX 11 and 12 on Metal) and CrossArchitecture (x86 translator), unmodified; not open source"),
        CreditEntry(text: "developer.apple.com/games/game-porting-toolkit", url: URL(string: "https://developer.apple.com/games/game-porting-toolkit/")),
    ])] : []
    return shipped + apple + [
        CreditBlock(heading: "MGT Launcher", lines: [
            CreditEntry(text: "Version \(AppUpdate.displayVersion) · GPL-3.0-or-later"),
            CreditEntry(text: "MacGameTest", url: URL(string: "https://www.youtube.com/@MacGameTest")),
        ]),
    ]
}()

struct CreditsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Credits & Licenses")
                        .font(.system(size: 20, weight: .bold))
                    ForEach(creditBlocks) { block in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(block.heading).font(.system(size: 13, weight: .semibold))
                            ForEach(block.lines) { line in
                                if let url = line.url {
                                    Link(line.text, destination: url).foregroundStyle(Theme.ember)
                                } else {
                                    Text(line.text).foregroundStyle(Theme.textSecondary)
                                }
                            }
                            .font(.system(size: 12))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(EmberButtonStyle(prominent: false))
            }
            .padding(16)
            .background(Theme.surface)
        }
        .frame(width: 480, height: 540)
        .background(Theme.background)
        .preferredColorScheme(.dark)
    }
}
