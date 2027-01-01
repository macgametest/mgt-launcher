import SwiftUI

/// The Groups window: the groups by name on the left (the Wine's, then the user's), the selected one on the right, as
/// in the Windows PCs window. The Wine's groups are read-only (Duplicate makes one of yours); the user's are
/// edited in place and saved at once. A group never contains another group.
struct GroupsWindow: View {
    static let windowID = "groups"

    var body: some View {
        GroupsView().frame(minWidth: 680, minHeight: 440)
    }
}

/// The same view everywhere groups are shown. With `game` it is a chooser for that game (the game window's Groups…):
/// a check mark on each group the game has, and Add to / Remove from <game> (or a double-click) for the selected one.
/// It changes the game's settings as they are in the window; the window's Save keeps them.
struct GroupsView: View {
    var game: Binding<Game>?
    var done: (() -> Void)?
    @ObservedObject private var store = GroupStore.shared
    @State private var picked: String?
    @State private var newName = ""
    @State private var newValue = ""
    @State private var nameProblem: String?
    @State private var confirmDelete = false

    /// The groups shown: a game's are those of its Wine and the user's; the window shows every Wine's.
    private var groups: [VariableGroup] {
        if let game { return store.groups(for: game.wrappedValue) }
        return store.allGroups
    }
    private var selected: VariableGroup? {
        groups.first { $0.id == picked } ?? groups.first
    }
    /// A profile's group counts while it is on (Game.groupIsOn); the game's own while it has the line.
    private func has(_ group: VariableGroup) -> Bool {
        guard let game = game?.wrappedValue else { return false }
        return game.isProfileGroup(group.key) ? game.groupIsOn(group.key) : game.extraEnvironment[group.key] != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                list.frame(width: 210)
                Rectangle().fill(Theme.stroke).frame(width: 1)
                Group {
                    if let group = selected { details(group) } else { empty }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if let game {
                Rectangle().fill(Theme.stroke).frame(height: 1)
                HStack(spacing: 8) {
                    Text("For \(game.wrappedValue.name.isEmpty ? "this game" : game.wrappedValue.name)")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    Spacer()
                    if let group = selected {
                        let profile = game.wrappedValue.isProfileGroup(group.key)
                        Button(has(group) ? "\(profile ? "Turn Off for" : "Remove from") \(shortName(game.wrappedValue))"
                                          : "\(profile ? "Turn On for" : "Add to") \(shortName(game.wrappedValue))") {
                            toggle(group)
                        }
                        .buttonStyle(QuietButtonStyle())
                    }
                    Button("Done") { done?() }
                        .buttonStyle(.borderedProminent).tint(Theme.emberDeep).keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Theme.surfaceRaised)
            }
        }
        .background(Theme.background)
        .onChange(of: picked) { _, _ in nameProblem = nil; newName = ""; newValue = "" }
        .alert("Delete “\(selected?.title ?? "")”?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                if let id = selected?.id { store.deleteUser(id) }
                picked = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Games that have it keep its variables as their own single variables. No game files change.")
        }
    }

    private func shortName(_ game: Game) -> String {
        let name = game.name.isEmpty ? "this game" : game.name
        return name.count > 28 ? String(name.prefix(27)) + "…" : name
    }

    private func toggle(_ group: VariableGroup) {
        guard let game else { return }
        if game.wrappedValue.isProfileGroup(group.key) { game.wrappedValue.setGroupLine(group.key, has(group) ? "0" : "1") }
        else { game.wrappedValue.setGroupLine(group.key, has(group) ? nil : "1") }
    }

    // MARK: Names

