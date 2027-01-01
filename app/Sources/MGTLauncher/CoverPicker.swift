import SwiftUI

/// Look up cover for a game that already has one: the current cover, MGT's own cover (to go back to it) and every
/// cover found, side by side; the current one stays until another is chosen and Use This Cover is pressed. A game
/// without a cover still gets the first match at once (`Covers.fetchAndStore`).
struct CoverPickerSheet: View {
    @Binding var game: Game
    let library: GameLibrary?
    @ObservedObject private var covers = Covers.shared
    @Environment(\.dismiss) private var dismiss
    @State private var found: [Covers.Match]?
    @State private var chosen: URL?          // nil: the current cover
    /// MGT's own cover is chosen (the tile after Current).
    @State private var ownChosen = false
    /// MGT's own cover as a picture (made on this Mac); nil: drawn from the name. `ownReady` once it was looked at.
    @State private var ownImage: NSImage?
    @State private var ownReady = false
    @State private var saving = false
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "photo.on.rectangle").foregroundStyle(Theme.ember)
                Text("Covers for \(game.name.isEmpty ? "this game" : game.name)").font(.headline).foregroundStyle(Theme.text)
            }
            if let found {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        tile(label: "Current", selected: chosen == nil && !ownChosen, action: { chosen = nil; ownChosen = false }) {
                            if let image = covers.image(for: game) {
                                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                            } else {
                                Theme.surface
                            }
                        }
                        // MGT's own cover, while the game shows another one: the way back to it.
                        if covers.hasCover(game) {
                            tile(label: "MGT cover", selected: ownChosen, action: { chosen = nil; ownChosen = true }) {
                                if let ownImage {
                                    Image(nsImage: ownImage).resizable().aspectRatio(contentMode: .fill)
                                } else if ownReady {
                                    GeneratedCover(title: game.name, compact: false)
                                } else {
                                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                            }
                        }
                        ForEach(found, id: \.coverURL) { match in
                            tile(label: match.source, selected: chosen == match.coverURL, action: { chosen = match.coverURL; ownChosen = false }) {
                                AsyncImage(url: match.coverURL) { image in
                                    image.resizable().aspectRatio(contentMode: .fill)
                                } placeholder: {
                                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                            }
                        }
                    }
                    .padding(2)
                }
                if found.isEmpty && !covers.hasCover(game) {
                    Text("No other cover was found. Use Choose image… to pick one from your Mac.")
                        .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                }
                if !SteamGridDB.hasKey {
                    Text("More covers with a SteamGridDB key (Settings > Accounts).")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for covers…").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                }
            }
            if let note {
                Text(note).font(.system(size: 11)).foregroundStyle(Theme.warning)
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                if found?.isEmpty == true && !covers.hasCover(game) {
                    Button("Close") { dismiss() }.buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(saving ? "Saving…" : "Use This Cover") { useChosen() }
                        .buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
                        .disabled((chosen == nil && !ownChosen) || saving)
                }
            }
        }
        .padding(20)
        .frame(width: 640, height: 400)
        .background(Theme.background)
        .task { found = await covers.candidates(for: game) }
        .task {
            guard covers.hasCover(game) else { return }
            ownImage = await covers.ownCoverImage(for: game)
            ownReady = true
        }
    }

    private func tile<Content: View>(label: String, selected: Bool, action: @escaping () -> Void,
                                     @ViewBuilder image: () -> Content) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                image()
                    .frame(width: 120, height: 180)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(selected ? Theme.ember : Theme.stroke, lineWidth: selected ? 3 : 1))
                Text(label).font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.text : Theme.textSecondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func useChosen() {
        if ownChosen {
            covers.useOwnCover(for: game, library: library)
            game.coverFile = nil
            game.ownCover = true
            return dismiss()
        }
        guard let chosen, let match = found?.first(where: { $0.coverURL == chosen }) else { return }
        saving = true
        note = nil
        let current = game
        Task {
            do {
                try await covers.use(match, for: current, library: library)
                game.coverFile = Covers.fileName(for: current, match: match)
                game.ownCover = false
                dismiss()
            } catch {
                note = error.localizedDescription
                saving = false
            }
        }
    }
}
