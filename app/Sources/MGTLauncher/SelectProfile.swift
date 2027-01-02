import SwiftUI

// MARK: Select a Profile

/// The line of the game window that says which profile a game uses, with the list to choose another from. What is chosen
/// is in the window's draft until Save or Add.
struct ProfileRow: View {
    @Binding var game: Game
    var adding: Bool
    /// While it is added: what its files say (GameNotes.summary), nil as long as it is not known.
    var found: String? = nil
    @ObservedObject private var library = GameLibrary.shared
    @State private var selecting = false
    @State private var suggesting = false

    private var profile: BundledProfile? { library.profile(for: game) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Profile").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                Text(profile?.name ?? (game.notLinked == true ? "None, your choice" : "None"))
                    .font(.system(size: 13)).foregroundStyle(profile == nil ? Theme.textSecondary : Theme.text)
                    .lineLimit(1).truncationMode(.middle)
                if let mark { Text(mark).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize() }
                Spacer(minLength: 8)
                Button("Select…") { selecting = true }.buttonStyle(QuietButtonStyle())
                    .help("The settings a game is known to run with. Choose a profile by hand, or none.")
            }
            if let profile {
                if let mark = profile.broken(for: game.source.store) {
                    Hint(mark.line, warning: true)
                        .help([mark.gameVersion.map { "Seen with game version \($0)." }, mark.app.map { "Seen on \($0)." }].compactMap { $0 }.joined(separator: " "))
                }
                if let line = otherStore(profile) { Hint(line) }
                if let build = profile.missingBuild {
                    Hint("This game needs MGT Launcher build \(String(build)) or newer. This is build \(AppUpdate.build).", warning: true)
                } else if let build = profile.betterBuild {
                    Hint("This game runs better with MGT Launcher build \(String(build)) or newer.")
                }
            } else if !adding, let known = library.profileToOffer(game) {
                HStack(spacing: 8) {
                    Hint("There is a profile for \(known.name).")
                    Button("Use It") { library.link(known.id, to: &game) }.buttonStyle(QuietButtonStyle(small: true))
                        .help("Uses the settings this game is known to run with. What you changed yourself stays.")
                }
            } else if !adding, let maybe = library.profileToAsk(game) {
                HStack(spacing: 8) {
                    Hint("Is this \(maybe.name)? It has a profile.")
                    Button("Use It") { library.link(maybe.id, to: &game) }.buttonStyle(QuietButtonStyle(small: true))
                        .help("Uses the settings \(maybe.name) is known to run with. What you changed yourself stays.")
                }
            } else if let found = adding ? found : GameNotes.shared.summary(for: game) {
                HStack(spacing: 8) {
                    Hint("No profile for this game yet. Found: \(found).")
                    Button("Suggestions…") { suggesting = true }.buttonStyle(QuietButtonStyle(small: true)).disabled(!game.isInstalled)
                        .help("What the game's files suggest for its settings. Nothing changes until you apply it.")
                }
                .sheet(isPresented: $suggesting) { AnalyzeSheet(game: $game, filesOnly: true).quietFocus() }
            }
        }
        .sheet(isPresented: $selecting) { SelectProfileSheet(game: $game).quietFocus() }
        .onAppear { if Self.snapshot { selecting = true } }
    }

    /// "Tested on the GOG copy; yours is from Epic": the settings are the game's, the result is another copy's.
    private func otherStore(_ profile: BundledProfile) -> String? {
        guard let own = game.source.store, profile.broken(for: own) == nil, profile.store(own) == nil else { return nil }
        let tested = (profile.testedResults ?? []).filter { $0.backend == game.resolvedDriver.rawValue }.compactMap(profile.testedStore)
        guard let first = tested.first, !tested.contains(own) else { return nil }
        return "Tested on the \(first.short) copy; yours is from \(own.short)."
    }

    private var mark: String? {
        guard let profile, AppUpdate.isDebug, let origin = library.profileOrigins[profile.id] else { return nil }
        return origin == .thisMac ? "saved on this Mac" : "from pack \(library.profilesNumber)"
    }

    /// Debug pictures (MGT_SNAPSHOT): MGT_SNAPSHOT_PROFILES=1 opens the list.
    private static var snapshot: Bool { AppUpdate.isDebug && ProcessInfo.processInfo.environment["MGT_SNAPSHOT_PROFILES"] == "1" }
}

/// Every profile there is, the likely ones first, with Automatic and No profile on top.
struct SelectProfileSheet: View {
    @Binding var game: Game
    @ObservedObject private var library = GameLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var selection: Choice?

