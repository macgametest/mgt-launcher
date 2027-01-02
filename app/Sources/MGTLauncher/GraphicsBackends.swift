import Foundation

/// What a Windows executable needs, read from its PE header and import table.
struct ExeInfo: Equatable, Codable {
    var is64Bit: Bool
    var imports: Set<String>
    /// The 32-bit "large address aware" flag (up to 4 GB instead of 2 GB); always set for 64-bit programs.
    var largeAddressAware = false

    /// Every graphics library the exe imports, newest first (a game may carry Direct3D 9 and 11).
    var graphicsAPIs: [GraphicsAPI] {
        var found: [GraphicsAPI] = []
        if imports.contains("vulkan-1.dll") { found.append(.vulkan) }
        if imports.contains("d3d12.dll") { found.append(.d3d12) }
        if imports.contains("d3d11.dll") { found.append(.d3d11) }
        if imports.contains("d3d10.dll") || imports.contains("d3d10_1.dll") { found.append(.d3d10) }
        if imports.contains("d3d9.dll") { found.append(.d3d9) }
        if imports.contains("d3d8.dll") { found.append(.d3d8) }
        if imports.contains("opengl32.dll") { found.append(.openGL) }
        return found
    }

    var graphicsAPI: GraphicsAPI? {
        if imports.contains("vulkan-1.dll") { return .vulkan }
        if imports.contains("d3d12.dll") { return .d3d12 }
        if imports.contains("d3d11.dll") { return .d3d11 }
        if imports.contains("d3d10.dll") || imports.contains("d3d10_1.dll") || imports.contains("dxgi.dll") { return .d3d10 }
        if imports.contains("d3d9.dll") { return .d3d9 }
        if imports.contains("d3d8.dll") { return .d3d8 }
        if imports.contains("opengl32.dll") { return .openGL }
        return nil
    }
}

enum GraphicsAPI: String {
    case vulkan = "Vulkan", d3d12 = "Direct3D 12", d3d11 = "Direct3D 11", d3d10 = "Direct3D 10"
    case d3d9 = "Direct3D 9", d3d8 = "Direct3D 8", openGL = "OpenGL"

    /// The Windows library that stands for it.
    var library: String {
        switch self {
        case .vulkan: return "vulkan-1.dll"
        case .d3d12: return "d3d12.dll"
        case .d3d11: return "d3d11.dll"
        case .d3d10: return "d3d10.dll"
        case .d3d9: return "d3d9.dll"
        case .d3d8: return "d3d8.dll"
        case .openGL: return "opengl32.dll"
        }
    }
}

enum ExeInspector {
    /// The exe's details as last read (GameFiles), so drawing never touches the game's disk. A path seen for the first
    /// time is read once; Play, Check Games and a new exe read it again (GameFiles.refresh).
    static func inspect(_ url: URL) -> ExeInfo? { GameFiles.shared.exeInfo(url.path) }

