import SwiftUI

/// The game's variables in the Advanced section: its groups, the profile's and its own (one line each: the group's
/// MGT_GROUP_ name, on or off, its variables to leave out or give another value), the profile's other variables (each can be turned off for this game), and its single variables.
/// Pasting or typing `NAME=value` into the name field splits it into the two fields (not added: the value may need a
/// change first); several assignments in one paste wait below and come one after another. Return in either field adds
/// the row, ⌘Return from anywhere in the list.
struct EnvironmentVariablesEditor: View {
    @Binding var game: Game
    @ObservedObject private var groupStore = GroupStore.shared
    @Environment(\.openWindow) private var openWindow
    @State private var entry = VariableEntry()
    /// Why Return or Add did nothing, shown until the fields change.
    @State private var refusal: (entry: VariableEntry, reason: String)?
    /// The variable already in the list that the last Add gave a new value.
    @State private var replaced: String?
    @FocusState private var focus: Field?
    @State private var openGroups: Set<String> = []
    @State private var profileOpen = false
    @State private var addingGroup = false
    @State private var savingGroup = false
    /// The Groups view as a chooser for this game.
    @State private var choosingGroups = false
    private enum Field { case name, value }

    /// The profile's groups first, then the game's own (GroupLine and Game.groupKeys).
    private var groupKeys: [String] { game.groupKeys }
    private var singleKeys: [String] { game.extraEnvironment.keys.filter { !$0.hasPrefix(GroupStore.prefix) }.sorted() }