    private enum Choice: Hashable { case automatic, none, profile(String) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Select a Profile").font(.headline).foregroundStyle(Theme.text)
            Text("A profile holds the settings a game is known to run with. The game keeps its name, cover and .exe, and what you changed yourself stays.")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            TextField("Search", text: $search).textFieldStyle(.mgt)
            List(selection: $selection) {
                if search.isEmpty {
                    row(.automatic, "Automatic", automaticText)
                    row(.none, "No profile", "Only the normal settings and your own")
                }
                let likely = likely
                if !likely.isEmpty {
                    Section("May fit") { ForEach(likely) { row($0) } }
                }
                Section(search.isEmpty ? "All profiles" : "Profiles") {
                    ForEach(others(than: Set(likely.map(\.id)))) { row($0) }
                }
            }
            .scrollContentBackground(.hidden)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
            Text(summary).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Use", action: use).buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(!changes)
            }
        }
        .padding(20)
        .frame(width: 560, height: 600)
        .onAppear { selection = current }
    }

    // MARK: The list

    private var current: Choice {
        if let id = library.profile(for: game)?.id { return .profile(id) }
        return game.notLinked == true ? .none : .automatic
    }

    /// Something would change. (Automatic for a game that only has the offer of a profile links it.)
    private var changes: Bool {
        guard let selection else { return false }
        return selection != current || (selection == .automatic && found != nil)
    }

    /// The profile Automatic would use now.
    private var found: BundledProfile? {
        if game.startsThrough != nil { return library.launcherGameProfile(game) }
        if library.isBundled(game.id) { return library.bundledProfile(id: game.id) }
        return library.match(game).sureID.flatMap(library.bundledProfile(id:)).flatMap { $0.installer == nil ? $0 : nil }
    }

    private var automaticText: String {
        found.map { "MGT Launcher finds it: \($0.name)" } ?? "MGT Launcher looks for it; none fits for sure now"
    }

    /// One made of the app's own parts only for its own game.
    private func fits(_ profile: BundledProfile) -> Bool {
        profile.installer == nil && (!profile.needsAppParts || profile.id == found?.id || profile.id == library.profile(for: game)?.id)
    }

    private func wanted(_ profile: BundledProfile) -> Bool {
        fits(profile) && (search.isEmpty || ([profile.name] + (profile.titles ?? []) + (profile.searchNames ?? []))
            .contains { GameSearch.titleMatches($0, search) })
    }

    private var likely: [BundledProfile] {
        library.likelyProfiles(game).compactMap(library.bundledProfile(id:)).filter(wanted)
    }

    private func others(than listed: Set<String>) -> [BundledProfile] {
        library.bundled.filter { !listed.contains($0.id) && wanted($0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func row(_ choice: Choice, _ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).foregroundStyle(Theme.text)
            Text(text).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
        }
        .tag(choice)
    }

    private func row(_ profile: BundledProfile) -> some View {
        let shown = profile.with(profile.option(driver: .automatic))
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name).foregroundStyle(Theme.text).lineLimit(1)
                Text([Self.graphics(shown), profile.broken(for: game.source.store) != nil ? "Broken"
                      : profile.status == .untested || profile.status == .custom ? nil : profile.status.label]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 8)
            if let build = shown.missingBuild {
                Text("Needs build \(String(build))").font(.system(size: 11)).foregroundStyle(Theme.warning)
            }
            ForEach(profile.stores, id: \.self) { StoreBadge(store: $0.store) }
        }
        .tag(Choice.profile(profile.id))
    }

    private static func graphics(_ profile: BundledProfile) -> String {
        profile.defaultDriver == .wineMetalGL ? DriverText.openGLMetal : DriverStore.shared.title(for: profile.defaultDriver.choice)
    }

    /// What the selected profile sets, in one sentence.
    private var summary: String {
        let chosen: BundledProfile?
        switch selection {
        case .profile(let id): chosen = library.bundledProfile(id: id)
        case .automatic: chosen = found
        case .some(.none), nil: chosen = nil
        }
        guard let chosen else {
            return selection == .some(.none) ? "No profile: graphics, translator and PC are chosen as for any other game." : ""
        }
        let profile = chosen.with(chosen.option(driver: game.driver, id: game.profileOption))
        var parts = [game.driver == .automatic ? Self.graphics(profile) : "\(DriverStore.shared.title(for: game.driver)) (your choice)"]
        if let translator = profile.translator { parts.append(translator == Translator.fex ? Translator.fexTitle : Translator.crossArchitectureTitle) }
        if let pc = profile.windowsPC.flatMap({ WindowsPCStore.shared.pc($0) }) { parts.append("PC \(pc.name)") }
        if profile.nvidiaDLSS == true { parts.append("DLSS") }
        if !profile.launchArguments.isEmpty { parts.append("arguments \(profile.launchArguments)") }
        if let count = profile.environment?.count, count > 0 { parts.append("\(count) variable\(count == 1 ? "" : "s")") }
        return "\(chosen.name) sets: " + parts.joined(separator: ", ") + "."
    }

    private func use() {
        guard let selection, changes else { return }
        switch selection {
        case .automatic:
            library.unlink(&game, forGood: false)
            if let found { library.link(found.id, to: &game) }
        case .none:
            library.unlink(&game, forGood: true)
        case .profile(let id):
            guard let profile = library.bundledProfile(id: id) else { return }
            if found?.id != id, !library.likelyProfiles(game).contains(id) {
                let answer = Alerts.show("This profile is for \(profile.name)",
                                         "\(game.name.isEmpty ? "This game" : game.name) doesn't look like it. Its settings may help, or the game may not run with them. You can go back to Automatic here.",
                                         buttons: ["Use Anyway", "Cancel"])
                guard answer == 0 else { return }
            }
            library.unlink(&game, forGood: false)
            library.link(id, to: &game)
        }
        dismiss()
    }
}