    static func parse(_ url: URL) -> ExeInfo? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        func read(_ offset: UInt64, _ count: Int) -> Data? {
            guard (try? file.seek(toOffset: offset)) != nil, let data = try? file.read(upToCount: count), data.count == count else { return nil }
            return data
        }
        func u16(_ d: Data, _ o: Int) -> Int { Int(d[d.startIndex + o]) | Int(d[d.startIndex + o + 1]) << 8 }
        func u32(_ d: Data, _ o: Int) -> Int { u16(d, o) | u16(d, o + 2) << 16 }
        guard let dos = read(0, 64), dos[0] == 0x4D, dos[1] == 0x5A else { return nil }
        let pe = UInt64(u32(dos, 60))
        guard let head = read(pe, 24), head.starts(with: [0x50, 0x45, 0, 0]) else { return nil }
        let sectionCount = u16(head, 6), optionalSize = u16(head, 20)
        let largeAddressAware = u16(head, 22) & 0x20 != 0
        guard let optional = read(pe + 24, optionalSize), optional.count >= 2 else { return nil }
        let is64 = u16(optional, 0) == 0x20B
        let directories = is64 ? 112 : 96
        var imports = Set<String>()
        guard optional.count >= directories + 16, let sections = read(pe + 24 + UInt64(optionalSize), sectionCount * 40) else {
            return ExeInfo(is64Bit: is64, imports: [], largeAddressAware: largeAddressAware)
        }
        func fileOffset(_ rva: Int) -> UInt64? {
            for index in 0..<sectionCount {
                let base = index * 40
                let address = u32(sections, base + 12), size = max(u32(sections, base + 8), u32(sections, base + 16))
                if rva >= address && rva < address + size { return UInt64(rva - address + u32(sections, base + 20)) }
            }
            return nil
        }
        // Regular imports (directory 1) and delay-loaded ones (directory 13).
        for (slot, entrySize, nameField) in [(1, 20, 12), (13, 32, 4)] {
            let start = directories + slot * 8
            guard optional.count >= start + 8 else { continue }
            let rva = u32(optional, start)
            guard rva != 0, var offset = fileOffset(rva) else { continue }
            for _ in 0..<4096 {
                guard let entry = read(offset, entrySize) else { break }
                let nameRVA = u32(entry, nameField)
                if nameRVA == 0 { break }
                if let nameOffset = fileOffset(nameRVA), let raw = read(nameOffset, 64) ?? read(nameOffset, 16),
                   let name = String(bytes: raw.prefix { $0 != 0 }, encoding: .ascii) {
                    imports.insert(name.lowercased())
                }
                offset += UInt64(entrySize)
            }
        }
        return ExeInfo(is64Bit: is64, imports: imports, largeAddressAware: largeAddressAware)
    }
}

/// Which Macs get Apple's D3DMetal and CrossArchitecture. CrossArchitecture needs a macOS function that came with 26.4;
/// neither has been started on macOS 26 yet, so there both are offered by hand and Automatic leaves them alone.
enum ApplesParts {
    static let isOffered = isOffered(on: ProcessInfo.processInfo.operatingSystemVersion)
    static let isAutomatic = isAutomatic(on: ProcessInfo.processInfo.operatingSystemVersion)

    static func isOffered(on macOS: OperatingSystemVersion) -> Bool {
        (macOS.majorVersion, macOS.minorVersion) >= (26, 4)
    }
    static func isAutomatic(on macOS: OperatingSystemVersion) -> Bool { macOS.majorVersion >= 27 }
}

/// Which backends this copy of the app carries. Anything missing stays out of the UI.
enum GraphicsRuntime {
    /// The drivers every Wine shares: no Wine has a copy of its own (launch.py shared_graphics).
    private static func folder(_ name: String) -> URL { Paths.graphics.appendingPathComponent(name, isDirectory: true) }

