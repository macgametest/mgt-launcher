import Foundation
import Metal

/// The built-in PCs (in the app, locked, resources/WindowsPCs/pcs/<id>.json) and the user's presets (Application
/// Support/MGT Launcher/Windows PCs/<id>.json). What a PC holds and sends: WindowsPCValues.swift.
@MainActor
final class WindowsPCStore: ObservableObject {
    static let shared = WindowsPCStore()
    /// "Wine default": the PC of every game without its own choice. It sends nothing.
    nonisolated static let defaultID = "default"
    /// "NVIDIA DLSS": used by itself while a game has DLSS on and its own PC shows no NVIDIA RTX card.
    nonisolated static let dlssID = "nvidia-dlss"
    /// Older built-in ids, so a game or profile that names one keeps working. (Forza Horizon 6 does not run with the
    /// default AMD card, so its old PC reads as the NVIDIA one.)
    nonisolated static let renamed = ["nvidia-rtx4080": "high-end-nvidia", "amd-rx6800xt": "high-end-amd",
                                      "nvidia-gtx1060": "standard", "intel-arc-a750": "high-end-nvidia",
                                      "forza-horizon-6": "high-end-nvidia"]

    @Published private(set) var builtIn: [WindowsPC] = []
    @Published private(set) var own: [WindowsPC] = []
    private(set) var cards: [GPUCard] = []
    /// The card of a game without a chosen one (cards.json).
    private(set) var defaultCard = ""

    static let levels = ["11_0", "11_1", "12_0", "12_1", "12_2"]
    static let shaderModels = ["6_0", "6_1", "6_2", "6_3", "6_4", "6_5", "6_6", "6_7", "6_8"]
    private static let memorySizes = [2048, 3072, 4096, 6144, 8192, 10240, 12288, 16384, 24576, 32768]

    /// What Metal recommends as the GPU's working set: the most video memory a game can be told of.
    private static let macGPUMemoryMB: Int = {
        guard let device = MTLCreateSystemDefaultDevice() else { return 0 }
        return Int(device.recommendedMaxWorkingSetSize / (1 << 20))
    }()

    private init() { reload() }

    var all: [WindowsPC] { builtIn + own }

    func pc(_ id: String?) -> WindowsPC? {
        guard let id else { return nil }
        let wanted = Self.renamed[id] ?? id
        return all.first { $0.id == wanted }
    }
    func card(_ id: String?) -> GPUCard? {
        guard let id else { return nil }
        return cards.first { $0.id == id }
    }
    func isBuiltIn(_ id: String) -> Bool { builtIn.contains { $0.id == id } }

    // MARK: A game's PC

    /// The preset chosen for a game: its own choice (or its profile's), else its store launcher's PC for its games, else
    /// Wine default. One that is gone (deleted) counts as the next in that order.
    func chosenPreset(for game: Game) -> WindowsPC {
        pc(game.windowsPC) ?? pc(StoreLaunchers.gamesPC(for: game)) ?? pc(Self.defaultID)
            ?? WindowsPC(id: Self.defaultID, name: "Wine default")
    }

    /// DLSS is on, and the chosen PC shows no NVIDIA RTX card: the game gets the NVIDIA DLSS PC, and its own one back
    /// when DLSS goes off; the choice stays as it is saved. Not for a card set by the game's variables or its profile.
    func usesDLSSPC(_ game: Game) -> Bool {
        let driver = game.resolvedDriver
        guard game.nvidiaDLSS, driver.countsAsMullion || driver.countsAsD3DMetal || driver.countsAsMGTDXMT, pc(Self.dlssID) != nil,
              card(chosenPreset(for: game).applying(game.windowsPCCustom).card)?.isRTX != true else { return false }
        return chosenCard(for: game, driver: driver, pc: nil) == nil
    }

    /// The preset a game uses now.
    func preset(for game: Game) -> WindowsPC {
        if usesDLSSPC(game), let dlss = pc(Self.dlssID) { return dlss }
        return chosenPreset(for: game)
    }

    /// The game's own values over the preset it uses; those over the NVIDIA DLSS PC are kept apart.
    func customValues(_ game: Game) -> [String: String] { usesDLSSPC(game) ? game.dlssPCCustom : game.windowsPCCustom }
    func setCustomValues(_ values: [String: String], in game: inout Game) {
        if usesDLSSPC(game) { game.dlssPCCustom = values } else { game.windowsPCCustom = values }
    }

    /// That preset with the game's own values.
    func effectivePC(for game: Game) -> WindowsPC { preset(for: game).applying(customValues(game)) }

    func customFields(_ game: Game) -> Set<WindowsPCField> { preset(for: game).customFields(customValues(game)) }

