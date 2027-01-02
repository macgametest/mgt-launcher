import SwiftUI

/// What "New games use" stores (Settings > Graphics).
enum NewGameGraphics {
    static let key = "newGameGraphics"
    static var choice: DriverChoice {
        DriverChoice(rawValue: UserDefaults.standard.string(forKey: key) ?? DriverChoice.automatic.rawValue)
    }
}

enum GraphicsOptions {
    /// Fixed backends in menu order, without Automatic and custom drivers. `game` gates the drivers made for one game.
    @MainActor static func fixed(for game: Game?) -> [DriverChoice] {
        direct3D + vulkan(for: game)
    }

    static var direct3D: [DriverChoice] {
        (GraphicsRuntime.hasD3DMetal ? [.d3dMetal] : []) + (GraphicsRuntime.hasMGTDXMT ? [.mgtDXMT] : []) + [.wineD3D]
    }

    /// The Graphics menu's main Direct3D and OpenGL entries: what release builds carry (main builds
    /// on top, every debug build under DEBUG).
    static var mainDirect3D: [DriverChoice] {
        (GraphicsRuntime.hasD3DMetal ? [.d3dMetal] : []) + (GraphicsRuntime.hasMGTDXMT ? [.mgtDXMT] : []) + [.wineD3D] + (GraphicsRuntime.hasMTLd3D ? [.mtld3d] : [])
    }

    /// Debug builds: the app's own comparisons and trials, with the day each came into the app, for the Debug Drivers
    /// submenu (newest on top, with the drop-ins by their "added"). Release builds carry none of them.
    static var debugChoices: [(choice: DriverChoice, added: Date)] {
        func day(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + "T00:00:00Z") ?? .distantPast }
        var list: [(DriverChoice, Date)] = []
        if GraphicsRuntime.hasMullion { list.append((.mullion, day("2026-12-01"))) }
        if GraphicsRuntime.hasDXMT { list.append((.dxmt, day("2026-11-26"))) }
        if GraphicsRuntime.hasDXVKKosmicKrisp { list.append((.dxvkKosmicKrisp, day("2026-10-31"))) }
        if GraphicsRuntime.hasDXVKMoltenVK { list.append((.dxvkMoltenVK, day("2026-10-31"))) }
        return list
    }

    @MainActor static func vulkan(for game: Game?) -> [DriverChoice] {
        var list: [DriverChoice] = [.kosmicKrisp]
        // MGT Kiln, made for id Tech's Vulkan games: offered for every Vulkan game; Automatic uses it only where the game's
        // profile names it
        if GraphicsRuntime.hasKiln {
            list.insert(.kiln, at: 0)
        }
        if let game, let profile = GameLibrary.shared.profile(for: game), GraphicsRuntime.hasKosmicKrispDetroit,
           profile.extraDrivers?.contains(DriverChoice.kosmicKrispDetroit.rawValue) == true {
            list.append(.kosmicKrispDetroit)
        }
        if let game, let profile = GameLibrary.shared.profile(for: game), GraphicsRuntime.hasMGTOrbit,
           profile.extraDrivers?.contains(DriverChoice.mgtOrbit.rawValue) == true {
            list.append(.mgtOrbit)
        }
        return list
    }
}

/// The Graphics combobox: Automatic with its reason, the ways the game's profile knows when there are several, DirectX &
/// OpenGL, Vulkan, Custom Vulkan Driver….
struct GraphicsMenu: View {
    var game: Game
    /// The chosen graphics, and the profile's option when one was picked (Game.chooseGraphics).
    var choose: (DriverChoice, String?) -> Void
    private var selection: DriverChoice { game.driver }
    /// The tooltip; nil: the menu's full title (it can be shortened in the button).
    var help: String? = nil
    @ObservedObject private var drivers = DriverStore.shared
    @Environment(\.openSettings) private var openSettings

    private var pick: AutomaticPick { Automatic.pick(for: game) }

    var body: some View {
        Menu {
            Button {
                choose(.automatic, nil)
            } label: {
                item(selection == .automatic, "Automatic (recommended)")
                Text(pick.reason)
            }
            if let options = profileOptions {
                Section("Known to run this game") {
                    ForEach(options) { option in
                        Button {
                            choose(option.driver.choice, option.id)
                        } label: {
                            item(isSelected(option, of: options), option.title ?? drivers.title(for: option.driver.choice))
                            if let line = optionLine(option) { Text(line) }
                        }
                    }
                }
            }
            if let limit = game.graphicsLimit {
                // A game its profile limits: only those graphics.
                ForEach(limit, id: \.self) { row($0) }
            } else {
                Section("DirectX & OpenGL") {
                    ForEach(GraphicsOptions.mainDirect3D, id: \.self) { row($0) }
                }
                Section("Vulkan") {
                    ForEach(GraphicsOptions.vulkan(for: game), id: \.self) { row($0) }
                    // Custom Vulkan drivers (Settings > Graphics, or a drop-in installed as "vulkan": the same thing)
                    ForEach(drivers.custom.filter { !$0.isDirect3D && !$0.isOtherKiln }) { row(.custom($0.name)) }
                    Button("Custom Vulkan Driver…") {
                        AppState.shared.settingsTab = .graphics
                        openSettings()
                    }
                }
                // Debug builds: every comparison, trial and drop-in (Application Support/MGT Launcher/Drivers, and the
                // ones the app brings; the game window's reload button reads the folders again) in one submenu, the
                // newest on top
                let debug = debugDrivers
                if !debug.isEmpty {
                    Divider()
                    Menu("Debug Drivers") {
                        ForEach(debug, id: \.self) { row($0) }
                    }
                }
            }
        } label: {
            Text(title).lineLimit(1).truncationMode(.middle)
        }
        .help(help ?? title)
    }