    static var hasMGTDXMT: Bool { FileManager.default.fileExists(atPath: folder("mgt-dxmt/aarch64-windows/d3d11.dll").path) }
    /// Its 32-bit half: Direct3D 10 and 11.
    static var hasMGTDXMT32: Bool { FileManager.default.fileExists(atPath: folder("mgt-dxmt/i386-windows/d3d11.dll").path) }
    /// "3.1.1.17 (Alloy 87c7efb)"
    static var mgtDXMTVersion: String { firstLine(folder("mgt-dxmt/VERSION")) ?? "" }
    /// Debug builds only.
    static var hasMullion: Bool { FileManager.default.fileExists(atPath: folder("mullion/aarch64-windows/d3d11.dll").path) }
    /// Apple's D3DMetal, its files as Apple made them (drivers/d3dmetal/stage.sh), where this Mac can run it.
    static var hasD3DMetal: Bool { ApplesParts.isOffered && carriesD3DMetal }
    /// Its files are in this copy of the app, whatever the macOS (credits).
    static var carriesD3DMetal: Bool {
        FileManager.default.fileExists(atPath: folder("d3dmetal/aarch64-windows/d3d12.dll").path)
            && FileManager.default.fileExists(atPath: folder("d3dmetal/external/libd3dshared.dylib").path)
    }
    static var d3dMetalVersion: String { (firstLine(folder("d3dmetal/VERSION")) ?? "").replacingOccurrences(of: "D3DMetal ", with: "") }
    /// Apple's CrossArchitecture, the other translator (Translator), where this Mac can run it.
    static var hasCrossArchitecture: Bool { ApplesParts.isOffered && carriesCrossArchitecture }
    /// The FEX in our Wine (build_app.sh writes it): "main 77f8921 (MGT, 100 patches)".
    static var fexVersion: String { firstLine(Paths.fexVersionFile) ?? "" }
    static var crossArchitectureVersion: String {
        (firstLine(Paths.resources.appendingPathComponent("translators/crossarchitecture/VERSION")) ?? "").replacingOccurrences(of: "CrossArchitecture ", with: "")
    }
    static var carriesCrossArchitecture: Bool {
        FileManager.default.fileExists(atPath: Paths.resources.appendingPathComponent("translators/crossarchitecture/wine/aarch64-windows/xtajit64.dll").path)
    }
    static var hasWineMetalGL: Bool { FileManager.default.fileExists(atPath: folder("winemetalgl/aarch64-windows/opengl32.dll").path) }
    /// 3Shain's DXMT (drivers/build-graphics.sh dxmt), debug builds only: to compare a game with Mullion.
    static var dxmtFolder: URL { folder("dxmt") }
    static var hasDXMT: Bool {
        FileManager.default.fileExists(atPath: dxmtFolder.appendingPathComponent("i386-windows/d3d11.dll").path)
    }
    static var dxmtVersion: String {
        ((try? String(contentsOf: dxmtFolder.appendingPathComponent("VERSION.txt"), encoding: .utf8)) ?? "")
            .split(separator: "\n").first.map(String.init) ?? "DXMT"
    }
    /// Detroit's own KosmicKrisp build: in every build since 2026-11-21 (scripts/build_app.sh).
    static var kosmicKrispDetroitFolder: URL { folder("kosmickrisp-detroit") }
    static var hasKosmicKrispDetroit: Bool {
        FileManager.default.fileExists(atPath: kosmicKrispDetroitFolder.appendingPathComponent("libvulkan_kosmickrisp_detroit.dylib").path)
    }
    /// "Mesa 26.3.1" from the first line of its VERSION.txt.
    static var kosmicKrispDetroitVersion: String {
        let line = firstLine(kosmicKrispDetroitFolder.appendingPathComponent("VERSION.txt")) ?? ""
        return line.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression).map { "Mesa " + String(line[$0]) } ?? ""
    }
    /// MGT Orbit, Kitten Space Agency's driver (drivers/mgt-orbit).
    static var mgtOrbitFolder: URL { folder("mgt-orbit") }
    static var hasMGTOrbit: Bool {
        FileManager.default.isReadableFile(atPath: mgtOrbitFolder.appendingPathComponent("libvulkan_orbit.dylib").path)
    }
    /// "1.0", from the record's first line "MGT Orbit 1.0 (81de25b)"; debug builds with the commit.
    static var mgtOrbitVersion: String {
        let version = (firstLine(mgtOrbitFolder.appendingPathComponent("VERSION.txt")) ?? "").replacingOccurrences(of: "MGT Orbit ", with: "")
        return AppUpdate.isDebug ? version : String(version.prefix { $0 != " " })
    }

    static var hasDXVK: Bool {
        ["aarch64", "i386"].allSatisfy { FileManager.default.fileExists(atPath: folder("dxvk/\($0)-windows/d3d9.dll").path) }
    }
    static var kosmicKrispDXVKFolder: URL { folder("kosmickrisp-dxvk") }
    static var moltenVKDXVKFolder: URL { folder("moltenvk-dxvk") }
    static var hasDXVKKosmicKrisp: Bool {
        hasDXVK && FileManager.default.fileExists(atPath: kosmicKrispDXVKFolder.appendingPathComponent("libvulkan_kosmickrisp.dylib").path)
    }
    static var hasDXVKMoltenVK: Bool {
        hasDXVK && FileManager.default.fileExists(atPath: moltenVKDXVKFolder.appendingPathComponent("libMoltenVK.dylib").path)
    }

    /// MTLd3D: d3d9.dll, mtld3d.dll and mtld3d.so, all in its shared folder.
    static var hasMTLd3D: Bool {
        ["i386", "aarch64"].allSatisfy { FileManager.default.fileExists(atPath: folder("mtld3d/\($0)-windows/d3d9.dll").path) }
            && FileManager.default.fileExists(atPath: folder("mtld3d/aarch64-unix/mtld3d.so").path)
    }
    static var mtld3dVersion: String { firstLine(folder("mtld3d/VERSION")) ?? "" }

    private static func firstLine(_ url: URL) -> String? {
        (try? String(contentsOf: url, encoding: .utf8))?.split(separator: "\n").first.map(String.init)
    }
    static var mullionVersion: String { (firstLine(folder("mullion/VERSION")) ?? "").replacingOccurrences(of: "Mullion ", with: "") }
    static var wineMetalGLVersion: String { (firstLine(folder("winemetalgl/VERSION")) ?? "").replacingOccurrences(of: "winemetalgl-", with: "") }
    static var dxvkVersion: String { firstLine(folder("dxvk/VERSION")) ?? "" }
    static var kosmicKrispDXVKVersion: String { firstLine(kosmicKrispDXVKFolder.appendingPathComponent("VERSION.txt")) ?? "" }
    private static func vulkanVersion(_ name: String) -> String {
        firstLine(folder("\(name)/VERSION.txt"))?.trimmingCharacters(in: .whitespaces) ?? ""
    }
    /// "Mesa 26.3.1" (the record's first line reads "Mesa 26.3.1, KosmicKrisp, MGT id Tech patches: ...").
    static var kosmicKrispVersion: String {
        vulkanVersion("kosmickrisp").split(separator: ",").first.map(String.init) ?? ""
    }
    /// MGT Kiln (graphics/mgt-kiln): its library, icd.json, VERSION.txt and nvext/ (DLSS: its NGX core and NVAPI).
    static var kilnFolder: URL { folder("mgt-kiln") }
    static var hasKiln: Bool { FileManager.default.isReadableFile(atPath: kilnFolder.appendingPathComponent("libvulkan_kiln.dylib").path) }
    /// "1.43 (81de25b)": Kiln's own version, the record's first line "MGT Kiln 1.43 (81de25b)". A record from before it
    /// had one: "DOOM-Eternal-Recomp ee26950b3c, SPIRV-Cross vulkan-sdk-1.4.363.0" (from "Kiln (...), MGT patches: ...").
    static var kilnVersion: String {
        let line = vulkanVersion("mgt-kiln")
        if line.hasPrefix("MGT Kiln ") { return String(line.dropFirst("MGT Kiln ".count)) }
        guard let open = line.firstIndex(of: "("), let close = line.firstIndex(of: ")"), open < close else { return line }
        return String(line[line.index(after: open)..<close])
    }
    static var moltenVKDXVKVersion: String { vulkanVersion("moltenvk-dxvk") }
}

