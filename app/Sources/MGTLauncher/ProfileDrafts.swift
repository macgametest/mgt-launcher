import AppKit
import SwiftUI

/// Save as Profile (debug builds): the game window's settings for one graphics choice, written as a profile draft to
/// Application Support/MGT Launcher/Profile Drafts/<profile id>.json. A draft is a whole profile: the last draft of
/// that profile, else the app's bundled profile file, else a new profile, with the chosen changes. The app never
/// writes its bundled profiles (they are inside the signed app); a maintainer moves a draft into the project's
/// profiles for the next build. One profile per game: each graphics choice gets its own result line
/// (testedResults) and its own variables (whenDriver), the game's status follows its default graphics.
enum ProfileDrafts {
    static var folder: URL { Paths.profileDrafts }

    static func file(_ id: String) -> URL { folder.appendingPathComponent("\(id).json") }

    /// The profile the draft is for: the game's bundled profile, else a new id made of its name.
    static func profileID(for game: Game, profile: BundledProfile?) -> String {
        if let profile { return profile.id }
        let slug = game.name.lowercased().unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-")
        return slug.isEmpty ? game.id : slug
    }

    static func read(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func draft(_ id: String) -> [String: Any]? { read(file(id)) }

    /// The bundled profile's own file, every field kept (also those the app doesn't read).
    static func bundledFile(_ id: String) -> [String: Any]? {
        let profiles = Paths.resources.appendingPathComponent("Profiles", isDirectory: true)
        return read(profiles.appendingPathComponent("\(id).json")) ?? read(profiles.appendingPathComponent("debug/\(id).json"))
    }

    /// The draft's results by graphics id (DriverChoice raw values), for the game window's Graphics drivers list.
    static func results(_ id: String) -> [String: String] {
        var out: [String: String] = [:]
        for entry in draft(id)?["testedResults"] as? [[String: Any]] ?? [] {
            if let backend = entry["backend"] as? String, let result = entry["result"] as? String { out[backend] = result }
        }
        return out
    }

    /// A new profile, from what the game's record knows (its store ids came from the store, its program is the one
    /// installed); nothing guessed.
    static func newProfile(_ game: Game, id: String) -> [String: Any] {
        var stores: [[String: Any]] = []
        if let gog = game.gogID, !gog.isEmpty { stores.append(["store": Store.gog.rawValue, "id": gog]) }
        if let epic = game.epicAppName, !epic.isEmpty { stores.append(["store": Store.epic.rawValue, "id": epic]) }
        if let amazon = game.amazonID, !amazon.isEmpty { stores.append(["store": Store.amazon.rawValue, "id": amazon]) }
        if let xbox = game.xboxID, !xbox.isEmpty { stores.append(["store": Store.xbox.rawValue, "id": xbox]) }
        let exe = game.exeURL?.lastPathComponent
        return ["id": id, "name": game.name, "order": 1000, "stores": stores, "exeNames": exe.map { [$0] } ?? [],
                "defaultDriver": "", "displayMode": game.displayMode.rawValue, "launchArguments": "", "extras": [],
                "saveHints": [], "status": ProfileStatus.untested.rawValue, "note": "", "checkedByDefault": false]
    }

    static func write(_ profile: [String: Any], id: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: profile, options: [.prettyPrinted, .sortedKeys])
        try (data + Data("\n".utf8)).write(to: file(id), options: .atomic)
    }

    /// A variable name that looks like a diagnosis switch (left on after a hunt, it should not become a profile's).
    static func looksLikeDiagnosis(_ name: String) -> Bool {
        let upper = name.uppercased()
        return ["LOG", "TRACE", "DEBUG", "DIAG", "HUD", "DUMP", "VALIDATION", "CAPTURE"].contains { upper.contains($0) }
    }
}

/// The Save as Profile sheet.
struct SaveProfileSheet: View {
    let game: Game
    let profile: BundledProfile?
    var onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss

