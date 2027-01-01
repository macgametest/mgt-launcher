import Foundation

// What a Windows PC holds, what a game changes in it, and what a launch sends for it.
// Play, the game window's panel and the log all use this one calculation.
// Foundation only: a test compiles this file alone.

/// A graphics card a Windows PC can show to a game (resources/WindowsPCs/cards.json: ids and memory from Wine's own GPU
/// table or a profile that already uses the card; never guessed).
struct GPUCard: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    /// PCI vendor id, hex without 0x: 10de NVIDIA, 1002 AMD, 8086 Intel, 106b Apple.
    var vendor: String
    var device: String?
    var memoryMB: Int?
    /// The real card's DirectX feature level, shown as a hint only.
    var level: String?
    /// Only the vendor changes; the game keeps seeing the Mac GPU's own name (Shadow of War).
    var keepsMacName: Bool?
    var source: String?

    var isRTX: Bool { vendor.lowercased() == "10de" && name.contains("RTX") }

    var vendorName: String {
        switch vendor.lowercased() {
        case "10de": return "NVIDIA"
        case "1002": return "AMD"
        case "8086": return "Intel"
        case "106b": return "Apple"
        default: return vendor
        }
    }

    /// The name without the maker's long prefix: "RTX 4080", "RX 6800 XT", "Arc A750".
    var shortName: String {
        if keepsMacName == true { return "Mac GPU as Apple's" }
        var text = name
        for prefix in ["NVIDIA GeForce ", "AMD Radeon ", "Radeon (TM) ", "Intel(R) "] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        for mark in ["(TM)", "(R)", " Graphics"] { text = text.replacingOccurrences(of: mark, with: mark == " Graphics" ? "" : " ") }
        return text.split(separator: " ").joined(separator: " ")
    }
}

/// What a game is told about the PC's hardware. Every field left out is the default: nothing is sent for it. The
/// Windows version and computer name are the game's own (Game).
struct WindowsPC: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var name: String
    /// A card of cards.json; nil: what the graphics layer reports by itself.
    var card: String?
    /// Video memory in MB; nil: Metal's working set on this Mac. Never more than the Mac has.
    var memoryMB: Int?
    /// Kept in the file as older builds wrote it, and never used: those values were never shown to a game.
    var driverVersion: String?
    /// The driver version every place shows for this card (four numbers); nil: the card's fixed one.
    var reportedDriverVersion: String?
    /// 11_0 ... 12_2; nil: what the graphics layer really has.
    var directxLevel: String?
    /// 6_0 ... 6_8; nil: what the graphics layer really has.
    var shaderModel: String?
    /// Report the DirectX 12 features the graphics emulate (d3d12.reportEmulatedFeatures).
    var ultimateFeatures: Bool?
    /// A PC made for one game (its name).
    var forGame: String?
    /// Built-in PCs only: their place in the list.
    var order: Int?

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// One value as text; "" is the default.
    subscript(field: WindowsPCField) -> String {
        get {
            switch field {
            case .card: return card ?? ""
            case .driverVersion: return reportedDriverVersion ?? ""
            case .memory: return memoryMB.map(String.init) ?? ""
            case .directxLevel: return directxLevel ?? ""
            case .shaderModel: return shaderModel ?? ""
            case .ultimate: return ultimateFeatures == true ? "1" : ""
            }
        }
        set {
            let text = newValue.isEmpty ? nil : newValue
            switch field {
            case .card:
                // A version belongs to the card it was chosen for.
                if card != text { reportedDriverVersion = nil }
                card = text
            case .driverVersion: reportedDriverVersion = text
            case .memory: memoryMB = text.flatMap(Int.init)
            case .directxLevel: directxLevel = text
            case .shaderModel: shaderModel = text
            case .ultimate: ultimateFeatures = newValue == "1" ? true : nil
            }
        }
    }

    /// This PC with a game's own values in place of its own (Game.windowsPCCustom; "" is the default).
    func applying(_ custom: [String: String]) -> WindowsPC {
        var pc = self
        for field in WindowsPCField.allCases { if let value = custom[field.rawValue] { pc[field] = value } }
        return pc
    }

    /// The fields in which a game's own values differ from this preset.
    func customFields(_ custom: [String: String]) -> Set<WindowsPCField> {
        Set(WindowsPCField.allCases.filter { field in custom[field.rawValue].map { $0 != self[field] } ?? false })
    }

    /// A game's own values with `field` set to `value`: a value equal to the preset's is none.
    func setting(_ field: WindowsPCField, to value: String, in custom: [String: String]) -> [String: String] {
        var result = custom
        result[field.rawValue] = value == self[field] ? nil : value
        // A version belongs to the card it was chosen for.
        if field == .card { result[WindowsPCField.driverVersion.rawValue] = nil }
        return result
    }

    /// The same PC for a game, whatever its place in the list.
    func sameContent(as other: WindowsPC) -> Bool {
        var a = self, b = other
        (a.order, a.forGame, b.order, b.forGame) = (nil, nil, nil, nil)
        return a == b
    }
}