/// The backend Automatic picks, and the sentence the UI shows for it.
struct AutomaticPick: Equatable {
    var choice: DriverChoice
    var reason: String
    /// A 32-bit game Automatic has no good graphics for: Wine's own Direct3D, and it may not run.
    var mayNotRun = false
    /// An OpenGL game: Wine Direct3D's OpenGL is WineMetalGL, so the UI names that.
    var openGL = false

    /// What the Graphics menu and the list show after "Automatic".
    @MainActor var title: String {
        openGL && choice == .wineD3D && GraphicsRuntime.hasWineMetalGL ? DriverText.openGLMetal : DriverStore.shared.title(for: choice)
    }

    /// The reason without what the game window already shows, the driver's and the game's name: "the game uses Direct3D 12."
    @MainActor func shortReason(for game: Game) -> String {
        let start = "Uses \(title): "
        guard reason.hasPrefix(start) else { return reason }
        let why = reason.dropFirst(start.count)
        return !game.name.isEmpty && why.hasPrefix("\(game.name) uses ") ? "the game" + why.dropFirst(game.name.count) : String(why)
    }
}

@MainActor
enum Automatic {
    /// Build 1 order of trust: the bundled profile, then detection from the exe's imports.
    static func pick(for game: Game) -> AutomaticPick {
        let drivers = DriverStore.shared
        if let chosen = game.activeRenderer {
            let choice = chosen.driver.choice
            let title = chosen.driver == .wineMetalGL ? DriverText.openGLMetal : drivers.title(for: choice)
            return AutomaticPick(choice: choice, reason: "Uses \(title): the game runs its \(chosen.title) renderer.",
                                 openGL: chosen.driver == .wineMetalGL)
        }
        if let profile = GameLibrary.shared.profile(for: game) {
            let choice = profile.defaultDriver.choice
            if profile.defaultDriver == .wineMetalGL {
                return AutomaticPick(choice: choice, reason: "Uses \(DriverText.openGLMetal): set in this game's profile.", openGL: true)
            }
            return AutomaticPick(choice: choice, reason: "Uses \(drivers.title(for: choice)): set in this game's profile.")
        }
        let name = game.name.isEmpty ? "This game" : game.name
        // A game its launcher starts by a link: what was found for the game itself, never the launcher's program.
        if let note = GameNotes.shared.note(for: game), let found = pick(name: name, note: note) { return found }
        guard let exe = game.inspectedProgram, let info = ExeInspector.inspect(exe) else {
            let choice = direct3DDefault
            let why = game.launcherGameFolder == nil ? "the game's .exe could not be read yet" : "which of its programs is the game's is not known"
            return AutomaticPick(choice: choice, reason: "Uses \(drivers.title(for: choice)): \(why).")
        }
        // A launcher's game whose program names no graphics (packed, or loaded while it runs).
        if info.graphicsAPIs.isEmpty, let note = GameNotes.shared.noteWithoutProfile(for: game), !note.apis.isEmpty,
           let found = pick(name: name, note: note) { return found }
        return pick(name: name, info: info)
    }

