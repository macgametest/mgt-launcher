import SwiftUI

/// Which saved game the Windows PCs window chooses for (a game's right-click menu in the library; the choice is saved
/// at once). The game window shows the same view as a sheet of its own.
@MainActor
final class WindowsPCChooser: ObservableObject {
    static let shared = WindowsPCChooser()
    static let windowID = "windows-pcs"

    /// The game's id; nil: the window only manages presets (the Game menu).
    @Published var gameID: String?
}

/// The Windows PCs window.
struct WindowsPCsWindow: View {
    @ObservedObject private var chooser = WindowsPCChooser.shared
    @ObservedObject private var library = GameLibrary.shared
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if let game = chooser.gameID.flatMap({ library.game($0) }) {
                WindowsPCsView(gameName: game.name, current: WindowsPCStore.shared.chosenPreset(for: game).id, use: { id in
                    set(game, id)
                    close()
                }, cancel: close, follow: WindowsPCsView.follow(for: game) { set(game, nil); close() })
                .id(game.id)
            } else {
                WindowsPCsView()
            }
        }
        .frame(minWidth: 680, minHeight: 440)
        .onDisappear { chooser.gameID = nil }
    }

    private func close() { dismissWindow(id: WindowsPCChooser.windowID) }

    /// The game's PC (nil: none of its own); its own values go, as with every choice of a PC.
    private func set(_ game: Game, _ id: String?) {
        guard var saved = library.game(game.id) else { return }
        saved.windowsPC = id
        saved.windowsPCCustom = [:]
        library.save(saved)
    }
}

/// The presets: names on the left, the selected one's values on the right. With `use` it is a selector: a check mark
/// on the game's PC, and Use <PC> (or a double-click on a name) chooses; selecting only shows. Built-in presets are
/// locked. The same view everywhere a PC is chosen: a popover under Choose… and a launcher
/// tab's PC settings, or the Windows PCs window.
struct WindowsPCsView: View {
    var gameName: String?
    /// The game's PC.
    var current: String?
    var use: ((String) -> Void)?
    var cancel: (() -> Void)?
    /// A launcher's game: the list's last entry, "Same as <launcher>", gives it no PC of its own, so it follows the
    /// launcher tab's PC for games (`pc`). `isCurrent`: the game follows it now.
    var follow: Follow?
    struct Follow {
        var title: String
        var pc: WindowsPC
        var isCurrent: Bool
        var action: () -> Void
    }
    /// The list entry of "Same as <launcher>".
    private static let followID = "\u{1}follow"
    @ObservedObject private var store = WindowsPCStore.shared
    @State private var picked: String?
    @State private var renaming = false
    @State private var newName = ""
    @State private var deleting = false

    private var selected: WindowsPC {
        store.pc(picked) ?? store.pc(current) ?? store.pc(WindowsPCStore.defaultID)
            ?? WindowsPC(id: WindowsPCStore.defaultID, name: "Wine default")
    }
    /// "Same as <launcher>" is selected: picked, or the game follows it and nothing else was picked.
    private var followSelected: Bool {
        guard let follow else { return false }
        return picked == Self.followID || (picked == nil && follow.isCurrent)
    }

    var body: some View {
        let following = followSelected
        let pc = following ? follow!.pc : selected
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                list(pc, following: following).frame(width: 200)
                Rectangle().fill(Theme.stroke).frame(width: 1)
                details(pc, following: following).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if let use {
                Rectangle().fill(Theme.stroke).frame(height: 1)
                HStack(spacing: 8) {
                    Text("For \(gameName ?? "this game")").font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    Spacer()
                    Button("Cancel") { cancel?() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
                    Button(following ? "Use \(follow!.title)" : "Use \(pc.name)") {
                        if following { follow!.action() } else { use(pc.id) }
                    }
                    .buttonStyle(.borderedProminent).tint(Theme.emberDeep).keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Theme.surfaceRaised)
            }
        }
        .background(Theme.background)
        .alert("Rename “\(pc.name)”", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Rename") {
                var renamed = pc
                renamed.name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                store.save(renamed)
            }
            .disabled(store.nameProblem(newName, renaming: pc.id) != nil)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Up to \(WindowsPCName.limit) characters, and not another PC's name.")
        }
        .alert("Delete “\(pc.name)”?", isPresented: $deleting) {
            Button("Delete", role: .destructive) {
                store.delete(pc.id)
                picked = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let games = store.gamesUsing(pc.id).count
            Text(games == 0 ? "No game in the library uses it. No game files change."
                 : "\(games == 1 ? "1 game uses" : "\(games) games use") it and will get Wine default. No game files change.")
        }
    }