    /// What a launch with `driver` sends, and what the panel says about it.
    func launch(for game: Game, driver: DriverChoice) -> WindowsPCLaunch {
        let pc = effectivePC(for: game)
        var launch = WindowsPCLaunch.make(pc, card: card(pc.card), graphics: driver.windowsPCGraphics,
                                          api: game.windowsPCAPI, own: game.extraEnvironment,
                                          identity: driver.showsOneCard && game.extraEnvironment["MGT_PC_IDENTITY"] != "0",
                                          showsMacGPU: driver.countsAsD3DMetal)
        // A store launcher whose Wine does not read its games' settings: its own are used for them.
        if let launcher = StoreLaunchers.launcher(of: game), !StoreLaunchers.readsProgramSettings(launcher) {
            for field in WindowsPCField.allCases where !pc[field].isEmpty { launch.problems[field] = .launcher }
            launch.mayRaise = false
        }
        return launch
    }

    /// The card chosen for a game with `driver`, nil when there is none (the default one is shown).
    func chosenCard(for game: Game, driver: DriverChoice) -> ChosenCard? {
        chosenCard(for: game, driver: driver, pc: card(effectivePC(for: game).card))
    }
    private func chosenCard(for game: Game, driver: DriverChoice, pc: GPUCard?) -> ChosenCard? {
        let list: String?
        switch driver.windowsPCGraphics {
        case .metal: list = "MULLION_CONFIG"
        case .dxmt: list = "DXMT_CONFIG"
        case .dxvk: list = "DXVK_CONFIG"
        case .other: list = nil
        }
        return ChosenCard.find(list: list, pc: pc,
                               profile: LaunchPlanner.profileEnvironment(game, driver: driver).map { ($0.name, $0.value) },
                               own: game.extraEnvironment, cards: cards)
    }

    /// The card a game without a chosen one is shown, and why; "" when these graphics show their own.
    func automaticCard(for game: Game, driver: DriverChoice) -> String {
        guard driver.showsOneCard, game.extraEnvironment["MGT_PC_IDENTITY"] != "0",
              chosenCard(for: game, driver: driver) == nil, game.ownCardSetting(driver) == nil else { return "" }
        return card(defaultCard)?.shortName ?? ""
    }

    /// The PC's name for the launch log; nil for Wine default as it is.
    func logName(for game: Game) -> String? {
        let preset = preset(for: game)
        if customFields(game).isEmpty { return preset.id == Self.defaultID ? nil : preset.name }
        return preset.name + " (custom)"
    }

    func gamesUsing(_ id: String) -> [Game] {
        GameLibrary.shared.games.filter { preset(for: $0).id == id || chosenPreset(for: $0).id == id }
    }

    // MARK: Files

    private struct CardFile: Codable {
        struct Identity: Codable { var `default`: String }
        var cards: [GPUCard]
        var identity: Identity?
    }

