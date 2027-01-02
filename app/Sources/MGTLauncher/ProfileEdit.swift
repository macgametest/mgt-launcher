import Foundation

/// What the Save as Profile window holds, apart from the window: read from a profile's record and a game, and written into the
/// record again (`record`). Only what was changed is written; every other field stays as it is, also those the app doesn't read.
@MainActor
struct ProfileEdit {
    /// One graphics choice: offered in the profile or only with a result. `id` is the profile's word for it (DefaultDriverRule).
    struct Driver: Identifiable, Equatable {
        let id: String
        var offered: Bool
        var status: ProfileStatus
        var note: String
    }

    /// One variable or group, of the profile or of the game.
    struct Line: Identifiable, Equatable {
        let id: Int
        /// Its place in the profile's list; nil: only the game has it.
        var index: Int?
        var name: String
        var value: String
        var included: Bool
        /// For one graphics choice only, in the record's word (whenDriver); nil: for all.
        var driver: String?
        /// "the profile has 2", "from your group X", "off in this game".
        var remark: String?
    }

    /// A setting of the game beside the profile's.
    struct Setting: Identifiable, Equatable {
        enum Kind: String { case display, arguments, pc, translator, memory }
        let kind: Kind
        var title: String
        var now: String
        var before: String
        var taken = true
        var id: String { kind.rawValue }
        var differs: Bool { now != before }
    }

    struct Broken: Equatable {
        var on = false
        var reason = ""
        /// Store's name; empty: every copy.
        var store = ""
    }

    static let statuses: [ProfileStatus] = [.untested, .works, .tested, .testedKnownIssues]
    static let most = 3

    let base: [String: Any]
    let game: Game
    let isNew: Bool
    /// The graphics the game uses now; nil when a profile can't name them (a driver from the Drivers folder).
    let using: String?
    var name: String
    var drivers: [Driver]
    var recommended: String
    var lines: [Line]
    var settings: [Setting]
    var shortNote: String
    var note: String
    var broken: Broken
    /// How the game is found: its program, folder, store number and project go in.
    var addsPlace: Bool
    /// What that would add, in words; empty: the profile has it all.
    let place: String
    var onlyThisGame: Bool
    var needsThisBuild = false

    private let first: (drivers: [Driver], recommended: String, broken: Broken, onlyThisGame: Bool)
    private let placed: [String: Any]