/// The values of a PC; the raw values are the keys of a game's own values in its record.
enum WindowsPCField: String, CaseIterable {
    case card, driverVersion = "reportedDriverVersion", memory = "memoryMB", directxLevel, shaderModel, ultimate = "ultimateFeatures"
}

/// A driver version as Windows writes it: four numbers up to 65535, never all of them the highest (a game stopped at
/// that one). nil for anything else.
enum WindowsDriverVersion {
    static func clean(_ text: String) -> String? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part in
            part.allSatisfy { $0.isASCII && $0.isNumber } && part.count <= 5 ? Int(part) : nil
        }
        guard parts.count == 4, numbers.count == 4, numbers.allSatisfy({ $0 <= 65535 }),
              numbers.contains(where: { $0 != 65535 }) else { return nil }
        return numbers.map(String.init).joined(separator: ".")
    }
}

/// A graphics card chosen for a game, and where. launch.py (dlss_fits, graphics_identity) decides the same way.
struct ChosenCard: Equatable {
    enum Source { case variables, pc, profile }
    var name: String
    var isRTX: Bool
    var source: Source

    /// The game's own variables, then its PC, then its profile's variables: the order their items win in. `list`: the
    /// configuration list of the game's graphics, nil when they have none.
    static func find(list: String?, pc: GPUCard?, profile: [(String, String)], own: [String: String],
                     cards: [GPUCard]) -> ChosenCard? {
        func configured(_ text: String?, _ source: Source) -> ChosenCard? {
            var vendor: String?, device: String?, name: String?
            for (key, raw) in WindowsPCLaunch.Item.entries(text ?? "") {
                let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t\""))
                guard !value.isEmpty else { continue }
                let id = value.lowercased().hasPrefix("0x") ? String(value.lowercased().dropFirst(2)) : value.lowercased()
                switch key {
                case "dxgi.customVendorId": vendor = id
                case "dxgi.customDeviceId": device = id
                case "dxgi.customDeviceDesc": name = value
                default: break
                }
            }
            guard vendor != nil || device != nil || name != nil else { return nil }
            let nvidia = (vendor ?? "10de") == "10de"
            let known = cards.first { $0.vendor.lowercased() == (vendor ?? "10de") && $0.device?.lowercased() == device && device != nil }
            let shown = known?.name ?? name
            return ChosenCard(name: shown ?? "another card", isRTX: nvidia && (shown?.contains("RTX") ?? (device == nil)),
                              source: source)
        }
        guard let list else { return pc.map { ChosenCard(name: $0.name, isRTX: $0.name.contains("RTX"), source: .pc) } }
        let ownText = own[list].flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        if let card = configured(ownText, .variables) { return card }
        if let pc { return ChosenCard(name: pc.name, isRTX: pc.name.contains("RTX"), source: .pc) }
        return ownText == nil ? configured(profile.last { $0.0 == list }?.1, .profile) : nil
    }
}

/// Preset names, short enough for the list they are chosen from.
enum WindowsPCName {
    static let limit = 16

    static func clean(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit)).trimmingCharacters(in: .whitespaces)
    }

    /// Why `text` cannot be a preset's name beside `taken`; nil when it can.
    static func problem(_ text: String, taken: [String]) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Enter a name." }
        if name.count > limit { return "Use up to \(limit) characters." }
        if taken.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { return "This name is already used." }
        return nil
    }

    /// `wanted`, or with a number after it when it is taken; never longer than the limit.
    static func unique(_ wanted: String, taken: [String]) -> String {
        let base = clean(wanted).isEmpty ? "Custom PC" : clean(wanted)
        var name = base, number = 2
        while problem(name, taken: taken) != nil {
            let end = " \(number)"
            name = base.prefix(limit - end.count).trimmingCharacters(in: .whitespaces) + end
            number += 1
        }
        return name
    }
}