    nonisolated private static func readPCs(in folder: URL) -> [WindowsPC] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(WindowsPC.self, from: Data(contentsOf: $0)) }
    }

    static func readBuiltIn() -> [WindowsPC] {
        readPCs(in: Paths.resources.appendingPathComponent("WindowsPCs/pcs", isDirectory: true))
            .sorted { ($0.order ?? 999, $0.name) < ($1.order ?? 999, $1.name) }
    }

    private func reload() {
        if let data = try? Data(contentsOf: Paths.resources.appendingPathComponent("WindowsPCs/cards.json")),
           let file = try? JSONDecoder().decode(CardFile.self, from: data) {
            cards = file.cards
            defaultCard = file.identity?.default ?? ""
        }
        builtIn = Self.readBuiltIn()
        if !isBuiltIn(Self.defaultID) {
            builtIn.insert(WindowsPC(id: Self.defaultID, name: "Wine default"), at: 0)
        }
        // A file with a built-in PC's id is an older build's edit, waiting for WindowsPCMigration: never used as one.
        own = Self.readPCs(in: Paths.windowsPCs).filter { !isBuiltIn($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Saves one of the user's presets; built-in PCs are locked.
    func save(_ pc: WindowsPC) {
        guard !isBuiltIn(pc.id) else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(pc) else { return }
        try? DataFolderPath.write(data, to: Paths.windowsPCs.appendingPathComponent("\(pc.id).json"))
        reload()
    }

    /// Deletes one of the user's presets; games that used it get Wine default.
    func delete(_ id: String) {
        guard !isBuiltIn(id) else { return }
        try? FileManager.default.removeItem(at: Paths.windowsPCs.appendingPathComponent("\(id).json"))
        reload()
    }

    /// A new preset of the user's with `pc`'s values, saved at once.
    @discardableResult
    func add(_ pc: WindowsPC, name: String = "Custom PC") -> WindowsPC {
        var new = pc
        new.id = "pc-" + UUID().uuidString.prefix(8).lowercased()
        new.name = WindowsPCName.unique(name, taken: all.map(\.name))
        (new.order, new.forGame) = (nil, nil)
        save(new)
        return new
    }

    /// Why `text` cannot be a preset's name; nil when it can. `id`: the preset that is renamed.
    func nameProblem(_ text: String, renaming id: String? = nil) -> String? {
        WindowsPCName.problem(text, taken: all.filter { $0.id != id }.map(\.name))
    }

    // MARK: Words

    nonisolated private static func gigabytes(_ text: String) -> String {
        let value = (Double(text) ?? 0) / 1024
        return value == value.rounded() ? "\(Int(value)) GB" : String(format: "%.1f GB", value)
    }

    func title(_ field: WindowsPCField, _ value: String) -> String {
        switch field {
        case .ultimate: return value == "1" ? "On" : "Off"
        case _ where value.isEmpty: return "Automatic"
        case .card: return card(value)?.name ?? value
        case .driverVersion: return value
        case .memory: return Self.gigabytes(value)
        case .directxLevel, .shaderModel: return value.replacingOccurrences(of: "_", with: ".")
        }
    }

    /// What a menu offers, in sections; "" is the default. A value a file has beside these is offered too. `rtxOnly`:
    /// the NVIDIA DLSS PC of a game with DLSS on, where another card would turn DLSS off.
    func choices(_ field: WindowsPCField, current: String, rtxOnly: Bool = false) -> [[String]] {
        var sections: [[String]]
        switch field {
        case .card where rtxOnly: sections = [cards.filter(\.isRTX).map(\.id)]
        case .card: sections = [[""]] + ["106b", "10de", "1002", "8086"].map { vendor in cards.filter { $0.vendor == vendor }.map(\.id) }
        case .driverVersion: sections = [[""]]
        case .memory: sections = [[""], Self.memorySizes.filter { $0 <= max(Self.macGPUMemoryMB, 2048) }.map(String.init)]
        case .directxLevel: sections = [[""], Self.levels]
        case .shaderModel: sections = [[""], Self.shaderModels]
        case .ultimate: sections = [["", "1"]]
        }
        if !sections.joined().contains(current) { sections.append([current]) }
        return sections
    }

    /// The card and DirectX level in a few words ("RX 6800 XT", "DirectX 12.2").
    func summary(_ pc: WindowsPC) -> [String] {
        [card(pc.card)?.shortName, pc.directxLevel.map { "DirectX " + title(.directxLevel, $0) }].compactMap { $0 }
    }

    /// A NetBIOS computer name as Windows accepts it: 1 to 15 letters, digits or hyphens, upper case; nil otherwise.
    nonisolated static func machineName(_ text: String) -> String? {
        let name = text.trimmingCharacters(in: .whitespaces).uppercased()
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        guard (1...15).contains(name.count), name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return name
    }
    nonisolated static let defaultMachineName = "MGT-PC"
}

extension Game {
    /// The profile's or the game's own card setting of MTLd3D (adapter.spoof): it is used as it is, for Direct3D 8 and 9 only.
    @MainActor func ownCardSetting(_ driver: DriverChoice) -> String? {
        guard driver.isMTLd3D else { return nil }
        let text = LaunchPlanner.effectiveEnvironment(self, driver: driver).last { $0.0 == "MTLD3D_CONFIG" }?.1 ?? ""
        let value = WindowsPCLaunch.Item.entries(text).last { $0.0 == "adapter.spoof" }?.1
        return value == "none" ? nil : value
    }
}

extension DriverChoice {
    /// These graphics, with the app's own Wine, show one graphics card in every place a game can ask. A Mullion from
    /// the Drivers folder counts as Mullion; the engine sends the card only to files that read it.
    @MainActor var showsOneCard: Bool { countsAsMullion || countsAsD3DMetal || isMTLd3D || countsAsWineMetalGL || countsAsMGTDXMT }

    /// MGT DXMT itself, or a build of it from the Drivers folder (debug builds), known by its Streamline stand-in beside
    /// the NGX core. 3Shain's DXMT (.dxmt) has DLSS for Direct3D 11 only and shows its own card.
    @MainActor var countsAsMGTDXMT: Bool {
        if self == .mgtDXMT { return true }
        guard AppUpdate.isDebug, case .custom(let name) = self,
              DriverStore.shared.customDriver(named: name)?.graphics == "dxmt" else { return false }
        let folder = Paths.driverFolder(name).appendingPathComponent("nvext/aarch64-windows")
        return ["nvngx.dll", "sl.interposer.dll"].allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    /// Mullion itself, or a driver from the Drivers folder that says it is Mullion: both have Mullion's DLSS.
    @MainActor var countsAsMullion: Bool {
        if isMullion { return true }
        guard case .custom(let name) = self else { return false }
        return DriverStore.shared.customDriver(named: name)?.graphics == "mullion"
    }

    /// D3DMetal itself, or another version of it in the Drivers folder.
    @MainActor var countsAsD3DMetal: Bool {
        if isD3DMetal { return true }
        guard case .custom(let name) = self else { return false }
        return DriverStore.shared.customDriver(named: name)?.graphics == "d3dmetal"
    }

    /// WineMetalGL itself (OpenGL games and Wine's Direct3D), or another version of it in the Drivers folder (debug builds).
    @MainActor var countsAsWineMetalGL: Bool {
        if self == .wineD3D { return true }
        guard AppUpdate.isDebug, case .custom(let name) = self else { return false }
        return DriverStore.shared.customDriver(named: name)?.graphics == "winemetalgl"
    }

    /// The name a profile's rules know these graphics by ("whenDriver"): another WineMetalGL follows WineMetalGL's, or a
    /// game would lose the variables it needs there (Amnesia: Rebirth). Another build of MGT DXMT follows MGT DXMT's.
    @MainActor var profileRuleName: String {
        countsAsWineMetalGL ? DriverChoice.wineD3D.rawValue : countsAsMGTDXMT ? DriverChoice.mgtDXMT.rawValue : rawValue
    }

    /// A Vulkan driver with DLSS of its own: MGT Kiln, or one from the Drivers folder (debug builds) whose folder has its
    /// NGX core in nvext/core. The engine checks the same file (launch.py, vulkan_dlss_folder).
    @MainActor var hasOwnVulkanDLSS: Bool {
        if self == .kiln {
            return FileManager.default.fileExists(atPath: GraphicsRuntime.kilnFolder.appendingPathComponent("nvext/core/nvngx.dll").path)
        }
        guard AppUpdate.isDebug, case .custom(let name) = self, let driver = DriverStore.shared.customDriver(named: name),
              (driver.graphics ?? "vulkan") == "vulkan" else { return false }
        return FileManager.default.fileExists(atPath: Paths.driverFolder(name).appendingPathComponent("nvext/core/nvngx.dll").path)
    }

    /// Graphics with DLSS: MGT DXMT's, D3DMetal's, Mullion's and 3Shain's DXMT's (debug builds; the last: Direct3D 11 games only), or a Vulkan
    /// driver's own.
    @MainActor var hasDLSS: Bool { countsAsMullion || countsAsD3DMetal || self == .dxmt || countsAsMGTDXMT || hasOwnVulkanDLSS }

    /// Which of a PC's values this choice takes. One from the Drivers folder counts as the kind it says it is.
    @MainActor var windowsPCGraphics: WindowsPCGraphics {
        if isMullion { return .metal }
        if countsAsMGTDXMT { return .dxmt }
        if isDXVK { return .dxvk }
        guard case .custom(let name) = self, let driver = DriverStore.shared.customDriver(named: name), driver.isDirect3D else { return .other }
        switch driver.graphics {
        case "mullion": return .metal
        case "dxvk": return .dxvk
        default: return .other
        }
    }
}

extension Game {
    /// The program that says what the game uses: its main program, not a store launcher's starter for it. Nil for a
    /// game its launcher starts by a link: the tile's program is the launcher, and the game's is not known. Another program
    /// of the game chosen with Browse counts when it draws itself (Diablo III's 64-bit one beside the recorded 32-bit one).
    var inspectedProgram: URL? {
        guard launcherGameFolder == nil else { return nil }
        guard let recorded = launcherProgram.flatMap({ $0.isEmpty ? nil : URL(fileURLWithPath: $0) }) else { return exeURL }
        if let exe = exeURL, exe.path.caseInsensitiveCompare(recorded.path) != .orderedSame, !GameAnalyzer.isStarterName(exe.lastPathComponent),
           ExeInspector.inspect(exe)?.graphicsAPIs.isEmpty == false { return exe }
        return recorded
    }

    /// The DirectX version of the game's main program, as far as its .exe names one.
    @MainActor var windowsPCAPI: WindowsPCAPI {
        guard let apis = startsByLauncherLink ? GameNotes.shared.note(for: self)?.apis
            : inspectedProgram.flatMap({ ExeInspector.inspect($0)?.graphicsAPIs }) else { return .unknown }
        switch (apis.contains(.d3d12), apis.contains(.d3d11) || apis.contains(.d3d10)) {
        case (true, false): return .d3d12
        case (false, true): return .d3d11
        default: return .unknown
        }
    }
}