    /// `project`: GameFolderLook.projectName. `groups`: the groups the game can use. `driver`: the game's, unless a test says it.
    init(base: [String: Any], game: Game, isNew: Bool, project: String? = nil, groups: [VariableGroup] = [], driver: String? = nil) {
        (self.base, self.game, self.isNew) = (base, game, isNew)
        let usual = base["defaultDriver"] as? String ?? ""
        let choice = driver ?? game.resolvedDriver.profileRuleName
        // Wine Direct3D is a profile's graphics only as WineMetalGL.
        using = Self.record(usual) == choice ? usual : choice == DriverChoice.wineD3D.rawValue ? DefaultDriverRule.wineMetalGL.rawValue
            : DefaultDriverRule(rawValue: choice)?.rawValue
        name = base["name"] as? String ?? game.name
        note = base["note"] as? String ?? ""
        shortNote = base["shortNote"] as? String ?? ""

        // Graphics: the recommended one, the other options, those with a result, and the one in use.
        let options = (base["options"] as? [[String: Any]] ?? []).compactMap { $0["driver"] as? String }
        let results = base["testedResults"] as? [[String: Any]] ?? []
        let offered = (usual.isEmpty ? [] : [usual]) + options
        var ids: [String] = []
        for id in offered + results.compactMap({ ($0["backend"] as? String).flatMap { backend in
            offered.first { Self.record($0) == Self.record(backend) } ?? (backend == DriverChoice.wineD3D.rawValue ? DefaultDriverRule.wineMetalGL.rawValue : backend) } })
            + (using.map { [$0] } ?? []) where !ids.contains(id) { ids.append(id) }
        let usualStatus = (base["status"] as? String).flatMap(ProfileStatus.init(rawValue:))
        drivers = ids.map { id in
            let line = Self.line(results, with: id, store: game.source.store).map { results[$0] }
            let status = (line?["result"] as? String).flatMap { result in Self.statuses.first { $0.label == result } }
                ?? (id == usual ? usualStatus.flatMap { Self.statuses.contains($0) ? $0 : nil } : nil) ?? .untested
            return Driver(id: id, offered: offered.contains(id), status: status, note: line?["note"] as? String ?? "")
        }
        let best = usual.isEmpty ? using ?? "" : usual
        recommended = best
        if usual.isEmpty, let index = ids.firstIndex(of: best) { drivers[index].offered = true }

        // The game's settings for the graphics in use.
        let today = Self.values(using ?? usual, in: base)
        var settings: [Setting] = []
        func text(_ value: Any?) -> String { (value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "none" }
        if game.startsThrough == nil {
            settings.append(Setting(kind: .display, title: "Display", now: game.displayMode.rawValue, before: base["displayMode"] as? String ?? "none"))
            settings.append(Setting(kind: .arguments, title: "Arguments", now: text(game.launchArguments), before: text(today["launchArguments"])))
        }
        settings.append(Setting(kind: .pc, title: "PC and DLSS", now: Self.pcText(Self.pcValues(game)), before: Self.pcText(today)))
        if let translator = game.translator {
            settings.append(Setting(kind: .translator, title: "Translator", now: Self.translatorText(translator), before: Self.translatorText(today["translator"] as? String)))
        }
        settings.append(Setting(kind: .memory, title: "Allow 4 GB", now: game.largeAddressAware ? "on" : "off",
                                before: base["largeAddressAware"] as? Bool == true ? "on" : "off"))
        self.settings = settings

        lines = Self.lines(base["environment"] as? [[String: Any]] ?? [], game: game, driver: choice, groups: groups)

        let mark = base["broken"] as? [String: Any]
        broken = Broken(on: mark != nil, reason: mark?["reason"] as? String ?? "", store: mark?["store"] as? String ?? "")
        let exe = game.exeURL?.lastPathComponent.lowercased()
        onlyThisGame = (base["clearPrograms"] as? [String] ?? []).contains { $0.lowercased() == exe }

        var placed = base
        ProfileDrafts.addPlace(of: game, to: &placed)
        ProfileDrafts.addStore(of: game, project: project, to: &placed)
        self.placed = placed
        place = Self.same(placed, base) && !isNew ? "" : Self.placeText(placed, base: isNew ? [:] : base)
        addsPlace = isNew
        first = (drivers, recommended, broken, onlyThisGame)
    }

    // MARK: Words

    /// A profile's word for graphics as its results and variables name them (DriverChoice, profileRuleName).
    static func record(_ id: String) -> String {
        switch DefaultDriverRule(rawValue: id) {
        case .wineMetalGL: return DriverChoice.wineD3D.rawValue
        case .kosmicKrispIfAvailable: return DefaultDriverRule.kosmicKrisp.rawValue
        case .moltenVK: return DefaultDriverRule.kiln.rawValue
        default: return id
        }
    }

    /// The result with these graphics: the one of this store's copy when there is one, else the first.
    private static func line(_ results: [[String: Any]], with id: String, store: Store?) -> Int? {
        let found = results.indices.filter { (results[$0]["backend"] as? String).map(record) == record(id) }
        return found.first { store != nil && results[$0]["store"] as? String == store?.rawValue } ?? found.first
    }

    static func title(_ id: String) -> String {
        if id == DefaultDriverRule.wineMetalGL.rawValue { return DriverText.openGLMetal }
        return DriverStore.shared.title(for: DriverChoice(rawValue: record(id)))
    }

    private static func pcValues(_ game: Game) -> [String: Any] {
        var values: [String: Any] = [:]
        (values["windowsPC"], values["windowsVersion"], values["machineName"]) = (game.windowsPC, game.windowsVersion, game.machineName)
        if game.nvidiaDLSS { values["nvidiaDLSS"] = true }
        return values
    }

    private static func pcText(_ values: [String: Any]) -> String {
        let pc = (values["windowsPC"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return ([pc.map { WindowsPCStore.shared.pc($0)?.name ?? $0 } ?? "Default", values["windowsVersion"] as? String, values["machineName"] as? String]
            .compactMap { $0 }.filter { !$0.isEmpty } + (values["nvidiaDLSS"] as? Bool == true ? ["DLSS"] : [])).joined(separator: ", ")
    }

    private static func translatorText(_ id: String?) -> String {
        id.flatMap { $0.isEmpty ? nil : $0 }.map { $0 == Translator.fex ? Translator.fexTitle : Translator.crossArchitectureTitle } ?? "Automatic"
    }

    /// "MGT Fast FEX, without X, Y=2": a group's line in plain words; nil for a variable.
    static func groupText(_ line: Line, _ groups: [VariableGroup]) -> String? {
        guard line.name.hasPrefix(GroupStore.prefix) else { return nil }
        let id = String(line.name.dropFirst(GroupStore.prefix.count)), value = GroupLine(line.value)
        let title = groups.first { $0.id == id }?.title ?? id
        guard value.isOn else { return "Group “\(title)”, off" }
        return (["Group “\(title)”" + (value.level == "1" ? "" : ", level \(value.level)")] + (value.leftOut.isEmpty ? [] : ["without " + value.leftOut.joined(separator: ", ")])
                + value.changed.map { String($0.dropFirst()) }).joined(separator: ", ")
    }

    /// Why a profile with this line can't come from outside the app; nil when it can.
    static func onlyWithTheApp(_ line: Line, _ rules: ProfileRules?) -> Bool {
        rules?.problem(["environment": [["name": line.name, "value": line.value]]]) != nil
    }

    /// For a new profile on D3DMetal: what is not as modern DirectX 12 games run (D3DMetal, CrossArchitecture, DLSS, High-end NVIDIA).
    var unlikeTheStandard: [String] {
        guard isNew, recommended == DefaultDriverRule.d3dMetal.rawValue, using == recommended else { return [] }
        var out: [String] = []
        if Translator.isAvailable, !Translator.isCrossArchitecture(game) { out.append("FEX instead of CrossArchitecture") }
        if !game.nvidiaDLSS { out.append("no DLSS") }
        if let pc = game.windowsPC, pc != "high-end-nvidia" { out.append("PC \(WindowsPCStore.shared.pc(pc)?.name ?? pc)") }
        return out
    }

    /// Offered graphics that have no settings in the profile yet and start with those of the graphics in use.
    var startingWithTheSame: [Driver] {
        let known = first.drivers.filter(\.offered).map(\.id)
        return drivers.filter { $0.offered && $0.id != using && !known.contains($0.id) }
    }

    /// The graphics in use are not ticked: the game's settings for them go nowhere.
    var leavesSettingsOut: Bool { using.map { id in !drivers.contains { $0.id == id && $0.offered } } ?? true }

    /// Why it can't be saved as it is.
    var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "The profile needs a name." }
        guard DefaultDriverRule(rawValue: recommended) != nil, drivers.contains(where: { $0.id == recommended && $0.offered }) else {
            return "One of the ticked graphics must be the recommended one."
        }
        if drivers.filter(\.offered).count > Self.most { return "A profile offers \(Self.most) graphics at most." }
        if broken.on, broken.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Say in one sentence why the game no longer works." }
        if let line = lines.first(where: { $0.included && ($0.name.isEmpty || $0.name.contains("=") || $0.name.contains(" ")) }) {
            return "“\(line.name)” is not a variable's name."
        }
        return nil
    }

    // MARK: Changes in the window

    mutating func add(driver id: String) {
        guard !drivers.contains(where: { $0.id == id }) else { return }
        drivers.append(Driver(id: id, offered: true, status: .untested, note: ""))
    }

    mutating func recommend(_ id: String) {
        recommended = id
        if let index = drivers.firstIndex(where: { $0.id == id }) { drivers[index].offered = true }
    }

    mutating func addLine() {
        lines.append(Line(id: (lines.map(\.id).max() ?? 0) + 1, index: nil, name: "", value: "", included: true, driver: nil))
    }

    // MARK: The record

    /// The profile's record with what the window holds.
    func record(day: String = ProfileDay.today, mac: String = WineSetupArchive.macDescription()) -> [String: Any] {
        var profile = base
        if isNew || addsPlace { profile = placed }
        if isNew || name != base["name"] as? String { profile["name"] = name.trimmingCharacters(in: .whitespaces) }
        takeSettings(&profile)
        takeDrivers(&profile, day: day, mac: mac)
        takeLines(&profile)
        if note != base["note"] as? String ?? "" { profile["note"] = note.trimmingCharacters(in: .whitespacesAndNewlines) }
        if shortNote != base["shortNote"] as? String ?? "" {
            let short = shortNote.trimmingCharacters(in: .whitespacesAndNewlines)
            profile["shortNote"] = short.isEmpty ? nil : short
        }
        if onlyThisGame != first.onlyThisGame, let exe = game.exeURL?.lastPathComponent {
            var clear = (profile["clearPrograms"] as? [String] ?? []).filter { $0.lowercased() != exe.lowercased() }
            if onlyThisGame { clear.append(exe) }
            profile["clearPrograms"] = clear.isEmpty ? nil : clear
        }
        if needsThisBuild, let build = Int(AppUpdate.build) { profile["minBuild"] = build }
        if broken != first.broken {
            if broken.on {
                var mark = base["broken"] as? [String: Any] ?? [:]
                mark["reason"] = broken.reason.trimmingCharacters(in: .whitespacesAndNewlines)
                mark["since"] = mark["since"] ?? day
                mark["store"] = broken.store.isEmpty ? nil : broken.store
                mark["app"] = mark["app"] ?? "\(mac), build \(AppUpdate.build)"
                if mark["gameVersion"] == nil, let version = GameInstaller.installedVersion(of: game) { mark["gameVersion"] = version }
                profile["broken"] = mark
            } else {
                profile["broken"] = nil
            }
        }
        if !Self.same(profile, base) || isNew { profile["updated"] = day }
        return profile
    }

    private func taken(_ kind: Setting.Kind) -> Bool { settings.contains { $0.kind == kind && $0.taken && ($0.differs || isNew) } }

    private func takeSettings(_ profile: inout [String: Any]) {
        if taken(.display) { profile["displayMode"] = game.displayMode.rawValue }
        if taken(.memory) { profile["largeAddressAware"] = game.largeAddressAware ? true : nil }
    }

    /// What graphics have in a record: their option's values over the profile's. Nothing is left out as "" or false.
    private static func values(_ id: String, in profile: [String: Any]) -> [String: Any] {
        let own = (profile["options"] as? [[String: Any]])?.first { $0["driver"] as? String == id } ?? [:]
        var values: [String: Any] = [:]
        for field in ProfileDrafts.optionFields { values[field] = own[field] ?? profile[field] }
        return values.filter { ($0.value as? String) != "" && ($0.value as? Bool) != false }
    }

    private func takeDrivers(_ profile: inout [String: Any], day: String, mac: String) {
        // The values of the graphics in use, with what is taken from the game.
        let source = using ?? recommended
        let today = Self.values(source, in: base)
        var wanted = today
        if taken(.arguments) { wanted["launchArguments"] = game.launchArguments.isEmpty ? nil : game.launchArguments }
        if taken(.translator) { wanted["translator"] = game.translator }
        if taken(.pc) {
            for field in ["windowsPC", "windowsVersion", "machineName", "nvidiaDLSS"] { wanted[field] = nil }
            wanted.merge(Self.pcValues(game)) { $1 }
        }
        let changed = !Self.same(wanted, today)
        let known = Set(first.drivers.filter(\.offered).map(\.id)).intersection(isNew ? [] : Set(first.drivers.map(\.id)))
        func values(_ id: String) -> [String: Any] { id == source || !known.contains(id) ? wanted : Self.values(id, in: base) }

        if recommended != base["defaultDriver"] as? String {
            ProfileDrafts.put(values(recommended), driver: recommended, asDefault: true, in: &profile)
        } else if recommended == source, changed || isNew {
            ProfileDrafts.put(wanted, driver: recommended, asDefault: true, in: &profile)
        }
        for driver in drivers where driver.offered && driver.id != recommended && (!known.contains(driver.id) || (driver.id == source && changed)) {
            ProfileDrafts.put(values(driver.id), driver: driver.id, asDefault: false, in: &profile)
        }
        // One that is not ticked any more.
        let gone = Set(drivers.filter { !$0.offered }.map(\.id))
        if var options = profile["options"] as? [[String: Any]], options.contains(where: { gone.contains($0["driver"] as? String ?? "") }) {
            options.removeAll { gone.contains($0["driver"] as? String ?? "") }
            let alone = options.count == 1 && Set(options[0].keys).isSubset(of: ["id", "driver"])
            profile["options"] = options.isEmpty || alone ? nil : options
        }

        // The results: a line is written again only when it was changed.
        var results = profile["testedResults"] as? [[String: Any]] ?? []
        for driver in drivers {
            let before = first.drivers.first { $0.id == driver.id }
            guard driver.status != (before?.status ?? .untested) || driver.note != (before?.note ?? "") else { continue }
            let backend = Self.record(driver.id), note = driver.note.trimmingCharacters(in: .whitespacesAndNewlines)
            let index = Self.line(results, with: driver.id, store: game.source.store)
            var line = index.map { results[$0] } ?? ["backend": backend]
            if driver.status != (before?.status ?? .untested) || line["result"] == nil {
                line["result"] = driver.status.label
                (line["mac"], line["date"], line["store"]) = (mac, day, game.source.store?.rawValue)
            }
            line["note"] = note.isEmpty ? nil : note
            if let index { results[index] = line } else { results.append(line) }
            profile["testedResults"] = results
        }
        // The game's status follows its recommended graphics.
        if let now = drivers.first(where: { $0.id == recommended }),
           recommended != first.recommended || now.status != first.drivers.first(where: { $0.id == recommended })?.status || isNew,
           profile["status"] as? String != now.status.rawValue {
            // The day it came into the tested games.
            if now.status != .untested, profile["status"] as? String == ProfileStatus.untested.rawValue, profile["added"] == nil { profile["added"] = day }
            profile["status"] = now.status.rawValue
        }
    }

    private func takeLines(_ profile: inout [String: Any]) {
        let old = base["environment"] as? [[String: Any]] ?? []
        var new: [[String: Any]] = []
        for (index, entry) in old.enumerated() {
            guard let line = lines.first(where: { $0.index == index }) else { new.append(entry); continue }
            guard line.included else { continue }
            var entry = entry
            (entry["name"], entry["value"], entry["whenDriver"]) = (line.name, line.value, line.driver)
            new.append(entry)
        }
        for line in lines where line.index == nil && line.included {
            new.removeAll { $0["name"] as? String == line.name && $0["whenDriver"] as? String == line.driver && $0["whenStore"] == nil && $0["whenGameVersion"] == nil }
            var entry: [String: Any] = ["name": line.name, "value": line.value]
            entry["whenDriver"] = line.driver
            new.append(entry)
        }
        if !(new as NSArray).isEqual(to: old) { profile["environment"] = new.isEmpty ? nil : new }
    }

    /// The profile's variables and the game's, one line each. A variable of both has the game's value, and says the profile's.
    private static func lines(_ entries: [[String: Any]], game: Game, driver: String, groups: [VariableGroup]) -> [Line] {
        var lines: [Line] = []
        for (index, entry) in entries.enumerated() {
            guard let name = entry["name"] as? String, let value = entry["value"] as? String else { continue }
            var line = Line(id: lines.count, index: index, name: name, value: value, included: true, driver: entry["whenDriver"] as? String)
            let only = [(entry["whenStore"] as? String).flatMap(Store.init(rawValue:)).map { "only the \($0.short) copy" },
                        (entry["whenGameVersion"] as? String).map { "only game version \($0)" }].compactMap { $0 }
            if !only.isEmpty { line.remark = only.joined(separator: ", ") }
            if line.driver == nil || line.driver == driver, game.profileVariablesOff.contains(name) { line.remark = "off in this game" }
            lines.append(line)
        }
        func take(_ name: String, _ value: String, _ remark: String?) {
            // The profile's line for these graphics, else its line for all.
            let index = lines.firstIndex { $0.index != nil && $0.name == name && $0.driver == driver } ?? lines.firstIndex { $0.index != nil && $0.name == name && $0.driver == nil }
            if let index {
                guard lines[index].value != value else { return }
                lines[index].remark = "the profile has \(lines[index].value)"
                lines[index].value = value
            } else {
                lines.append(Line(id: lines.count, index: nil, name: name, value: value, included: !ProfileDrafts.looksLikeDiagnosis(name), driver: driver,
                                  remark: remark ?? (ProfileDrafts.looksLikeDiagnosis(name) ? "looks like a diagnosis switch" : "this game's own")))
            }
        }
        for name in game.extraEnvironment.keys.sorted() {
            let value = game.extraEnvironment[name] ?? ""
            // A group made on this Mac is on no other: its variables go in.
            if name.hasPrefix(GroupStore.prefix), let group = groups.first(where: { $0.key == name }), group.user {
                let line = GroupLine(value)
                guard line.isOn else { continue }
                let all = group.variables.merging(group.levels[line.level] ?? [:]) { $1 }
                for key in all.keys.sorted() where !line.leftOut.contains(key) && game.extraEnvironment[key] == nil {
                    take(key, line.value(of: key) ?? all[key] ?? "", "from your group “\(group.title)”")
                }
            } else {
                take(name, value, nil)
            }
        }
        return lines
    }

    // MARK: What changes

    struct Change: Identifiable, Equatable {
        enum Kind: String { case added = "New", changed = "Changed", removed = "Taken out" }
        var kind: Kind
        var text: String
        var id: String { kind.rawValue + text }
    }

    static func same(_ a: [String: Any], _ b: [String: Any]) -> Bool { (a as NSDictionary).isEqual(to: b) }

    private static let titles: [String: String] = [
        "name": "Name", "status": "Result", "defaultDriver": "Recommended graphics", "displayMode": "Display", "launchArguments": "Arguments",
        "translator": "Translator", "windowsPC": "PC", "windowsVersion": "Windows version", "machineName": "Machine name", "nvidiaDLSS": "DLSS",
        "largeAddressAware": "Allow 4 GB", "note": "Note", "shortNote": "Short note", "clearPrograms": "Programs only this game has",
        "exeNames": "Programs", "mainProgram": "Program", "folderNames": "Folder names", "projectNames": "Project name", "stores": "Store numbers",
        "launcherGames": "Launchers", "minBuild": "Needs build", "added": "First tested", "broken": "Broken", "demanding": "Demanding", "fix": "What it repairs", "why": "Why this translator",
    ]

    /// Every difference between two records in plain words. (The day of the change is not one.)
    static func changes(from old: [String: Any], to new: [String: Any]) -> [Change] {
        var out: [Change] = []
        func compare(_ title: String, _ before: String?, _ after: String?) {
            guard before != after else { return }
            if let before, let after { out.append(Change(kind: .changed, text: "\(title): \(before) → \(after)")) }
            else if let after { out.append(Change(kind: .added, text: after.isEmpty ? title : "\(title): \(after)")) }
            else if let before { out.append(Change(kind: .removed, text: before.isEmpty ? title : "\(title): \(before)")) }
        }
        let order = ["name", "broken", "status", "defaultDriver", "displayMode"]
        let listed: Set<String> = ["environment", "testedResults", "options", "updated", "id", "order", "checkedByDefault"]
        let keys = Set(old.keys).union(new.keys).subtracting(listed)
        for key in order.filter(keys.contains) + keys.subtracting(order).sorted() { compare(titles[key] ?? key, text(key, old[key]), text(key, new[key])) }
        // Lists, line by line.
        func each(_ key: String, _ title: ([String: Any]) -> String, _ value: ([String: Any]) -> String) {
            let before = old[key] as? [[String: Any]] ?? [], after = new[key] as? [[String: Any]] ?? []
            var names: [String] = []
            for entry in before + after where !names.contains(title(entry)) { names.append(title(entry)) }
            for name in names { compare(name, before.first { title($0) == name }.map(value), after.first { title($0) == name }.map(value)) }
        }
        each("options", { "Graphics \(Self.title($0["driver"] as? String ?? ""))" }) { option in
            let values = ProfileDrafts.optionFields.compactMap { field in text(field, option[field]).map { "\((titles[field] ?? field).lowercased()) \($0)" } }
            return values.isEmpty ? "the profile's settings" : values.joined(separator: ", ")
        }
        each("testedResults", { line in
            "Result with \(Self.title(line["backend"] as? String ?? ""))" + ((line["store"] as? String).flatMap(Store.init(rawValue:)).map { ", \($0.short) copy" } ?? "")
        }) { line in
            [line["result"], line["date"], line["mac"], line["note"]]
                .compactMap { $0 as? String }.joined(separator: ", ")
        }
        each("environment", { entry in
            "Variable \(entry["name"] as? String ?? "")" + ((entry["whenDriver"] as? String).map { ", with \(Self.title($0))" } ?? "")
                + ((entry["whenStore"] as? String).map { ", \($0) copy" } ?? "")
        }) { $0["value"] as? String ?? "" }
        return out
    }

    private static func text(_ key: String, _ value: Any?) -> String? {
        switch (key, value) {
        case (_, nil): return nil
        case ("status", let value as String): return ProfileStatus(rawValue: value)?.label ?? value
        case ("defaultDriver", let value as String): return value.isEmpty ? nil : title(value)
        case ("translator", let value as String): return value.isEmpty ? nil : translatorText(value)
        case ("windowsPC", let value as String): return value.isEmpty ? nil : WindowsPCStore.shared.pc(value)?.name ?? value
        case ("broken", let value as [String: Any]):
            let store = (value["store"] as? String).flatMap(Store.init(rawValue:))?.short
            return [value["reason"] as? String, store.map { "the \($0) copy" }, value["since"] as? String].compactMap { $0 }.joined(separator: ", ")
        case ("stores", let value as [[String: Any]]): return value.map { "\($0["store"] ?? "") \($0["id"] ?? "")" }.joined(separator: ", ")
        case (_, let value as [String]): return value.isEmpty ? nil : value.joined(separator: ", ")
        case (_, let value as NSNumber) where CFGetTypeID(value) == CFBooleanGetTypeID(): return value.boolValue ? "on" : "off"
        case (_, let value as String): return value.isEmpty ? nil : value
        case (_, let value?):
            guard JSONSerialization.isValidJSONObject([value]), let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]) else { return "\(value)" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private static func placeText(_ placed: [String: Any], base: [String: Any]) -> String {
        ["mainProgram", "exeNames", "folderNames", "projectNames", "stores"].compactMap { key in
            guard let now = text(key, placed[key]), now != text(key, base[key]) else { return nil }
            return "\((titles[key] ?? key).lowercased()) \(now)"
        }.joined(separator: "; ")
    }
}
