import SwiftUI

/// The line above the library: once the question whether to look daily, later "New game profiles: 3 new, 2 changed".
struct ProfilesBanner: View {
    static let promise = "Asks macgametest.com, or GitHub, for one file. No account, no game names, nothing about your Mac."
    @ObservedObject private var updates = ProfileUpdates.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let plan = updates.plan, updates.recommends {
            line("sparkles", "New game profiles: \(plan.counts.isEmpty ? "small changes" : plan.counts)", nil) {
                Button("Later") { updates.later() }.buttonStyle(QuietButtonStyle(small: true))
                    .help("Shown again tomorrow. “Check for Profiles…” in the MGT Launcher menu works any time.")
                Button("What’s New") { openWindow(id: ProfileUpdates.windowID) }.buttonStyle(QuietButtonStyle(small: true))
                Button("Update") {
                    openWindow(id: ProfileUpdates.windowID)
                    updates.update()
                }
                .buttonStyle(QuietButtonStyle(small: true))
                .help("Games you played keep the settings they run with; you can change that afterwards.")
            }
        } else if updates.asksForDaily {
            line("questionmark.circle", "Look for new game profiles once a day?", Self.promise) {
                Button("No") { updates.setDaily(false) }.buttonStyle(QuietButtonStyle(small: true))
                Button("Yes") { updates.setDaily(true) }.buttonStyle(QuietButtonStyle(small: true))
            }
        }
    }

    private func line<Buttons: View>(_ symbol: String, _ text: String, _ detail: String?, @ViewBuilder buttons: () -> Buttons) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(Theme.ember)
            VStack(alignment: .leading, spacing: 2) {
                Text(text).font(.system(size: 12)).foregroundStyle(Theme.text)
                if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer()
            buttons()
        }
        .padding(.horizontal, 24).padding(.vertical, 8)
        .background(Theme.surfaceRaised)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }
}