    /// The popover's size: both sides and the buttons, without scrolling for the shipped PCs.
    static let popoverSize = CGSize(width: 660, height: 440)

    /// "Same as <launcher>" for a launcher's game that can follow its launcher's PC for games, else nil.
    static func follow(for game: Game, action: @escaping () -> Void) -> Follow? {
        guard let launcher = StoreLaunchers.pcLauncher(of: game) else { return nil }
        let store = WindowsPCStore.shared
        let pc = store.pc(launcher.gamesWindowsPC) ?? store.pc(WindowsPCStore.defaultID)
            ?? WindowsPC(id: WindowsPCStore.defaultID, name: "Wine default")
        return Follow(title: "Same as \(StoreLaunchers.shortName(launcher))", pc: pc, isCurrent: game.windowsPC == nil,
                      action: action)
    }

    // MARK: Names

    private func list(_ pc: WindowsPC, following: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if !store.own.isEmpty { heading("Built in") }
                    ForEach(store.builtIn) { name($0, selected: !following && $0.id == pc.id) }
                    if !store.own.isEmpty {
                        heading("My presets").padding(.top, 12)
                        ForEach(store.own) { name($0, selected: !following && $0.id == pc.id) }
                    }
                    if let follow {
                        heading("For this launcher's games").padding(.top, 12)
                        entry(follow.title, selected: following, current: follow.isCurrent,
                              pick: { picked = Self.followID }, use: { follow.action() })
                            .help("No PC of its own: the game gets the PC chosen in the launcher tab's Settings (now \(follow.pc.name))")
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 4) {
                Button { picked = store.add(WindowsPC(id: "", name: "")).id } label: {
                    Image(systemName: "plus").frame(width: 26, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("New preset").accessibilityLabel("New preset")
                Menu {
                    Button("Duplicate") { picked = store.add(pc).id }
                    Button("Rename…") { newName = pc.name; renaming = true }.disabled(store.isBuiltIn(pc.id))
                    Divider()
                    Button("Delete…", role: .destructive) { deleting = true }.disabled(store.isBuiltIn(pc.id))
                } label: {
                    Image(systemName: "ellipsis").frame(width: 26, height: 24).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("Duplicate, rename or delete").accessibilityLabel("More preset actions")
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text)
            .padding(.horizontal, 10).padding(.vertical, 8)
        }
        .background(Theme.surface.opacity(0.5))
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 8).padding(.bottom, 3).accessibilityAddTraits(.isHeader)
    }

    private func name(_ pc: WindowsPC, selected: Bool) -> some View {
        entry(pc.name, selected: selected, current: use != nil && pc.id == current && !(follow?.isCurrent ?? false),
              pick: { picked = pc.id }, use: { use?(pc.id) })
            .help(pc.name)
    }

    private func entry(_ title: String, selected: Bool, current: Bool, pick: @escaping () -> Void,
                       use: @escaping () -> Void) -> some View {
        Button(action: pick) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if current {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                        .accessibilityLabel("Used by this game")
                }
            }
            .foregroundStyle(selected ? Color.white : Theme.text)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(selected ? Theme.emberDeep : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded { if self.use != nil { use() } })
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Values

    private func details(_ pc: WindowsPC, following: Bool) -> some View {
        let locked = following || store.isBuiltIn(pc.id)
        let games = store.gamesUsing(pc.id).count
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    Text(following ? "\(follow!.title) · \(pc.name)" : pc.name)
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    if locked, !following {
                        Image(systemName: "lock.fill").font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                            .help("Duplicate to edit").accessibilityLabel("Locked. Duplicate to edit.")
                    }
                }
                .frame(height: 20)
                if following {
                    Text("The PC chosen in the launcher tab's Settings, for its games without a PC of their own. Change it there.")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                } else if !locked {
                    Text(games == 0 ? "No game uses it yet."
                         : "Used by \(games == 1 ? "1 game" : "\(games) games"): a change here changes \(games == 1 ? "it" : "them") too.")
                        .font(.system(size: 11)).foregroundStyle(games == 0 ? Theme.textSecondary : Theme.warning)
                }
                VStack(alignment: .leading, spacing: 0) {
                    WindowsPCRows(pc: pc, editable: !locked, set: { field, value in
                        var changed = pc
                        changed[field] = value
                        store.save(changed)
                    }) { EmptyView() }
                    WindowsPCLegend { EmptyView() }
                }
                .padding(.horizontal, 14)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.stroke))
            }
            .padding(16)
        }
    }
}