    private struct VariableChoice: Identifiable {
        let name: String
        let value: String
        var include: Bool
        var onlyThisGraphics: Bool
        var id: String { name }
    }

    @State private var variables: [VariableChoice] = []
    @State private var removeOff: [String: Bool] = [:]
    @State private var includePC = true
    @State private var includeArguments = true
    @State private var includeDisplay = true
    @State private var includeLargeAddress = true
    @State private var makeDefault = false
    @State private var status: ProfileStatus = .untested
    @State private var resultNote = ""
    @State private var note = ""
    @State private var shortNote = ""
    @State private var problem: String?

    private var id: String { ProfileDrafts.profileID(for: game, profile: profile) }
    private var driver: DriverChoice { game.resolvedDriver }
    private var driverTitle: String { DriverStore.shared.title(for: driver) }
    /// The profile's default graphics rule for this choice; nil when it can't be one.
    private var rule: DefaultDriverRule? { DefaultDriverRule(rawValue: driver.rawValue) }
    /// The draft's current state, or the bundled profile's file, or a new profile.
    private var base: [String: Any] {
        ProfileDrafts.draft(id) ?? ProfileDrafts.bundledFile(id) ?? ProfileDrafts.newProfile(game, id: id)
    }
    private var isNew: Bool { ProfileDrafts.draft(id) == nil && ProfileDrafts.bundledFile(id) == nil }
    private var baseDefault: String { base["defaultDriver"] as? String ?? "" }
    private var isDefaultGraphics: Bool { makeDefault || baseDefault == driver.rawValue }