    /// The profile's variables for the game's Graphics choice, also the ones turned off; its groups have rows of their own.
    private var profileVariables: [ProfileVariable] {
        let driver = game.resolvedDriver.profileRuleName
        return (GameLibrary.shared.profile(for: game)?.environment ?? []).filter {
            ($0.whenDriver == nil || $0.whenDriver == driver) && !$0.name.hasPrefix(GroupStore.prefix)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Variables").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                    .help("Set for this game's launches only. A group turns on a named set of variables with one line; the profile's variables come with the game; single variables are your own and win on the same name. Enter NAME=value in either empty field to split it; Return adds.")
                Spacer()
                Button("Groups…") { choosingGroups = true }
                    .buttonStyle(QuietButtonStyle())
                    .help("Every group this game's Wine has and your own: what each sets; add or remove them for this game")
                    .sheet(isPresented: $choosingGroups) {
                        GroupsView(game: $game, done: { choosingGroups = false })
                            .frame(width: 720, height: 480).themed().quietFocus()
                    }
            }
            if !groupKeys.isEmpty || !profileVariables.isEmpty || !singleKeys.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(groupKeys, id: \.self) { groupRow($0) }
                    if !profileVariables.isEmpty { profileRows }
                    if !singleKeys.isEmpty { singleRows }
                }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.stroke))
            }
            HStack(spacing: 6) {
                TextField("", text: $entry.name, prompt: Text("NAME")).textFieldStyle(.mgt).accessibilityLabel("Variable name")
                    .font(.system(size: 11, design: .monospaced)).frame(maxWidth: 220)
                    .focused($focus, equals: .name)
                    .onSubmit(add)
                    .onChange(of: entry.name) { if entry.splitName() { focus = .value } }
                Text("=").foregroundStyle(Theme.textSecondary)
                TextField("", text: $entry.value, prompt: Text("value")).textFieldStyle(.mgt).accessibilityLabel("Variable value")
                    .font(.system(size: 11, design: .monospaced))
                    .focused($focus, equals: .value)
                    .onSubmit(add)
                    .onChange(of: entry.value) { before, _ in if entry.splitValue(before: before) { focus = .value } }
                Button("Add", action: add)
                    .buttonStyle(QuietButtonStyle())
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Add this variable (Return in either field, or ⌘Return)")
            }
            HStack(spacing: 8) {
                Button { addingGroup = true } label: { Label("Add Group…", systemImage: "square.stack.3d.up") }
                    .buttonStyle(QuietButtonStyle())
                    .popover(isPresented: $addingGroup, arrowEdge: .bottom) { AddGroupPanel(game: $game) }
                Button("Save as Group…") { savingGroup = true }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(singleKeys.isEmpty)
                    .help("Makes a group of some of this game's single variables, so other games can use them too")
                    .sheet(isPresented: $savingGroup) { SaveAsGroupSheet(game: $game).themed().quietFocus() }
            }
            if let refusal, refusal.entry == entry { Hint(refusal.reason, warning: true) }
            if let replaced, game.extraEnvironment[replaced] != nil {
                Hint("\(replaced) was already in the list. It now has the new value.")
            }
            if !entry.waiting.isEmpty {
                Hint("\(entry.waiting.count) more from the paste: \(entry.waiting.map(\.name).joined(separator: ", ")). Return adds the one in the fields and brings the next.")
            }
        }
    }

    // MARK: Rows

    private func divider() -> some View { Rectangle().fill(Theme.stroke).frame(height: 1) }

    @ViewBuilder private func groupRow(_ key: String) -> some View {
        let id = String(key.dropFirst(GroupStore.prefix.count))
        let group = groupStore.group(id, for: game)
        let line = GroupLine(game.groupLine(key) ?? "")
        let fromProfile = game.isProfileGroup(key)
        let open = openGroups.contains(key)
        let set: (GroupLine) -> Void = { changed in game.setGroupLine(key, changed.text) }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if open { openGroups.remove(key) } else { openGroups.insert(key) }
                } label: {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0)).foregroundStyle(Theme.textSecondary).frame(width: 12)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(open ? "Close \(key)" : "Open \(key)")
                Text(key).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(line.isOn ? Theme.text : Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                chip("group · \(group?.variables.count ?? 0)")
                if fromProfile { chip("from the profile") }
                if !line.leftOut.isEmpty { chip("\(line.leftOut.count) left out") }
                if !line.changed.isEmpty { chip("\(line.changed.count) changed") }
                if group == nil {
                    Text("not known to this game's Wine").font(.system(size: 11)).foregroundStyle(Theme.warning)
                }
                Spacer(minLength: 8)
                if let levels = group?.levels, !levels.isEmpty {
                    Picker("", selection: Binding(get: { line.isOn ? line.level : "0" }, set: { level in
                        var changed = line
                        changed.level = level
                        set(changed)
                    })) {
                        Text("Off").tag("0")
                        Text("On").tag("1")
                        ForEach(levels.keys.sorted(), id: \.self) { Text("Level \($0)").tag($0) }
                    }
                    .labelsHidden().fixedSize()
                } else {
                    Toggle("", isOn: Binding(get: { line.isOn }, set: { on in
                        var changed = line
                        changed.level = on ? "1" : "0"
                        set(changed)
                    }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(Theme.ember)
                    .help(line.isOn ? "On for this game; off keeps the line without setting its variables" : "Off: kept in the list, not set")
                }
                if fromProfile {
                    // The profile's line stays; only the game's own changes to it can go.
                    Button { game.setGroupLine(key, nil) } label: { Image(systemName: "arrow.uturn.backward.circle") }
                        .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
                        .disabled(game.extraEnvironment[key] == nil).opacity(game.extraEnvironment[key] == nil ? 0.3 : 1)
                        .help("Back to the profile's setting for this group").accessibilityLabel("Reset \(key)")
                } else {
                    Button { game.setGroupLine(key, nil) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
                        .help("Remove the group from this game").accessibilityLabel("Remove \(key)")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .help(group.map { "\($0.title). \($0.description)" } ?? key)
            if open, let group {
                ForEach(group.variables.keys.sorted(), id: \.self) { name in
                    let out = line.leftOut.contains(name)
                    let own = group.variables[name] ?? ""
                    let value = line.value(of: name)
                    HStack(spacing: 6) {
                        Text(name).font(.system(size: 11, design: .monospaced)).strikethrough(out)
                        Text("=").font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                        if own.contains(";") {
                            // Several items in one value: the line can't hold it. A single variable of the same name
                            // is joined to it instead.
                            Text(own).font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle).strikethrough(out)
                                .textSelection(.enabled)
                                .help("Several items: add your own \(name) as a single variable below; it is joined to this one")
                        } else {
                            TextField("", text: Binding(get: { value ?? own }, set: { typed in
                                var changed = line
                                if changed.setValue(typed == own ? nil : typed, of: name) { set(changed) }
                            }))
                            .textFieldStyle(.mgt).font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(value != nil ? Theme.ember : (out ? Theme.textSecondary : Theme.text))
                            .disabled(out)
                            .help(value != nil ? "Changed for this game; the group has \(own)" : "The group's value; type another for this game (no ;)")
                            .accessibilityLabel("Value of \(name)")
                        }
                        if value != nil {
                            Button {
                                var changed = line
                                changed.setValue(nil, of: name)
                                set(changed)
                            } label: { Image(systemName: "arrow.uturn.backward") }
                                .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
                                .help("Back to the group's value, \(own)").accessibilityLabel("Reset \(name)")
                        }
                        Button(out ? "Put Back" : "Leave Out") {
                            var changed = line
                            if out { changed.leftOut.removeAll { $0 == name } } else { changed.leftOut.append(name) }
                            set(changed)
                        }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(out ? Theme.ember : Theme.textSecondary)
                    }
                    .foregroundStyle(out ? Theme.textSecondary : Theme.text)
                    .padding(.leading, 32).padding(.trailing, 12).padding(.vertical, 3)
                }
                Text(group.title + (line.isOn ? "" : " (off)") + "  ·  \(key)=\(line.text)")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    .padding(.leading, 32).padding(.trailing, 12).padding(.bottom, 6)
            }
            divider()
        }
    }

    @ViewBuilder private var profileRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button { profileOpen.toggle() } label: {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(profileOpen ? 90 : 0)).foregroundStyle(Theme.textSecondary).frame(width: 12)
                }
                .buttonStyle(.plain)
                Text("From the game's profile").font(.system(size: 12)).foregroundStyle(Theme.text)
                chip("\(profileVariables.count)")
                let off = profileVariables.filter { game.profileVariablesOff.contains($0.name) }.count
                if off > 0 { chip("\(off) off") }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            if profileOpen {
                ForEach(profileVariables, id: \.self) { variable in
                    let on = !game.profileVariablesOff.contains(variable.name)
                    HStack(spacing: 6) {
                        Text("\(variable.name)=\(variable.value)").font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(on ? Theme.text : Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: 8)
                        Toggle("", isOn: Binding(get: { on }, set: { value in
                            if value { game.profileVariablesOff.removeAll { $0 == variable.name } }
                            else if !game.profileVariablesOff.contains(variable.name) { game.profileVariablesOff.append(variable.name) }
                        }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(Theme.ember)
                        .help("Off: this game starts without the profile's \(variable.name)")
                    }
                    .padding(.leading, 32).padding(.trailing, 12).padding(.vertical, 3)
                }
                Spacer().frame(height: 4)
            }
            divider()
        }
    }

    @ViewBuilder private var singleRows: some View {
        Text("Single variables").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 12).padding(.top, 7).padding(.bottom, 2)
        ForEach(singleKeys, id: \.self) { key in
            HStack(spacing: 6) {
                Text(key).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.text)
                Text("=").foregroundStyle(Theme.textSecondary)
                TextField("", text: Binding(
                    get: { game.extraEnvironment[key] ?? "" },
                    set: { game.extraEnvironment[key] = $0 }
                ))
                .textFieldStyle(.mgt).font(.system(size: 11, design: .monospaced))
                Button { game.extraEnvironment.removeValue(forKey: key) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
                    .help("Remove \(key)").accessibilityLabel("Remove \(key)")
            }
            .padding(.horizontal, 12).padding(.vertical, 3)
        }
        Spacer().frame(height: 6)
    }

    private func chip(_ text: String) -> some View {
        Text(text).font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Theme.stroke))
    }

    // MARK: Adding

    private func add() {
        refusal = nil
        replaced = nil
        switch entry.take() {
        case .add(let variable):
            if let old = game.extraEnvironment[variable.name], old != variable.value { replaced = variable.name }
            game.extraEnvironment[variable.name] = variable.value
            focus = entry.name.isEmpty ? .name : .value
        case .refused(let reason):
            refusal = (entry, reason)
        case .nothing:
            break
        }
    }
}