    /// For what GameAnalyzer found; nil when its programs weren't found or differ.
    static func pick(name: String, note: GameNote) -> AutomaticPick? {
        guard let is64Bit = note.is64Bit else { return nil }
        return pick(name: name, info: ExeInfo(is64Bit: is64Bit, imports: Set(note.apis.map(\.library)),
                                              largeAddressAware: note.largeAddressAware ?? false))
    }

    /// Detection only: for store rows and games without a profile.
    static func pick(name: String, info: ExeInfo) -> AutomaticPick {
        let drivers = DriverStore.shared
        let bits = info.is64Bit ? "" : "32-bit "
        // Defaults: Direct3D 8 and 9 on MTLd3D, OpenGL on WineMetalGL. MTLd3D's Direct3D 8 is 32-bit only, as its games are.
        switch info.graphicsAPI {
        case .d3d9 where GraphicsRuntime.hasMTLd3D:
            return AutomaticPick(choice: .mtld3d, reason: "Uses \(drivers.title(for: .mtld3d)): \(name) uses \(bits)Direct3D 9.")
        case .d3d8 where GraphicsRuntime.hasMTLd3D && !info.is64Bit:
            return AutomaticPick(choice: .mtld3d, reason: "Uses \(drivers.title(for: .mtld3d)): \(name) uses \(bits)Direct3D 8.")
        case .openGL where GraphicsRuntime.hasWineMetalGL:
            return AutomaticPick(choice: .wineD3D, reason: "Uses \(DriverText.openGLMetal): \(name) uses \(bits)OpenGL.", openGL: true)
        // D3DMetal is 64-bit only. A 32-bit program that names dxgi alone counts too: Direct3D 10 or 11 is next to it.
        case .d3d11 where !info.is64Bit && GraphicsRuntime.hasMGTDXMT32, .d3d10 where !info.is64Bit && GraphicsRuntime.hasMGTDXMT32:
            return AutomaticPick(choice: .mgtDXMT, reason: "Uses \(drivers.title(for: .mgtDXMT)): \(name) uses \(bits)\(info.graphicsAPI?.rawValue ?? "Direct3D").")
        default:
            break
        }
        if !info.is64Bit {
            let what = info.graphicsAPI.map { "32-bit \($0.rawValue)" } ?? "32-bit"
            return AutomaticPick(choice: .wineD3D, reason: "Uses \(drivers.title(for: .wineD3D)): \(name) is \(what) and may not run.", mayNotRun: true)
        }
        switch info.graphicsAPI {
        case .vulkan:
            return AutomaticPick(choice: .kosmicKrisp, reason: "Uses \(drivers.title(for: .kosmicKrisp)): \(name) uses Vulkan.")
        case .d3d12, .d3d11, .d3d10:
            // Only a real Direct3D 10 game goes to MGT DXMT; a program that names dxgi alone loads its Direct3D itself.
            let choice = info.graphicsAPIs.contains(.d3d10) && info.graphicsAPI == .d3d10 ? direct3D10Default : direct3DDefault
            return AutomaticPick(choice: choice, reason: "Uses \(drivers.title(for: choice)): \(name) uses \(info.graphicsAPI?.rawValue ?? "Direct3D").")
        case .d3d9, .d3d8, .openGL:
            return AutomaticPick(choice: .wineD3D, reason: "Uses \(drivers.title(for: .wineD3D)): \(name) uses \(info.graphicsAPI?.rawValue ?? "Direct3D").")
        case nil:
            let choice = direct3DDefault
            return AutomaticPick(choice: choice, reason: "Uses \(drivers.title(for: choice)): no graphics library was found in the .exe, so this is a best guess.")
        }
    }

