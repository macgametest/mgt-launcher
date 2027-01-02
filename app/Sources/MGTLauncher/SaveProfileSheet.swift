import AppKit
import SwiftUI

/// The Save as Profile window (debug builds): the whole profile on one page (ProfileEdit), then the list of what changes, then
/// the file (ProfileDrafts). Nothing is written before the list was seen.
struct SaveProfileSheet: View {
    let game: Game
    let profile: BundledProfile?
    var onSaved: () -> Void
    @ObservedObject private var store = DriverStore.shared
    @Environment(\.dismiss) private var dismiss

    /// The profile that is changed; nil: a new one.
    @State private var target: String?
    @State private var edit: ProfileEdit?
    @State private var project: String?
    /// What the window shows before it is written.
    @State private var changes: [ProfileEdit.Change]?
    @State private var problem: String?

    private var groups: [VariableGroup] { GroupStore.shared.groups(for: game) }
    private let rules = ProfileRules.read(Paths.resources.appendingPathComponent("ProfileRules.json"))

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "square.and.arrow.down").foregroundStyle(Theme.ember)
                Text(changes == nil ? "Save as Profile" : "What Changes").font(.headline).foregroundStyle(Theme.text)
                Spacer()
            }
            if let changes { changeList(changes) } else if edit != nil { page(Binding { edit! } set: { edit = $0 }) } else { Spacer() }
            if let problem = problem ?? (changes == nil ? edit?.problem : nil) { Hint(problem, warning: true) }
            buttons
        }
        .padding(20)
        .frame(width: 680, height: 720)
        .task {
            if let exe = game.exeURL, !game.startsByLauncherLink,
               case .done(let name) = await GameAnalyzer.timed(exe, seconds: 2, { _ in GameFolderLook.projectName(near: exe) }) { project = name }
            target = profile?.id
            load()
            if Self.snapshotChanges, let edit { changes = ProfileEdit.changes(from: edit.isNew ? [:] : edit.base, to: edit.record()) }
        }
    }

    // MARK: The page

    private func page(_ edit: Binding<ProfileEdit>) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                part("PROFILE") { profilePart(edit) }
                part("GRAPHICS", "Tick the ones the game runs with, \(ProfileEdit.most) at most. The recommended one is what Automatic uses.") { driversPart(edit) }
                part("SETTINGS FROM THIS GAME") { settingsPart(edit) }
                part("VARIABLES AND GROUPS", "The profile's and this game's own. Ticked ones are in the profile.") { linesPart(edit) }
                part("NOTES") { notesPart(edit) }
                part("IF THE GAME STOPS WORKING") { brokenPart(edit) }
            }
            .padding(.trailing, 8)
        }
    }

    private func part<Content: View>(_ title: String, _ text: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 10, weight: .bold)).kerning(0.5).foregroundStyle(Theme.textSecondary)
            if let text { Hint(text) }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func profilePart(_ edit: Binding<ProfileEdit>) -> some View {
        HStack(spacing: 8) {
            if let profile {
                Picker("", selection: Binding(get: { target }, set: { target = $0; load() })) {
                    Text("Change “\(profile.name)”").tag(Optional(profile.id))
                    Text("Make a new profile").tag(String?.none)
                }
                .labelsHidden().fixedSize()
            } else {
                Text("New profile").font(.system(size: 13)).foregroundStyle(Theme.text)
            }
            TextField("Name", text: edit.name).textFieldStyle(.mgt)
        }
        Hint(origin)
        let unlike = edit.wrappedValue.unlikeTheStandard
        if !unlike.isEmpty { Hint("Not like other modern DirectX 12 games: \(unlike.joined(separator: ", ")).") }
        if !edit.wrappedValue.place.isEmpty {
            check("Add how this copy is found: \(edit.wrappedValue.place)", edit.addsPlace).disabled(edit.wrappedValue.isNew)
        }
        if let exe = game.exeURL?.lastPathComponent, !game.startsByLauncherLink {
            check("Only this game has a program called \(exe) (its name alone then finds the profile)", edit.onlyThisGame).disabled(!canBeClear(exe))
        }
        check("Needs this build (\(AppUpdate.build)) or newer", edit.needsThisBuild).help("Older builds say so before they start the game")
    }

    private var origin: String {
        guard let target else { return "It counts at once on this Mac." }
        return ProfileDrafts.draft(target) != nil ? "This Mac's own profile. It counts at once on this Mac."
            : "It comes with the app and stays there as it is. The changed one counts at once on this Mac."
    }

    @ViewBuilder private func driversPart(_ edit: Binding<ProfileEdit>) -> some View {
        ForEach(edit.drivers) { driver in
            let id = driver.wrappedValue.id, known = DefaultDriverRule(rawValue: id) != nil
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    check(ProfileEdit.title(id), driver.offered, size: 13).disabled(!known || edit.wrappedValue.recommended == id)
                    if id == edit.wrappedValue.using { Text("in use now").font(.system(size: 11)).foregroundStyle(Theme.textSecondary) }
                    Spacer(minLength: 8)
                    if edit.wrappedValue.recommended == id {
                        Text("Recommended").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.ember)
                    } else if known {
                        Button("Recommend") { edit.wrappedValue.recommend(id) }.buttonStyle(QuietButtonStyle(small: true))
                    }
                    Picker("", selection: driver.status) { ForEach(ProfileEdit.statuses, id: \.self) { Text($0.label).tag($0) } }
                        .labelsHidden().frame(width: 170)
                        .help("What you saw with these graphics")
                }
                TextField("A word about it, if needed", text: driver.note).textFieldStyle(.mgt).font(.system(size: 12))
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        }
        let more = Self.allDrivers.filter { id in !edit.wrappedValue.drivers.contains { $0.id == id } }
        if !more.isEmpty {
            Menu("Add Graphics") { ForEach(more, id: \.self) { id in Button(ProfileEdit.title(id)) { edit.wrappedValue.add(driver: id) } } }.fixedSize()
        }
        let same = edit.wrappedValue.startingWithTheSame.map { ProfileEdit.title($0.id) }
        if !same.isEmpty { Hint("\(same.joined(separator: " and ")) starts with the same PC, translator and arguments as the graphics in use.") }
        if edit.wrappedValue.using == nil { Hint("The graphics in use can't be in a profile: it takes no settings from them.") }
    }

    /// The graphics this app has and a profile can name.
    private static var allDrivers: [String] {
        let rules: [DefaultDriverRule] = [.d3dMetal, .mgtDXMT, .mullion, .kiln, .kosmicKrisp, .mtld3d, .wineMetalGL]
        return rules.map(\.rawValue).filter { DriverChoice(rawValue: ProfileEdit.record($0)).isInThisApp }
    }

    @ViewBuilder private func settingsPart(_ edit: Binding<ProfileEdit>) -> some View {
        let isNew = edit.wrappedValue.isNew
        if !isNew, !edit.wrappedValue.settings.contains(where: \.differs) { Hint("The same as the profile's.") }
        ForEach(edit.settings) { setting in
            let value = setting.wrappedValue
            if isNew || value.differs {
                check("\(value.title): \(value.now)" + (isNew ? "" : " (the profile has \(value.before))"), setting.taken)
            }
        }
        if edit.wrappedValue.leavesSettingsOut, let using = edit.wrappedValue.using, edit.wrappedValue.settings.contains(where: \.differs) {
            Hint("PC, translator and arguments are saved only when \(ProfileEdit.title(using)) is ticked above.", warning: true)
        }
        let rest = notSaved
        if !rest.isEmpty { Hint("Not in a profile, they stay this game's own: \(rest.joined(separator: ", ")).") }
    }

    @ViewBuilder private func linesPart(_ edit: Binding<ProfileEdit>) -> some View {
        let groups = self.groups
        ForEach(edit.lines) { line in
            let value = line.wrappedValue
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Toggle("", isOn: line.included).toggleStyle(.checkbox).labelsHidden().accessibilityLabel("\(value.name) in the profile")
                    TextField("NAME", text: line.name).textFieldStyle(.mgt).font(.system(size: 11, design: .monospaced)).frame(width: 250)
                        .disabled(value.index != nil)
                    Text("=").foregroundStyle(Theme.textSecondary)
                    TextField("value", text: line.value).textFieldStyle(.mgt).font(.system(size: 11, design: .monospaced))
                    Picker("", selection: line.driver) {
                        Text("All graphics").tag(String?.none)
                        ForEach(driverWords(edit.wrappedValue, value.driver), id: \.self) { Text(ProfileEdit.title($0)).tag(Optional($0)) }
                    }
                    .labelsHidden().frame(width: 150)
                }
                let remarks = [ProfileEdit.groupText(value, groups), value.remark].compactMap { $0 }
                if !remarks.isEmpty { Hint(remarks.joined(separator: " · ")).padding(.leading, 24) }
                if value.included, !value.name.isEmpty, ProfileEdit.onlyWithTheApp(value, rules) {
                    Hint("Not on the list for profiles from the internet: with it this profile only comes with the app.", warning: true).padding(.leading, 24)
                }
            }
            .opacity(value.included ? 1 : 0.6)
        }
        Button("Add a Variable") { edit.wrappedValue.addLine() }.buttonStyle(QuietButtonStyle(small: true))
    }

    private func driverWords(_ edit: ProfileEdit, _ own: String?) -> [String] {
        var words = edit.drivers.filter(\.offered).map { ProfileEdit.record($0.id) }
        if let own, !words.contains(own) { words.append(own) }
        return words
    }

    @ViewBuilder private func notesPart(_ edit: Binding<ProfileEdit>) -> some View {
        TextField("Short note, under the cover", text: edit.shortNote).textFieldStyle(.mgt).font(.system(size: 12))
        TextEditor(text: edit.note).font(.system(size: 12)).frame(height: 80)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.stroke)).accessibilityLabel("Note")
    }

    @ViewBuilder private func brokenPart(_ edit: Binding<ProfileEdit>) -> some View {
        check("This game no longer works", edit.broken.on)
        if edit.wrappedValue.broken.on {
            TextField("Why, in one sentence", text: edit.broken.reason).textFieldStyle(.mgt).font(.system(size: 12))
            Picker("Which copy", selection: edit.broken.store) {
                Text("Every copy").tag("")
                ForEach(Store.allCases, id: \.self) { Text("Only from \($0.short)").tag($0.rawValue) }
            }
            .font(.system(size: 12)).fixedSize()
            Hint("It is marked as broken, and installing or starting it asks first. Its results and settings stay.")
        }
    }

    private func check(_ title: String, _ on: Binding<Bool>, size: CGFloat = 12) -> some View {
        Toggle(isOn: on) { Text(title).font(.system(size: size)).fixedSize(horizontal: false, vertical: true) }
            .toggleStyle(.checkbox).foregroundStyle(Theme.text)
    }

    /// Settings of this game a profile has no field for: said, never dropped silently.
    private var notSaved: [String] {
        var items: [String] = []
        if game.msyncOff { items.append("Fast Sync off") }
        if !game.dllOverrides.isEmpty { items.append("DLL overrides (\(game.dllOverrides))") }
        if !game.windowsPCCustom.isEmpty || !game.dlssPCCustom.isEmpty { items.append("its own PC values") }
        if game.metalFXScale != nil { items.append("MetalFX scale") }
        if let limit = game.frameLimit { items.append("frame limit \(limit) (D3DMetal)") }
        if let limit = game.dxmtFrameLimit { items.append("frame limit \(limit) (MGT DXMT)") }
        if game.rayTracingOff { items.append("ray tracing off (D3DMetal)") }
        if game.dxmtRayTracingOff { items.append("ray tracing off (MGT DXMT)") }
        if game.metal4Off { items.append("Metal 4 off") }
        if let hide = game.hideWine { items.append("Hide Wine \(hide ? "on" : "off")") }
        if let display = game.openOn { items.append("opens on \(display.name)") }
        if game.hiResDisplay { items.append("high resolution") }
        return items
    }

    private func canBeClear(_ exe: String) -> Bool {
        let name = exe.lowercased()
        return !GameAnalyzer.isCommonName(exe) && !GameLibrary.shared.bundled.contains { other in
            other.id != target && other.matchingPrograms.contains { $0.name.lowercased() == name }
        }
    }

    // MARK: What changes

    @ViewBuilder private func changeList(_ changes: [ProfileEdit.Change]) -> some View {
        if changes.isEmpty {
            Text("Nothing changes.").font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
            Spacer()
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach([ProfileEdit.Change.Kind.added, .changed, .removed], id: \.self) { kind in
                        let lines = changes.filter { $0.kind == kind }
                        if !lines.isEmpty {
                            part(kind.rawValue.uppercased()) {
                                ForEach(lines) { line in
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        Image(systemName: kind == .added ? "plus" : kind == .changed ? "pencil" : "minus")
                                            .font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.ember).frame(width: 14)
                                        Text(line.text).font(.system(size: 12)).foregroundStyle(Theme.text)
                                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.trailing, 8)
            }
        }
    }

    private var buttons: some View {
        HStack {
            if changes == nil {
                if let target, ProfileDrafts.hasBefore(target) {
                    Button("Go Back to the One Before…") { goBack(target) }.buttonStyle(QuietButtonStyle())
                        .help("The profile as it was before the last save")
                }
                if let target, ProfileDrafts.draft(target) != nil {
                    Button("Take Away…") { takeAway(target) }.buttonStyle(QuietButtonStyle())
                        .help("Moves this Mac's own profile to the Trash; the app's own counts again, if it has one")
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([ProfileDrafts.file(target)]) }.buttonStyle(QuietButtonStyle())
                }
            }
            Spacer()
            if let changes {
                Button("Back") { self.changes = nil; problem = nil }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Save") { save() }.buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction).disabled(changes.isEmpty)
            } else {
                Button("Cancel") { dismiss() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Save…") { if let edit { changes = ProfileEdit.changes(from: edit.isNew ? [:] : edit.base, to: edit.record()) } }
                    .buttonStyle(EmberButtonStyle()).disabled(edit?.problem != nil)
                    .help("Shows what changes first")
            }
        }
    }

    // MARK: Load and save

    private func load() {
        problem = nil
        let old = target.flatMap { ProfileDrafts.draft($0) ?? ProfileDrafts.bundledFile($0) }
        let id = target ?? ProfileDrafts.newID(for: game.name)
        edit = ProfileEdit(base: old ?? ProfileDrafts.newProfile(game, id: id), game: game, isNew: old == nil, project: project, groups: groups)
    }

    private func save() {
        guard let edit, edit.problem == nil else { return }
        var record = edit.record()
        // A new one is named after the name it was given.
        if edit.isNew, target == nil { record["id"] = ProfileDrafts.newID(for: edit.name) }
        guard let id = record["id"] as? String else { return }
        do {
            try ProfileDrafts.save(record, id: id)
            Engine.shared.report("log \(game.name): profile \(edit.isNew ? "made" : "changed") in Profiles/Local/\(id).json")
            use(id)
            onSaved()
            dismiss()
        } catch {
            problem = "The profile could not be written: \(error.localizedDescription)"
        }
    }

    /// The library reads it, and the game it was made from uses it.
    private func use(_ id: String) {
        let library = GameLibrary.shared
        library.reloadProfiles()
        guard library.bundledProfile(id: id) != nil, var saved = library.game(game.id), library.profile(for: saved)?.id != id,
              !StoreLaunchers.isLauncher(saved) else { return }
        library.link(id, to: &saved)
        library.save(saved)
    }

    private func goBack(_ id: String) {
        guard Alerts.show("Go back to the profile before the last save?", "What was saved last is kept, so you can go back to it the same way.",
                          buttons: ["Go Back", "Cancel"]) == 0 else { return }
        again { try ProfileDrafts.goBack(id) }
    }

    private func takeAway(_ id: String) {
        guard Alerts.show("Take this Mac's own profile away?",
                          "Profiles/Local/\(id).json goes to the Trash. \(ProfileDrafts.bundledFile(id) == nil ? "The game keeps its settings, but has no profile." : "The app's own profile counts again.")",
                          buttons: ["Move to Trash", "Cancel"]) == 0 else { return }
        again { try FileManager.default.trashItem(at: ProfileDrafts.file(id), resultingItemURL: nil) }
    }

    private func again(_ change: () throws -> Void) {
        do {
            try change()
            GameLibrary.shared.reloadProfiles()
            onSaved()
            dismiss()
        } catch { problem = "The profile could not be changed: \(error.localizedDescription)" }
    }

    /// Debug pictures: MGT_SNAPSHOT_SAVE_PROFILE=changes opens the list of changes.
    private static var snapshotChanges: Bool { ProcessInfo.processInfo.environment["MGT_SNAPSHOT_SAVE_PROFILE"] == "changes" }
}