/// Add Group…: the groups this game's Wine knows and the user's own, by title and MGT_GROUP_ name, with search; ticking
/// one adds its line (on), unticking removes it. A group from the game's profile is ticked while on; unticking turns it
/// off for this game (the profile stays as it is).
struct AddGroupPanel: View {
    @Binding var game: Game
    @ObservedObject private var groupStore = GroupStore.shared
    @State private var search = ""

    var body: some View {
        let all = groupStore.groups(for: game)
        let shown = search.isEmpty ? all : all.filter {
            $0.title.localizedCaseInsensitiveContains(search) || $0.description.localizedCaseInsensitiveContains(search)
                || $0.id.localizedCaseInsensitiveContains(search)
        }
        VStack(alignment: .leading, spacing: 8) {
            TextField("", text: $search, prompt: Text("Search groups")).textFieldStyle(.mgt)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if shown.isEmpty {
                        Text(all.isEmpty ? "This game's Wine has no groups, and you have none of your own yet." : "No group matches.")
                            .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).padding(8)
                    }
                    ForEach(shown) { group in
                        let fromProfile = game.isProfileGroup(group.key)
                        // A profile's group is ticked while it is on; unticking turns it off for this game.
                        let added = fromProfile ? game.groupIsOn(group.key) : game.extraEnvironment[group.key] != nil
                        Button {
                            if fromProfile { game.setGroupLine(group.key, added ? "0" : "1") }
                            else { game.setGroupLine(group.key, added ? nil : "1") }
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: added ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(added ? Theme.ember : Theme.textSecondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(group.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text)
                                        Text("\(group.variables.count)").font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                                        if group.user { Text("yours").font(.system(size: 10)).foregroundStyle(Theme.textSecondary) }
                                        if fromProfile { Text("from the profile").font(.system(size: 10)).foregroundStyle(Theme.textSecondary) }
                                    }
                                    Text(group.key).font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                                        .lineLimit(1).truncationMode(.middle)
                                    if !group.description.isEmpty {
                                        Text(group.description).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                                            .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 380, height: 420)
    }
}

/// Save as Group…: some of the game's single variables become one of the user's groups; the game then has the group
/// (on) in their place.
struct SaveAsGroupSheet: View {
    @Binding var game: Game
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String> = []
    @State private var title = ""
    @State private var description = ""

    private var singles: [String] { game.extraEnvironment.keys.filter { !$0.hasPrefix(GroupStore.prefix) }.sorted() }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save as Group").font(.system(size: 15, weight: .semibold))
            Text("The ticked variables become a group of yours. This game gets the group in their place, and other games can add it too.")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            TextField("", text: $title, prompt: Text("Name, like My Forza tweaks")).textFieldStyle(.mgt)
            TextField("", text: $description, prompt: Text("What it is for (optional)")).textFieldStyle(.mgt)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(singles, id: \.self) { name in
                        Toggle(isOn: Binding(get: { chosen.contains(name) }, set: { if $0 { chosen.insert(name) } else { chosen.remove(name) } })) {
                            Text("\(name) = \(game.extraEnvironment[name] ?? "")").font(.system(size: 11, design: .monospaced))
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }
            .frame(maxHeight: 240)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Group") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty || title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { chosen = Set(singles) }
    }

    private func save() {
        let store = GroupStore.shared
        let id = store.newID(for: title)
        var variables: [String: String] = [:]
        for name in chosen { variables[name] = game.extraEnvironment[name] ?? "" }
        store.saveUser(VariableGroup(id: id, title: title.trimmingCharacters(in: .whitespaces), description: description,
                                     variables: variables, levels: [:], version: 1, user: true))
        for name in chosen { game.extraEnvironment.removeValue(forKey: name) }
        game.extraEnvironment[GroupStore.prefix + id] = "1"
        dismiss()
    }
}