    /// 64-bit Direct3D 11 and 12, and best guesses: D3DMetal (from macOS 27), then MGT DXMT, then Wine's own Direct3D, the
    /// first this app carries. Direct3D 10: MGT DXMT (D3DMetal has no d3d10core).
    private static var direct3DDefault: DriverChoice { usesD3DMetal ? .d3dMetal : direct3D10Default }
    static var usesD3DMetal: Bool { GraphicsRuntime.hasD3DMetal && ApplesParts.isAutomatic }
    private static var direct3D10Default: DriverChoice { DefaultDriverRule.mgtDXMT.choice }
}

extension Game {
    /// A warning when the profile lists the graphics the game runs with (Profile.graphics) and `choice` is not one
    /// of them; nil for Automatic, a custom driver, or a profile without the list.
    @MainActor func graphicsWarning(_ choice: DriverChoice) -> String? {
        if choice.countsAsD3DMetal, StoreLaunchers.isLauncher(self) {
            return "Store launchers don't run on \(DriverText.d3dMetal): \(name) itself uses \(Automatic.pick(for: self).title). Its games keep their own graphics."
        }
        guard choice != .automatic, let profile = GameLibrary.shared.profile(for: self), let list = profile.graphics,
              !list.isEmpty else { return nil }
        if case .custom = choice { return nil }
        guard !list.contains(choice.rawValue) else { return nil }
        let drivers = DriverStore.shared
        let names = list.map { DriverChoice(rawValue: $0) }.map { $0 == .wineD3D ? DriverText.openGLMetal : drivers.title(for: $0) }
        let runs = names.count > 1 ? names.dropLast().joined(separator: ", ") + " or " + names.last! : names.joined()
        return "\(profile.name) doesn't run with \(drivers.title(for: choice)). It runs with \(runs)."
    }

    /// The backend this game really starts with.
    /// The profile renderer that goes with these graphics, when the profile offers two or more (ProfileRenderer):
    /// the one whose graphics they are (WineMetalGL → the OpenGL renderer), else the first (the
    /// Graphics menu decides, the game's renderer setting follows it; no separate switch).
    @MainActor func renderer(for choice: DriverChoice) -> ProfileRenderer? {
        guard let list = GameLibrary.shared.profile(for: self)?.renderers, !list.isEmpty else { return nil }   // (one: its options apply)
        let same = choice.countsAsWineMetalGL ? .wineD3D : choice   // another WineMetalGL: the OpenGL renderer too
        return list.first { $0.driver.choice == same } ?? list[0]
    }