    private static let statuses: [ProfileStatus] = [.untested, .works, .tested, .testedKnownIssues]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "square.and.arrow.down").foregroundStyle(Theme.ember)
                Text("Save as Profile: \(game.name) · \(driverTitle)").font(.headline).foregroundStyle(Theme.text)
            }
            Text("Writes a draft to Profile Drafts/\(id).json\(isNew ? " (a new profile)" : ""). The next build takes it into the app; this game keeps its own settings meanwhile.")
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    section("What goes in (this game now / the profile today)")
                    row($includeDisplay, "Display", game.displayMode.rawValue, base["displayMode"] as? String)
                    row($includeArguments, "Arguments", game.launchArguments.isEmpty ? "none" : game.launchArguments,
                        (base["launchArguments"] as? String).map { $0.isEmpty ? "none" : $0 })
                    row($includePC, "Windows PC", pcText(game.windowsPC, game.windowsVersion, game.machineName),
                        pcText(base["windowsPC"] as? String, base["windowsVersion"] as? String, base["machineName"] as? String))
                    row($includeLargeAddress, "Allow 4 GB", game.largeAddressAware ? "on" : "off",
                        (base["largeAddressAware"] as? Bool).map { $0 ? "on" : "off" } ?? "off")
                    variablesBlock
                    Toggle(isOn: $makeDefault) {
                        Text(baseDefault == driver.rawValue ? "\(driverTitle) is the default graphics already"
                             : "Make \(driverTitle) the default graphics (now: \(baseDefault.isEmpty ? "none" : baseDefault))")
                    }
                    .toggleStyle(.checkbox).foregroundStyle(Theme.text)
                    .disabled(rule == nil || baseDefault == driver.rawValue)
                    if rule == nil {
                        Text("\(driverTitle) can't be a profile's default graphics.").font(.system(size: 11)).foregroundStyle(Theme.warning)
                    }
                    notSavedBlock
                    section("Result with \(driverTitle)")
                    Picker("Status", selection: $status) {
                        ForEach(Self.statuses, id: \.self) { Text($0.label).tag($0) }
                    }
                    .frame(maxWidth: 320)
                    Text("Tested on: \(WineSetupArchive.macDescription()), \(Self.today)")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    field("Note for \(driverTitle)", text: $resultNote, placeholder: "What works, what doesn't, with this graphics")
                    if isDefaultGraphics {
                        Text("This is the default graphics: the status above becomes the game's status.")
                            .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    }
                    section("The profile's notes")
                    field("Short note (under the cover)", text: $shortNote, placeholder: "Direct3D 12. The game is shown a GTX 1060.")
                    Text("Note").font(.system(size: 12)).foregroundStyle(Theme.text)
                    TextEditor(text: $note).font(.system(size: 12)).frame(height: 70)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.stroke))
                }
                .padding(.trailing, 6)
            }
            if let problem {
                Text(problem).font(.system(size: 11)).foregroundStyle(Theme.warning)
            }
            HStack {
                Button("Show Drafts in Finder") {
                    try? FileManager.default.createDirectory(at: ProfileDrafts.folder, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.fileExists(atPath: ProfileDrafts.file(id).path) ? ProfileDrafts.file(id) : ProfileDrafts.folder])
                }
                .buttonStyle(QuietButtonStyle())
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Save Draft") { save() }.buttonStyle(EmberButtonStyle())
                    .disabled(isNew && rule == nil)
                    .help(isNew && rule == nil ? "A new profile needs a default graphics; \(driverTitle) can't be one. Choose other graphics first." : "Write the draft")
            }
        }
        .padding(20)
        .frame(width: 600, height: 640)
        .onAppear(perform: load)
    }

    // MARK: Parts

    private var variablesBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Variables and groups").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text)
            if variables.isEmpty && removeOff.isEmpty {
                Text("This game has no variables of its own.").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
            ForEach($variables) { $variable in
                HStack(spacing: 8) {
                    Toggle(isOn: $variable.include) {
                        Text("\(variable.name)=\(variable.value)").font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    }
                    .toggleStyle(.checkbox).foregroundStyle(Theme.text)
                    Spacer(minLength: 4)
                    Toggle("only with \(driverTitle)", isOn: $variable.onlyThisGraphics)
                        .toggleStyle(.checkbox).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                        .disabled(!variable.include).fixedSize()
                }
                .help(ProfileDrafts.looksLikeDiagnosis(variable.name) ? "Looks like a diagnosis switch: off by default" : "")
            }
            ForEach(removeOff.keys.sorted(), id: \.self) { name in
                Toggle("Take \(name) out of the profile (off in this game)", isOn: Binding(
                    get: { removeOff[name] ?? false }, set: { removeOff[name] = $0 }))
                    .toggleStyle(.checkbox).font(.system(size: 11)).foregroundStyle(Theme.text)
            }
        }
    }

    /// Settings of this game a profile has no field for yet: said, never dropped silently.
    @ViewBuilder private var notSavedBlock: some View {
        let items = notSaved
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Not saved (profiles have no field for these yet): " + items.joined(separator: ", "))
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var notSaved: [String] {
        var items: [String] = []
        if game.msyncOff { items.append("Fast Sync off") }
        if game.nvidiaDLSS { items.append("DLSS on") }
        if let chosen = game.translator {
            items.append("translator \(chosen == Translator.fex ? Translator.fexTitle : Translator.crossArchitectureTitle)")
        }
        if !game.dllOverrides.isEmpty { items.append("DLL overrides (\(game.dllOverrides))") }
        if !game.windowsPCCustom.isEmpty || !game.dlssPCCustom.isEmpty { items.append("this game's own PC values") }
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

    private func section(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary).padding(.top, 4)
    }

    private func row(_ include: Binding<Bool>, _ title: String, _ now: String, _ before: String?) -> some View {
        Toggle(isOn: include) {
            HStack(spacing: 6) {
                Text(title).frame(width: 90, alignment: .leading)
                Text(now).lineLimit(1).truncationMode(.middle)
                Text("/ \(before ?? "none")").foregroundStyle(Theme.textSecondary).lineLimit(1)
                if now == (before ?? "none") { Text("(same)").foregroundStyle(Theme.textSecondary) }
            }
            .font(.system(size: 12))
        }
        .toggleStyle(.checkbox).foregroundStyle(Theme.text)
    }

    private func field(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.text)
            TextField(placeholder, text: text).textFieldStyle(.mgt).font(.system(size: 12))
        }
    }

    private func pcText(_ pc: String?, _ version: String?, _ machine: String?) -> String {
        [pc ?? "default", version, machine].compactMap { $0 }.joined(separator: " · ")
    }

    private static var today: String {
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd"
        return format.string(from: Date())
    }

    // MARK: Load and save

    private func load() {
        let base = self.base
        note = base["note"] as? String ?? ""
        shortNote = base["shortNote"] as? String ?? ""
        let line = (base["testedResults"] as? [[String: Any]] ?? []).first { $0["backend"] as? String == driver.rawValue }
        resultNote = line?["note"] as? String ?? ""
        if let result = line?["result"] as? String, let known = Self.statuses.first(where: { $0.label == result }) {
            status = known
        } else if base["defaultDriver"] as? String == driver.rawValue, let raw = base["status"] as? String,
                  let known = ProfileStatus(rawValue: raw), Self.statuses.contains(known) {
            status = known
        }
        variables = game.extraEnvironment.keys.sorted().map { name in
            VariableChoice(name: name, value: game.extraEnvironment[name] ?? "",
                           include: !ProfileDrafts.looksLikeDiagnosis(name), onlyThisGraphics: true)
        }
        removeOff = Dictionary(uniqueKeysWithValues: game.profileVariablesOff.map { ($0, false) })
        if isNew, rule != nil { makeDefault = true }
    }

    private func save() {
        var profile = base
        let graphics = driver.rawValue
        if includeDisplay { profile["displayMode"] = game.displayMode.rawValue }
        if includeArguments { profile["launchArguments"] = game.launchArguments }
        if includePC {
            for (key, value) in [("windowsPC", game.windowsPC), ("windowsVersion", game.windowsVersion), ("machineName", game.machineName)] {
                if let value { profile[key] = value } else { profile.removeValue(forKey: key) }
            }
        }
        if includeLargeAddress {
            if game.largeAddressAware { profile["largeAddressAware"] = true } else { profile.removeValue(forKey: "largeAddressAware") }
        }
        // Variables: a chosen one replaces the profile's entry of the same name and graphics.
        var environment = profile["environment"] as? [[String: Any]] ?? []
        for variable in variables where variable.include {
            let when: String? = variable.onlyThisGraphics ? graphics : nil
            environment.removeAll { $0["name"] as? String == variable.name && $0["whenDriver"] as? String == when }
            var entry: [String: Any] = ["name": variable.name, "value": variable.value]
            if let when { entry["whenDriver"] = when }
            environment.append(entry)
        }
        for (name, remove) in removeOff where remove {
            environment.removeAll { $0["name"] as? String == name && ($0["whenDriver"] == nil || $0["whenDriver"] as? String == graphics) }
        }
        if environment.isEmpty { profile.removeValue(forKey: "environment") } else { profile["environment"] = environment }
        // This graphics' result line, replaced; the others stay.
        var results = profile["testedResults"] as? [[String: Any]] ?? []
        results.removeAll { $0["backend"] as? String == graphics }
        var line: [String: Any] = ["backend": graphics, "result": status.label, "mac": WineSetupArchive.macDescription(),
                                   "date": Self.today]
        let trimmed = resultNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { line["note"] = trimmed }
        results.append(line)
        profile["testedResults"] = results
        if makeDefault, let rule { profile["defaultDriver"] = rule.rawValue }
        if isDefaultGraphics { profile["status"] = status.rawValue }
        profile["note"] = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = shortNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if short.isEmpty { profile.removeValue(forKey: "shortNote") } else { profile["shortNote"] = short }
        do {
            try ProfileDrafts.write(profile, id: id)
            Engine.shared.report("log \(game.name): profile draft saved for \(driverTitle) (\(status.label)) in Profile Drafts/\(id).json")
            onSaved()
            dismiss()
        } catch {
            problem = "The draft could not be written: \(error.localizedDescription)"
        }
    }
}