/// The graphics a launch uses, as far as a PC's values reach them.
/// `metal`: Mullion; `dxmt`: MGT DXMT.
enum WindowsPCGraphics { case metal, dxmt, dxvk, other }

/// The DirectX version of the game, as read from its .exe; a starter's is not known.
enum WindowsPCAPI { case d3d11, d3d12, unknown }

/// What one launch sends for a Windows PC, and what it cannot send.
struct WindowsPCLaunch {
    struct Item: Equatable {
        var field: WindowsPCField
        /// The configuration list (DXMT_CONFIG, MULLION_CONFIG, DXVK_CONFIG) it is an item of; nil: a variable of its own.
        var list: String?
        var name: String
        var value: String
        /// The only DirectX version it is for; nil: any.
        var api: WindowsPCAPI?
    }

    enum Problem: Equatable {
        case unused, d3d12Only, level11, level12, maybe
        /// A store launcher's game whose own settings do not reach it.
        case launcher
        /// The game's own variable of this name says something else.
        case replaced(String)

        /// Plain words, no layer names.
        var text: String {
            switch self {
            case .unused: return "Not used with these graphics"
            case .d3d12Only: return "Only for DirectX 12 games"
            case .level11: return "Up to 12.1 in DirectX 11"
            case .level12: return "Up to 12.1 with these graphics"
            case .maybe: return "May not be used by this game"
            case .launcher: return "The launcher's settings are used"
            case .replaced(let name): return "Replaced by \(name)"
            }
        }
    }

    var items: [Item] = []
    /// The values that are set but not used as set, each with the reason.
    var problems: [WindowsPCField: Problem] = [:]
    /// The game may be told of features the graphics lack: a level or shader model is set where it is also sent.
    var mayRaise = false

    /// `own`: the game's own variables, which win only for the values they name.
    /// `identity`: these graphics and this Wine show one card everywhere (launch.py, graphics_identity).
    static func make(_ pc: WindowsPC, card: GPUCard?, graphics: WindowsPCGraphics, api: WindowsPCAPI,
                     own: [String: String], identity: Bool = false, showsMacGPU: Bool = false) -> WindowsPCLaunch {
        var result = WindowsPCLaunch()
        let list: String? = switch graphics {
        case .metal: "MULLION_CONFIG"
        case .dxmt: "DXMT_CONFIG"
        case .dxvk: "DXVK_CONFIG"
        case .other: nil
        }
        func add(_ field: WindowsPCField, _ name: String, _ value: String, list: String? = nil, api: WindowsPCAPI? = nil) {
            result.items.append(Item(field: field, list: list, name: name, value: value, api: api))
        }

        // DLSS is not part of a PC: a PC's card wins over the RTX 4080 DLSS names (launch.py joins the game's
        // list after DLSS's), and one that is not an RTX card keeps DLSS off.
        if let card {
            if let list {
                add(.card, "dxgi.customVendorId", card.vendor, list: list)
                if card.keepsMacName != true {
                    if let device = card.device { add(.card, "dxgi.customDeviceId", device, list: list) }
                    add(.card, "dxgi.customDeviceDesc", "\"\(card.name)\"", list: list)
                }
            } else if !identity || (card.keepsMacName == true && !showsMacGPU) { result.problems[.card] = .unused }
            // For every other place, and for graphics without a list; the Mac's GPU too, or they would show the default
            // card. launch.py takes it out again; D3DMetal shows the Mac's GPU from it (showsMacGPU).
            if identity { add(.card, "MGT_PC_CARD", card.id) }
        }
        if let version = pc.reportedDriverVersion {
            if identity, card?.keepsMacName != true { add(.driverVersion, "MGT_PC_DRIVER_VERSION", version) }
            else { result.problems[.driverVersion] = .unused }
        }
        if let memory = pc.memoryMB {
            if let list { add(.memory, graphics == .dxmt ? "dxgi.videoMemoryMB" : "dxgi.maxDeviceMemory", String(memory), list: list) } else { result.problems[.memory] = .unused }
        }
        if let level = pc.directxLevel {
            // Direct3D 11 knows levels up to 12_1.
            if let list { add(.directxLevel, "d3d11.maxFeatureLevel", level == "12_2" ? "12_1" : level, list: list, api: .d3d11) }
            // MGT DXMT tells a DirectX 12 game a lower level too; 12_1 is the most it has. Only for a game known to be one: a
            // launcher's PC (Ubisoft's 12_0) says nothing to its games.
            if graphics == .dxmt, api == .d3d12, level != "12_2" { add(.directxLevel, "d3d12.maxFeatureLevel", level, list: list, api: .d3d12) }
            switch (graphics, api) {
            case (.dxmt, .d3d12): if level == "12_2" { result.problems[.directxLevel] = .level12 }
            case (.other, _), (.metal, .d3d12), (.dxvk, .d3d12): result.problems[.directxLevel] = .unused
            case (.metal, .unknown), (.dxmt, .unknown): result.problems[.directxLevel] = .maybe
            case (_, .d3d11), (.dxvk, .unknown): if level == "12_2" { result.problems[.directxLevel] = .level11 }
            }
        }
        if let model = pc.shaderModel {
            if graphics == .dxmt {
                if api != .d3d11 { add(.shaderModel, "d3d12.shaderModel", model.replacingOccurrences(of: "_", with: "."), list: list, api: .d3d12) }
                if api != .d3d12 { result.problems[.shaderModel] = api == .d3d11 ? .d3d12Only : .maybe }
            } else { result.problems[.shaderModel] = .unused }
        }
        if pc.ultimateFeatures == true {
            switch graphics {
            case .metal:
                add(.ultimate, "d3d12.reportEmulatedFeatures", "True", list: list, api: .d3d12)
                if api != .d3d12 { result.problems[.ultimate] = api == .d3d11 ? .d3d12Only : .maybe }
            // MGT DXMT reports by itself what it has
            case .dxmt, .dxvk, .other: result.problems[.ultimate] = .unused
            }
        }

        result.mayRaise = list != nil && api == .d3d11 && pc.directxLevel?.hasPrefix("12") == true
        for item in result.items where item.api == nil || api == .unknown || item.api == api {
            if let name = item.replaced(by: own) { result.problems[item.field] = .replaced(name) }
        }
        return result
    }