/// Game Profiles: what an update would bring, and after it what was done; the games that kept their settings or can go back.
struct ProfileUpdatesWindow: View {
    @ObservedObject private var updates = ProfileUpdates.shared
    @ObservedObject private var library = GameLibrary.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Theme.stroke).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let plan = updates.plan { offered(plan) } else { done }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
            Rectangle().fill(Theme.stroke).frame(height: 1)
            footer
        }
        .frame(minWidth: 520, minHeight: 380)
        .background(Theme.background)
        .quietFocus()
    }

    // MARK: Top and bottom

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
            Text(subtitle).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Theme.surfaceRaised)
    }

    private var title: String {
        if updates.looking { return "Looking for new game profiles…" }
        if let plan = updates.plan { return plan.counts.isEmpty ? "New game profiles" : "New game profiles: \(plan.counts)" }
        return updates.answer ?? "Game profiles"
    }

    private var subtitle: String {
        if let plan = updates.plan {
            return "Number \(plan.number)\(Self.day(plan.made)). A profile holds the settings a game was tested with. Nothing changes before you press Update."
        }
        return "\(library.bundled.count) profiles, number \(updates.number)\(library.profilesNumber > 0 ? Self.day(updates.summary.flatMap { $0.number == updates.number ? $0.made : nil }) : ", from the app itself")."
    }

    private static func day(_ made: String?) -> String { made.map { " of \(ProfileDay.text($0))" } ?? "" }

    private var footer: some View {
        HStack(spacing: 8) {
            if updates.looking { ProgressView().controlSize(.small) }
            Spacer()
            if updates.plan != nil {
                Button("Later") { updates.later(); dismiss() }.buttonStyle(QuietButtonStyle())
                Button("Update") { updates.update() }.buttonStyle(EmberButtonStyle(prominent: false)).keyboardShortcut(.defaultAction).disabled(updates.looking)
            } else {
                Button("Check Now") { updates.look() }.buttonStyle(QuietButtonStyle()).disabled(updates.looking)
                Button("Done") { dismiss() }.buttonStyle(EmberButtonStyle(prominent: false)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(Theme.surfaceRaised)
    }

    // MARK: Before the update

    @ViewBuilder private func offered(_ plan: ProfilePlan) -> some View {
        if !plan.played.isEmpty {
            part("Games you played", "They keep the settings they run with. Tick a game to give it the new ones; you can go back.") {
                ForEach(plan.played) { game in
                    row {
                        Toggle(isOn: Binding(get: { updates.ticked.contains(game.id) },
                                             set: { if $0 { updates.ticked.insert(game.id) } else { updates.ticked.remove(game.id) } })) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(game.name): use the new settings").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text)
                                changes(game.changes)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }
        }
        items("New", plan.added)
        items("Changed", plan.updated)
        items("Withdrawn", plan.gone, "MGT Launcher no longer has these. A game in your library stays as it is.")
        leftOut(plan.leftOut)
    }

    // MARK: After it, and at any time

    @ViewBuilder private var done: some View {
        let waiting = library.keptGames(inUse: true), taken = library.keptGames(inUse: false)
        if !waiting.isEmpty {
            part("Kept as they were", "You played these, so they still run with the settings from before.") {
                ForEach(waiting) { game in kept(game, "Use the New Settings") { library.useNewest(true, for: game.id) } }
            }
        }
        if !taken.isEmpty {
            part("With the new settings", nil) {
                ForEach(taken) { game in kept(game, "Go Back") { library.useNewest(false, for: game.id) } }
            }
        }
        if let summary = updates.summary {
            Text("Last update: \(summary.date.formatted(date: .abbreviated, time: .shortened)), number \(summary.number)")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            items("Added", summary.added)
            items("Updated", summary.updated)
            items("Withdrawn", summary.gone, "MGT Launcher no longer has these. A game in your library stays as it is.")
            leftOut(summary.leftOut)
        } else if waiting.isEmpty, taken.isEmpty {
            Text("New and better game settings come as game profiles, without a new version of MGT Launcher. A game that needs a newer version says so.")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func kept(_ game: Game, _ button: String, _ action: @escaping () -> Void) -> some View {
        row {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    name(game.name, opens: game.id)
                    if let own = library.kept[game.id]?.profile, let newest = library.bundledProfile(id: own.id) {
                        changes(ProfilePlan.words(own, newest, settingsOnly: true))
                    }
                }
                Spacer(minLength: 8)
                Button(button, action: action).buttonStyle(QuietButtonStyle(small: true))
            }
        }
    }

    // MARK: Parts

    private func part<Content: View>(_ title: String, _ text: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
            if let text { Hint(text) }
            VStack(alignment: .leading, spacing: 0) { content() }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.stroke))
        }
    }

    private func row<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content().frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 8)
    }

    @ViewBuilder private func items(_ title: String, _ items: [ProfilePlan.Item], _ text: String? = nil) -> some View {
        if !items.isEmpty {
            part("\(title) (\(items.count))", text) {
                ForEach(items) { item in
                    row {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                let own = library.games.first { library.profileID(of: $0) == item.id }
                                name(item.name, opens: own?.id)
                                if own != nil { Text("In your library").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textSecondary) }
                            }
                            changes(item.changes)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func leftOut(_ texts: [String]) -> some View {
        if !texts.isEmpty {
            part("Not used (\(texts.count))", nil) { ForEach(texts, id: \.self) { text in row { Hint(text) } } }
        }
    }

    private func changes(_ texts: [String]) -> some View {
        ForEach(texts, id: \.self) { text in
            Text(text).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// A game in the library opens its window.
    @ViewBuilder private func name(_ text: String, opens gameID: String?) -> some View {
        if let gameID {
            Button { Launcher.shared.openGameWindow?(gameID) } label: {
                Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.ember).underline()
            }
            .buttonStyle(.plain).help("Opens the game’s settings")
        } else {
            Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text)
        }
    }
}
