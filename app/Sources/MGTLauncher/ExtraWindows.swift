import AppKit
import SwiftUI

/// Help > Compatibility Notes: each bundled profile's status and note.
struct CompatibilityWindow: View {
    @ObservedObject private var library = GameLibrary.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Compatibility Notes").font(.system(size: 20, weight: .bold)).foregroundStyle(Theme.text)
                Text("MGT Launcher uses the bundled Vulkan drivers as they are. When a game quits with shader or pipeline errors, try other graphics in the game's window.")
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                ForEach(library.bundled) { profile in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(profile.name).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                            ForEach(profile.stores, id: \.self) { StoreBadge(store: $0.store) }
                            StatusLabel(status: profile.status, driver: profile.defaultDriver.choice)
                        }
                        if let mark = profile.broken { Hint(brokenLine(mark), warning: true) }
                        Text("Automatic uses \(profile.defaultDriver == .wineMetalGL ? DriverText.openGLMetal : DriverStore.shared.title(for: profile.defaultDriver.choice))")
                            .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                        Text(profile.note).font(.system(size: 12)).foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
                }
            }
            .padding(20)
        }
        .background(Theme.background)
    }

    private func brokenLine(_ mark: BrokenMark) -> String {
        mark.line + (mark.store.flatMap(Store.init(rawValue:)).map { " (the \($0.short) copy)" } ?? "")
    }
}
