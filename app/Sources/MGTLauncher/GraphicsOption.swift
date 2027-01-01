import Foundation

/// The switches of a game's graphics in the game window's Graphics section, each a setting of the driver itself: D3DMetal's
/// variables, or MGT DXMT's. Measured on D3DMetal 4.0b4 and MGT DXMT 3.1.1.17: the limit goes in steps of the display
/// (`FrameLimit`; Direct3D 11 and 12); without ray tracing the card reports none; without Metal 4 (D3DMetal only), Direct3D 12
/// runs on Metal's older commands, DLSS too. Check them again with each new toolkit and driver.
enum GraphicsOption: CaseIterable {
    case frameLimit, rayTracing, metal4

    enum Driver { case d3dMetal, mgtDXMT }

    /// The kind of `driver` whose options these are; nil: it has none here.
    @MainActor static func kind(_ driver: DriverChoice) -> Driver? {
        driver.countsAsD3DMetal ? .d3dMetal : driver.countsAsMGTDXMT ? .mgtDXMT : nil
    }

    private static let limitKeys = ["d3d11.preferredMaxFrameRate", "d3d12.preferredMaxFrameRate"]

    /// The variable that holds it; MGT DXMT's limit is two items of its list.
    func variable(_ driver: Driver) -> String {
        switch (self, driver) {
        case (.frameLimit, .d3dMetal): return "D3DM_MAX_FPS"
        case (.frameLimit, .mgtDXMT): return "DXMT_CONFIG"
        case (.rayTracing, .d3dMetal): return "D3DM_SUPPORT_DXR"
        case (.rayTracing, .mgtDXMT): return "MGT_DXMT_RAYTRACING"
        case (.metal4, _): return "D3DM_MTL4"
        }
    }

    /// The value for this game's choice; nil: left to the profile and the driver. Each driver has its own: a game that needs
    /// something off or limited on one may not on the other (The Witcher 3's ray tracing).
    func value(for game: Game, _ driver: Driver) -> String? {
        switch self {
        case .frameLimit: return (driver == .d3dMetal ? game.frameLimit : game.dxmtFrameLimit).map(String.init)
        case .rayTracing: return (driver == .d3dMetal ? game.rayTracingOff : game.dxmtRayTracingOff) ? "0" : nil
        case .metal4: return driver == .d3dMetal && game.metal4Off ? "0" : nil
        }
    }

    /// Typed in the game's own Variables: that value wins, and the menu says so.
    func typed(in game: Game, _ driver: Driver) -> String? {
        let text = game.extraEnvironment[variable(driver)]
        guard self == .frameLimit, driver == .mgtDXMT else { return text }
        return WindowsPCLaunch.Item.entries(text ?? "").last { Self.limitKeys.contains($0.0) }?.1
    }

    /// What is changed for this game, in words; nil: nothing.
    func change(in game: Game, _ driver: Driver) -> String? {
        guard let value = typed(in: game, driver) ?? value(for: game, driver) else { return nil }
        switch self {
        case .frameLimit: return "\(value) fps limit"
        case .rayTracing: return "ray tracing \(value == "0" ? "off" : "on")"
        case .metal4: return "Metal 4 \(value == "0" ? "off" : "on")"
        }
    }

    /// The game's choices over the profile's variables; one the user typed stays.
    @MainActor static func apply(to variables: inout [(String, String)], for game: Game, driver choice: DriverChoice) {
        guard let driver = kind(choice) else { return }
        for option in allCases where option.typed(in: game, driver) == nil {
            guard var value = option.value(for: game, driver) else { continue }
            let name = option.variable(driver), index = variables.firstIndex { $0.0 == name }
            if option == .frameLimit, driver == .mgtDXMT {
                // At the end of the list: the later item wins, here over the profile's.
                value = limitKeys.map { "\($0)=\(value)" }.joined(separator: ";")
                if let index, !variables[index].1.isEmpty { value = "\(variables[index].1);\(value)" }
            }
            if let index { variables[index].1 = value } else { variables.append((name, value)) }
        }
    }
}

/// "Hide Wine" of a game: ntdll's wine_* functions are not found by name, as on Windows (Wine patch 1071). On unless the user
/// turns it off, for every graphics choice; not by itself where anti-cheat is known, and never for a store launcher itself.
/// launch.py decides for a game without a choice (--hide-wine), since it also looks for anti-cheat beside the program.
enum HideWine {
    static let variable = "MGT_HIDE_WINE_EXPORTS"

    @MainActor static func isOffered(for game: Game) -> Bool { !StoreLaunchers.isLauncher(game) && !StoreLaunchers.isLauncherCopy(game) }

    /// What a game without a choice of its own gets.
    @MainActor static func isDefault(for game: Game) -> Bool { !AntiCheat.isKnown(for: game) && !AntiCheat.isBeside(game) }

    /// Before the game's own variables were read, so one typed there wins.
    @MainActor static func apply(to variables: inout [(String, String)], for game: Game) {
        guard let chosen = game.hideWine, game.extraEnvironment[variable] == nil, isOffered(for: game) else { return }
        variables.removeAll { $0.0 == variable }
        variables.append((variable, chosen ? "1" : "0"))
    }

    /// Records from before the checkbox (2026-12-22): the choice was a value of the game's PC or a typed variable. Taken over
    /// once and removed there; the typed one won.
    static func takeOver(_ chosen: inout Bool?, variables: inout [String: String], pcValues: inout [[String: String]]) {
        let old = pcValues.compactMap { $0["hideWine"] }.first
        for index in pcValues.indices { pcValues[index]["hideWine"] = nil }
        guard chosen == nil else { return }
        if let typed = variables[variable], typed == "0" || typed == "1" {
            chosen = typed == "1"
            variables[variable] = nil
        } else if let old, variables[variable] == nil {
            chosen = old == "1"
        }
    }
}