    /// The options of the game's profile; nil with fewer than two.
    private var profileOptions: [ProfileOption]? {
        guard let id = GameLibrary.shared.profile(for: game)?.id, let options = GameLibrary.shared.record(id, for: game.id)?.options,
              options.count > 1 else { return nil }
        return options
    }

    private func isSelected(_ option: ProfileOption, of options: [ProfileOption]) -> Bool {
        guard selection != .automatic, option.driver.choice == selection else { return false }
        return option.id == game.profileOption || (game.profileOption == nil && options.first { $0.driver.choice == selection }?.id == option.id)
    }

    private func optionLine(_ option: ProfileOption) -> String? {
        if let build = option.minBuild, build > ProfileStore.build { return "Needs build \(build)" }
        return option.note
    }

    /// GraphicsOptions.debugChoices, the Direct3D drop-ins and other MGT Kilns (any other Vulkan drop-in is a custom Vulkan
    /// driver and stays under Vulkan), newest first; on the same day by name.
    private var debugDrivers: [DriverChoice] {
        let dropIns = drivers.custom.filter { $0.isDirect3D || $0.isOtherKiln }.map { (choice: DriverChoice.custom($0.name), added: $0.added) }
        return (GraphicsOptions.debugChoices + dropIns).sorted {
            $0.added != $1.added ? $0.added > $1.added
                : drivers.title(for: $0.choice).localizedStandardCompare(drivers.title(for: $1.choice)) == .orderedAscending
        }.map(\.choice)
    }

    private var title: String {
        if selection == .automatic || !selection.isInThisApp || game.graphicsLimit.map({ !$0.contains(selection) }) == true {
            return "Auto — \(pick.title)"  // short: the button is narrow, and the driver's name is what matters
        }
        return drivers.title(for: selection)
    }

    private func row(_ choice: DriverChoice) -> some View {
        Button {
            choose(choice, nil)
        } label: {
            item(selection == choice, drivers.title(for: choice))
            if game.graphicsWarning(choice) != nil {
                Text("Doesn't run this game")
            } else if let note = note(choice) { Text(note) }
        }
    }

    @ViewBuilder private func item(_ checked: Bool, _ text: String) -> some View {
        if checked { Label(text, systemImage: "checkmark") } else { Text(text) }
    }

    private func note(_ choice: DriverChoice) -> String? {
        typealias R = GraphicsRuntime
        switch choice {
        case .mgtDXMT: return "DirectX 10–12" + version(R.mgtDXMTVersion)
        case .mullion: return "DirectX 10–12 · debug builds" + version(R.mullionVersion)
        case .d3dMetal: return "DirectX 11–12 · Apple · 64-bit games" + (R.d3dMetalVersion.isEmpty ? "" : " · GPTK " + R.d3dMetalVersion)
        case .dxmt: return "\(R.dxmtVersion) · debug builds"
        case .wineD3D: return R.hasWineMetalGL ? "OpenGL games" + version(R.wineMetalGLVersion) : nil
        case .dxvkKosmicKrisp:
            return "DXVK on KosmicKrisp · debug builds" + debugVersion(R.dxvkVersion, "Mesa \(R.kosmicKrispDXVKVersion)")
        case .dxvkMoltenVK:
            return "DXVK on MoltenVK · debug builds" + debugVersion(R.dxvkVersion, "MoltenVK \(R.moltenVKDXVKVersion)")
        case .mtld3d: return "DirectX 8–9 · \(R.mtld3dVersion)"
        case .kosmicKrisp: return "Mesa on Metal" + version(R.kosmicKrispVersion)
        case .kiln: return DriverText.idTechNote + version(R.kilnVersion)
        case .kosmicKrispDetroit: return "Tested" + debugVersion(R.kosmicKrispDetroitVersion)
        case .mgtOrbit: return "Made for this game" + version(R.mgtOrbitVersion)
        default: return nil
        }
    }

    /// " · version" in every build: in debug builds all of it (which build a game ran on), in a release the plain number
    /// ("0.5-alpha.4", not "0.5-alpha.4+481 (2f023cc)"; "26.3.2", not "Mesa 26.3.2"). Detroit's driver keeps debugVersion.
    private func version(_ text: String) -> String {
        let line = text.trimmingCharacters(in: .whitespaces)
        if AppUpdate.isDebug { return debugVersion(line) }
        var plain = line.hasPrefix("Mesa ") ? String(line.dropFirst(5)) : line
        plain = plain.split(separator: " ").first.map(String.init) ?? ""
        plain = plain.split(separator: "+").first.map(String.init) ?? ""
        return plain.isEmpty ? "" : " · " + plain
    }

    /// " · version" in debug builds (for testing: which build a game ran on); nothing in a release. A part
    /// whose version is unknown ("MoltenVK " with nothing after it) is left out.
    private func debugVersion(_ parts: String...) -> String {
        guard AppUpdate.isDebug else { return "" }
        let known = parts.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !["Mesa", "MoltenVK"].contains($0) }
        return known.isEmpty ? "" : " · " + known.joined(separator: " · ")
    }
}