    private var list: some View {
        let wine = groups.filter { !$0.user }
        let own = groups.filter(\.user)
        return VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    heading("Built in")
                        .help("The Wine's groups come with it and follow its version. Yours are kept in the MGT Launcher folder's Groups. A group turns on a named set of variables for a game with one line in its Advanced section.")
                    if wine.isEmpty { note("This Wine has no groups.") }
                    ForEach(wine) { name($0) }
                    heading("My groups").padding(.top, 12)
                    if own.isEmpty { note("None yet: + makes one, and a game's Save as Group… makes one from its variables.") }
                    ForEach(own) { name($0) }
                }
                .padding(.horizontal, 10).padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 4) {
                Button(action: addGroup) {
                    Image(systemName: "plus").frame(width: 26, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("New group").accessibilityLabel("New group")
                Menu {
                    Button("Duplicate") { if let group = selected { duplicate(group) } }.disabled(selected == nil)
                    Divider()
                    Button("Delete…", role: .destructive) { confirmDelete = true }.disabled(selected?.user != true)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 26, height: 24).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("Duplicate or delete").accessibilityLabel("More group actions")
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

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 8).padding(.vertical, 4).fixedSize(horizontal: false, vertical: true)
    }

    private func name(_ group: VariableGroup) -> some View {
        let isSelected = group.id == selected?.id
        return Button { picked = group.id } label: {
            HStack(spacing: 8) {
                Text(group.title).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if has(group) {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                        .accessibilityLabel("Used by this game")
                }
            }
            .foregroundStyle(isSelected ? Color.white : Theme.text)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isSelected ? Theme.emberDeep : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded { if game != nil { toggle(group) } })
        .help(group.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var empty: some View {
        Text("No groups yet.").font(.system(size: 12)).foregroundStyle(Theme.textSecondary).padding(16)
    }

    // MARK: The selected group

    private func details(_ group: VariableGroup) -> some View {
        let users = store.gamesUsing(group.id)
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    if group.user {
                        TextField("Name", text: Binding(get: { group.title }, set: { text in
                            guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                            var changed = group
                            changed.title = text
                            store.saveUser(changed)
                        }))
                        .textFieldStyle(.mgt).frame(maxWidth: 320)
                    } else {
                        Text(group.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                        Image(systemName: "lock.fill").font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                            .help("Duplicate to edit").accessibilityLabel("Locked. Duplicate to edit.")
                    }
                    Spacer(minLength: 8)
                    Text(group.user ? "yours" : "the Wine's · v\(group.version)")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize()
                }
                .frame(minHeight: 20)
                if group.user {
                    TextField("", text: Binding(get: { group.description }, set: { text in
                        var changed = group
                        changed.description = text
                        store.saveUser(changed)
                    }), prompt: Text("What it is for"))
                    .textFieldStyle(.mgt)
                } else if !group.description.isEmpty {
                    Text(group.description).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(usedBy(users, editable: group.user))
                    .font(.system(size: 11))
                    .foregroundStyle(group.user && !users.isEmpty ? Theme.warning : Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                variablesCard(group)
            }
            .padding(16)
        }
    }

    private func usedBy(_ users: [Game], editable: Bool) -> String {
        guard !users.isEmpty else { return "No game uses it yet." }
        let names = users.map(\.name).sorted()
        let list = names.count > 4 ? names.prefix(4).joined(separator: ", ") + " and \(names.count - 4) more" : names.joined(separator: ", ")
        let count = users.count == 1 ? "1 game" : "\(users.count) games"
        return "Used by \(count): \(list)." + (editable ? " A change here changes \(users.count == 1 ? "it" : "them") too." : "")
    }

    private func variablesCard(_ group: VariableGroup) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("Variables")
            if group.variables.isEmpty { cardNote("No variables yet.") }
            ForEach(group.variables.keys.sorted(), id: \.self) { name in
                HStack(spacing: 8) {
                    Text(name).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                        .frame(width: 220, alignment: .leading).lineLimit(1).truncationMode(.middle).help(name)
                        .textSelection(.enabled)
                    if group.user {
                        TextField("", text: Binding(get: { group.variables[name] ?? "" }, set: { value in
                            var changed = group
                            changed.variables[name] = value
                            store.saveUser(changed)
                        }))
                        .textFieldStyle(.mgt).font(.system(size: 11, design: .monospaced))
                        Button {
                            var changed = group
                            changed.variables.removeValue(forKey: name)
                            store.saveUser(changed)
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).foregroundStyle(Theme.textSecondary).accessibilityLabel("Remove \(name)")
                    } else {
                        Text(group.variables[name] ?? "").font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.text).textSelection(.enabled)
                        Spacer(minLength: 0)
                    }
                }
                .padding(.vertical, 6)
                Rectangle().fill(Theme.stroke).frame(height: 1)
            }
            if group.user {
                HStack(spacing: 6) {
                    TextField("", text: $newName, prompt: Text("NAME")).textFieldStyle(.mgt)
                        .font(.system(size: 11, design: .monospaced)).frame(width: 220)
                    Text("=").foregroundStyle(Theme.textSecondary)
                    TextField("", text: $newValue, prompt: Text("value")).textFieldStyle(.mgt)
                        .font(.system(size: 11, design: .monospaced))
                        .onSubmit { addVariable(to: group) }
                    Button("Add") { addVariable(to: group) }.buttonStyle(QuietButtonStyle())
                }
                .padding(.vertical, 8)
                if let nameProblem { Hint(nameProblem, warning: true).padding(.bottom, 6) }
            }
            if !group.levels.isEmpty {
                sectionTitle("Levels").padding(.top, 6)
                ForEach(group.levels.keys.sorted(), id: \.self) { level in
                    HStack(alignment: .top, spacing: 8) {
                        Text("Level \(level)").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                            .frame(width: 220, alignment: .leading)
                        Text((group.levels[level] ?? [:]).map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " "))
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    .padding(.vertical, 6)
                }
            }
            Rectangle().fill(Theme.stroke).frame(height: 1).padding(.top, 4)
            Text("In a game's variables: \(group.key)=1").font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                .padding(.vertical, 9)
        }
        .padding(.horizontal, 14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.stroke))
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            .padding(.top, 10).padding(.bottom, 2)
    }

    private func cardNote(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).padding(.vertical, 6)
    }

    // MARK: Changes

    private func addGroup() {
        let title = uniqueTitle("New group")
        let group = VariableGroup(id: store.newID(for: title), title: title, description: "", variables: [:], levels: [:],
                                  version: 1, user: true)
        store.saveUser(group)
        picked = group.id
    }

    private func duplicate(_ group: VariableGroup) {
        let title = uniqueTitle(group.title + " copy")
        var copy = group
        copy.id = store.newID(for: title)
        copy.title = title
        copy.user = true
        copy.version = 1
        store.saveUser(copy)
        picked = copy.id
    }

    private func uniqueTitle(_ base: String) -> String {
        let taken = Set(store.allGroups.map(\.title))
        var title = base, number = 2
        while taken.contains(title) { title = "\(base) \(number)"; number += 1 }
        return title
    }

    private func addVariable(to group: VariableGroup) {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        if name.hasPrefix(GroupStore.prefix) {
            nameProblem = "A group can't contain another group; add both to the game instead."
            return
        }
        guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else {
            nameProblem = "A variable's name takes letters, digits and _, and doesn't start with a digit."
            return
        }
        var changed = group
        changed.variables[name] = newValue
        store.saveUser(changed)
        newName = ""
        newValue = ""
        nameProblem = nil
    }
}