    /// The renderer for the game's own graphics setting; Automatic uses the first (the profile's default).
    @MainActor var activeRenderer: ProfileRenderer? {
        guard let list = GameLibrary.shared.profile(for: self)?.renderers, list.count > 1 else { return nil }
        return driver == .automatic ? list[0] : renderer(for: driver)
    }

    /// The game's own choice, or Automatic when this copy of the app does not carry it.
    @MainActor var shownDriver: DriverChoice {
        guard driver.isInThisApp else { return .automatic }
        if let limit = graphicsLimit, !limit.contains(driver) { return .automatic }
        return driver
    }

    @MainActor var resolvedDriver: DriverChoice {
        // A store launcher's own programs draw with Direct2D or over a Direct3D window, which D3DMetal cannot do.
        let automatic = driver == .automatic || !driver.isInThisApp || (driver.countsAsD3DMetal && StoreLaunchers.isLauncher(self))
        let choice = automatic ? Automatic.pick(for: self).choice : driver
        if let limit = graphicsLimit, !limit.contains(choice) { return limit[0] }
        return choice
    }

    /// The graphics the profile limits this game to (BundledProfile.releaseGraphics), the ones this copy of the app
    /// carries; nil when the game is not limited. Debug builds limit only a profile with releaseGraphicsInDebug, or every
    /// one when started with MGT_RELEASE_GRAPHICS=1 to see what a release offers.
    @MainActor var graphicsLimit: [DriverChoice]? {
        guard let profile = GameLibrary.shared.profile(for: self), let list = profile.releaseGraphics,
              !AppUpdate.isDebug || profile.releaseGraphicsInDebug == true
                || ProcessInfo.processInfo.environment["MGT_RELEASE_GRAPHICS"] == "1" else { return nil }
        let choices = list.map { DriverChoice(rawValue: $0) }.filter { $0 != .automatic && $0.isInThisApp }
        return choices.isEmpty ? nil : choices
    }

    /// A store game with a known engine profile can set its display mode from the command line.
    var canSetDisplayMode: Bool { builtin != nil }

    /// Play's window modes this game can be given: all of them through its profile's display arguments, those its
    /// profile's settings file knows, Window alone through DXVK's switch, none otherwise (More display options hides the row).
    @MainActor var playDisplayModes: [DisplayMode] {
        if canSetDisplayMode { return DisplayMode.allCases }
        if let file = GameLibrary.shared.profile(for: self)?.settingsFile {
            return DisplayMode.allCases.filter { file.modes[$0.rawValue] != nil }
        }
        return resolvedDriver.hasWindowSwitch ? [.windowed] : []
    }
}

extension DriverChoice {
    /// DXVK's own DXVK_FORCE_WINDOWED keeps Direct3D 9 games in a window.
    var hasWindowSwitch: Bool { self == .dxvkKosmicKrisp || self == .dxvkMoltenVK }
}

extension DriverChoice {
    /// False for the options this copy of the app or this Mac does not have (release builds: DXMT, DXVK): a game
    /// set to one of them runs on Automatic and shows Automatic.
    var isInThisApp: Bool {
        switch self {
        case .dxvkKosmicKrisp: return GraphicsRuntime.hasDXVKKosmicKrisp
        case .dxvkMoltenVK: return GraphicsRuntime.hasDXVKMoltenVK
        case .kosmicKrispDetroit: return GraphicsRuntime.hasKosmicKrispDetroit
        case .mgtOrbit: return GraphicsRuntime.hasMGTOrbit
        case .d3dMetal: return GraphicsRuntime.hasD3DMetal
        case .dxmt: return GraphicsRuntime.hasDXMT
        case .mgtDXMT: return GraphicsRuntime.hasMGTDXMT
        case .mullion: return GraphicsRuntime.hasMullion
        case .kiln: return GraphicsRuntime.hasKiln
        default: return true
        }
    }
}