    /// The variables of a launch: `profile`'s, then this PC's, then the game's `own`. Configuration lists are joined
    /// and their later items win key by key, so an own list replaces the profile's and keeps the PC's in front of it.
    /// An empty own variable never cancels the PC's part.
    func variables(profile: [(String, String)], own: [String: String]) -> [(String, String)] {
        var result = profile
        func set(_ name: String, _ value: String) {
            result.removeAll { $0.0 == name }
            result.append((name, value))
        }
        for item in items where item.list == nil { set(item.name, item.value) }
        let lists = Dictionary(grouping: items.filter { $0.list != nil }, by: { $0.list! })
            .mapValues { $0.map { "\($0.name)=\($0.value)" }.joined(separator: ";") }
        for (name, part) in lists.sorted(by: { $0.key < $1.key }) {
            if let index = result.firstIndex(where: { $0.0 == name }), !result[index].1.isEmpty {
                result[index].1 += ";" + part
            } else { set(name, part) }
        }
        for (name, value) in own.sorted(by: { $0.key < $1.key }) where !name.isEmpty {
            let empty = value.trimmingCharacters(in: .whitespaces).isEmpty
            if let part = lists[name] {
                set(name, empty ? part : part + ";" + value)
            } else if !empty || !items.contains(where: { $0.list == nil && $0.name == name }) {
                set(name, value)
            }
        }
        return result
    }
}

extension WindowsPCLaunch.Item {
    /// The own variable that gives this item another value; nil when none does.
    func replaced(by own: [String: String]) -> String? {
        func plain(_ text: String) -> String {
            text.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"")).lowercased()
        }
        let variable = list ?? name
        guard let text = own[variable], !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        guard list != nil else { return plain(text) == plain(value) ? nil : variable }
        let last = Self.entries(text).last { $0.0 == name }
        return last.map { plain($0.1) == plain(value) } ?? true ? nil : variable
    }

    /// A configuration list's key=value items; a `;` inside quotes is part of the value.
    static func entries(_ text: String) -> [(String, String)] {
        var parts = [""], quoted = false
        for character in text {
            if character == "\"" { quoted.toggle() }
            if character == ";", !quoted { parts.append("") } else { parts[parts.count - 1].append(character) }
        }
        return parts.compactMap { part in
            guard let equals = part.firstIndex(of: "=") else { return nil }
            return (part[..<equals].trimmingCharacters(in: .whitespaces),
                    part[part.index(after: equals)...].trimmingCharacters(in: .whitespaces))
        }
    }
}
