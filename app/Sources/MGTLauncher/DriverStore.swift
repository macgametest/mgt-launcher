import AppKit
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// A driver ready to hand to the engine.
struct ResolvedDriver {
    var choice: DriverChoice
    var name: String
    var kind: String
    var version: String
    var archs: String
    var library: URL
    var icd: URL
    /// A custom driver's graphics path ("dxvk", "dxmt", "mullion", "d3dmetal", "mtld3d", "winemetalgl"); nil for a plain Vulkan driver.
    var customGraphics: String? = nil
    /// A drop-in folder (Drivers/<name>, debug builds) whose modules replace that graphics path's for this launch.
    var modulesRoot: URL? = nil

    var engineArguments: [String] {
        var arguments = [
            "--vulkan-name", name,
            "--vulkan-kind", kind,
            "--vulkan-version", version,
            "--vulkan-archs", archs,
            "--vulkan-lib", library.path,
            "--vulkan-icd", icd.path,
        ]
        if choice.isCustom { arguments.append("--loader-debug") }
        if choice == .mgtDXMT { arguments += ["--graphics", "mgt-dxmt"] }
        if choice == .mullion { arguments += ["--graphics", "mullion"] }
        if choice == .d3dMetal { arguments += ["--graphics", "d3dmetal"] }
        if choice == .dxmt { arguments += ["--graphics", "dxmt"] }
        if choice == .wineD3D { arguments += ["--graphics", "wined3d"] }
        if choice.isDXVK { arguments += ["--graphics", "dxvk"] }
        if let customGraphics, CustomDriver.direct3DPaths.contains(customGraphics) {
            // WineMetalGL draws OpenGL games and Wine's Direct3D: the engine's path is "wined3d".
            arguments += ["--graphics", customGraphics == "winemetalgl" ? "wined3d" : customGraphics]
        }
        if let modulesRoot { arguments += ["--modules-root", modulesRoot.path] }
        if choice == .mtld3d { arguments += ["--graphics", "mtld3d"] }
        return arguments
    }
}

/// Metadata kept next to a custom driver in Drivers/<name>/driver.json.
struct CustomDriver: Codable, Identifiable, Equatable {
    var name: String          // folder name, also the id stored on games
    var kind: String
    var version: String
    var archs: String
    var fileName: String
    var added: Date
    /// SHA-256 of the file the user picked (the stored copy is re-signed, so its hash differs).
    var sourceSHA256: String?
    /// Debug builds: the graphics path this folder serves: "dxvk", "dxmt", "mullion", "d3dmetal", "mtld3d" or "winemetalgl"; nil or
    /// "vulkan" for a plain Vulkan driver. The folder may hold a Vulkan driver (fileName, icd.json), that path's
    /// modules (aarch64-windows, i386-windows, aarch64-unix), or both; what is missing comes from the app. A build script with --install writes it (debug
    /// drivers without rebuilding the app).
    var graphics: String?
    /// Names its shader caches in place of the folder's name, so the next build of the same driver, in a folder of
    /// another name, goes on with them. Only for builds that raise their cache's revision when their shaders change.
    /// "kiln", under Vulkan: a build of MGT Kiln, which uses the app's Kiln caches.
    var cacheID: String?

    /// The name its cache folders get (launch.py: drop_in_cache_name).
    var cacheName: String {
        guard let cacheID, cacheID.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._-]{0,63}/#) != nil else {
            return ShaderCaches.safeName(name, or: "driver")
        }
        return cacheID
    }

    /// Shown under DirectX in the Graphics menu (debug builds only) rather than under Vulkan.
    var isDirect3D: Bool { AppUpdate.isDebug && Self.direct3DPaths.contains(graphics ?? "") }
    /// Debug builds: another MGT Kiln in the Drivers folder (an older one, a trial): under Debug Drivers, not beside MGT Kiln.
    var isOtherKiln: Bool { AppUpdate.isDebug && !isDirect3D && kind == "Kiln" }
    static let direct3DPaths = ["dxvk", "dxmt", "mullion", "d3dmetal", "mtld3d", "winemetalgl"]
    /// A folder for a graphics path that is gone (MGT-Proton, VKD3D-Proton; 2026-12-13): never listed, its files stay.
    var isRetired: Bool { graphics == "mgt-proton" }
    /// The menu's name for this path ("Mullion · <name>").
    static func pathTitle(_ graphics: String?) -> String? {
        guard AppUpdate.isDebug else { return nil }
        switch graphics {
        case "dxvk": return "DXVK"
        case "dxmt": return "DXMT"
        case "mullion": return "Mullion"
        case "d3dmetal": return "D3DMetal"
        case "mtld3d": return DriverText.mtld3d
        case "winemetalgl": return DriverText.openGLMetal
        default: return nil
        }
    }

    var id: String { name }

    var summary: String {
        let detail = version.isEmpty ? kind : "\(kind) \(version)"
        return "\(detail) · \(archs)"
    }
}

enum DriverText {
    // Every driver goes by its own name, with the graphics it is for on the second line (the debug builds' DXMT and
    // DXVK the other way round).
    // Internal ids (DriverChoice raw values) never change with these names.
    static let kosmicKrisp = "KosmicKrisp"
    /// Debug builds only: DXMT (Mullion's origin) for comparisons; plain name first, the project on the second line.
    static let dxmt = "DirectX 10–11 · Metal (comparison)"
    static let mgtDXMT = "MGT DXMT"
    /// Debug builds only
    static let mullion = "Mullion"
    static let d3dMetal = "D3DMetal"
    static let wineD3D = "Wine Direct3D"
    static let dxvkKosmicKrisp = "DirectX 8–11 · Vulkan"
    static let dxvkMoltenVK = "DirectX 8–11 · Vulkan (alternative)"
    static let mtld3d = "MTLd3D"
    static let openGLMetal = "WineMetalGL"
    static let kiln = "MGT Kiln"
    /// Second lines in the Graphics menu: the project behind each option.
    static let idTechNote = "Tuned for id Tech games"
    static let custom = "Custom"
    /// Debug builds only.
    static let kosmicKrispDetroit = "MGT Detroit"
    /// Offered only for the game it was made for.
    static let mgtOrbit = "MGT Orbit"
    static let kosmicKrispInfo = "Mesa 26.3.3 KosmicKrisp with MGT Launcher's compat patch (id Tech device features, invariant vertex positions)."
    static let kilnInfo = "Our own graphics layer: runs the game's Vulkan graphics directly on Metal."
    static let customInfo = "Your own Vulkan driver. Its requirements are unknown; if it fails to load, MGT Launcher shows why."
}

struct DriverError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
final class DriverStore: ObservableObject {
    static let shared = DriverStore()

    @Published private(set) var custom: [CustomDriver] = []

    init() {
        reload()
    }

    func reload() {
        // The user's Drivers folder first, then (debug builds) the drivers that come with the app: a folder of the same
        // name in Drivers takes the app's place.
        var places = [Paths.drivers]
        if AppUpdate.isDebug { places.append(Paths.bundledDrivers) }
        var found: [CustomDriver] = []
        for place in places {
            let folders = (try? FileManager.default.contentsOfDirectory(
                at: place, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for folder in folders where folder.hasDirectoryPath {
                let meta = folder.appendingPathComponent("driver.json")
                if let data = try? Data(contentsOf: meta),
                   let driver = try? JSONDecoder.iso.decode(CustomDriver.self, from: data),
                   !driver.isRetired, !found.contains(where: { $0.name == driver.name }) {
                    found.append(driver)
                }
            }
        }
        custom = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func customDriver(named name: String) -> CustomDriver? {
        custom.first { $0.name == name }
    }

    /// The driver whose shader caches have this name; of several builds of one driver, the newest.
    func customDriver(cachedAs cacheName: String) -> CustomDriver? {
        custom.filter { $0.cacheName == cacheName }.max { $0.added < $1.added }
    }

    func title(for choice: DriverChoice) -> String {
        switch choice {
        case .automatic: return "Automatic"
        case .mgtDXMT: return DriverText.mgtDXMT
        case .mullion: return DriverText.mullion
        case .d3dMetal: return DriverText.d3dMetal
        case .dxmt: return DriverText.dxmt
        // Wine's Direct3D draws through WineMetalGL, so the UI names it after that.
        case .wineD3D: return GraphicsRuntime.hasWineMetalGL ? DriverText.openGLMetal : DriverText.wineD3D
        case .dxvkKosmicKrisp: return DriverText.dxvkKosmicKrisp
        case .dxvkMoltenVK: return DriverText.dxvkMoltenVK
        case .mtld3d: return DriverText.mtld3d
        case .kosmicKrisp: return DriverText.kosmicKrisp
        case .kiln: return DriverText.kiln
        case .kosmicKrispDetroit: return DriverText.kosmicKrispDetroit
        case .mgtOrbit: return DriverText.mgtOrbit
        case .custom(let name):
            if let path = CustomDriver.pathTitle(customDriver(named: name)?.graphics) { return "\(path) · \(name)" }
            return name
        }
    }

    func badge(for choice: DriverChoice) -> String {
        switch choice {
        case .automatic: return "Automatic"
        case .mgtDXMT: return DriverText.mgtDXMT
        case .mullion: return DriverText.mullion
        case .d3dMetal: return DriverText.d3dMetal
        case .dxmt: return "DXMT (comparison)"
        case .wineD3D: return GraphicsRuntime.hasWineMetalGL ? DriverText.openGLMetal : "Wine D3D"
        case .dxvkKosmicKrisp: return DriverText.dxvkKosmicKrisp
        case .dxvkMoltenVK: return "DirectX 8–11 · Vulkan (alt.)"
        case .mtld3d: return DriverText.mtld3d
        case .kosmicKrisp: return "KosmicKrisp"
        case .kiln: return DriverText.kiln
        case .kosmicKrispDetroit: return DriverText.kosmicKrispDetroit
        case .mgtOrbit: return DriverText.mgtOrbit
        case .custom(let name):
            if let path = CustomDriver.pathTitle(customDriver(named: name)?.graphics) { return "\(path) · \(name)" }
            return name
        }
    }

    /// The bundled KosmicKrisp version from its VERSION.txt, e.g. "26.2.4 (wolf2)".
    static var kosmicKrispVersion: String {
        let url = Paths.graphics.appendingPathComponent("kosmickrisp/VERSION.txt")
        let line = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").first.map(String.init) ?? ""
        let mesa = line.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression).map { String(line[$0]) } ?? "26.2.4"
        if line.contains("wolf2") { return "\(mesa) (wolf2)" }
        return mesa
    }

    /// Version plus checksum of the bundled KosmicKrisp: tells caches made by another build apart.
    static var kosmicKrispBuild: String {
        let url = Paths.graphics.appendingPathComponent("kosmickrisp/SHA256.txt")
        let sha = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? kosmicKrispVersion : "\(kosmicKrispVersion) \(sha.prefix(12))"
    }

    // MARK: Resolution

    func resolve(_ choice: DriverChoice) throws -> ResolvedDriver {
        let fm = FileManager.default
        switch choice {
        case .automatic:
            throw DriverError("The graphics choice was not resolved.")
        case .mtld3d:
            guard GraphicsRuntime.hasMTLd3D else {
                throw DriverError("\(DriverText.mtld3d) is not in this copy of the app. Choose other graphics for this game.")
            }
            var driver = try resolve(.kosmicKrisp)
            driver.choice = choice
            driver.name = "\(DriverText.mtld3d) \(GraphicsRuntime.mtld3dVersion)"
            driver.kind = DriverText.mtld3d
            return driver
        case .mgtDXMT, .mullion, .d3dMetal, .dxmt, .wineD3D:
            // These games reach Vulkan rarely, but the prefix always has a working driver for them.
            var driver = try resolve(.kosmicKrisp)
            driver.choice = choice
            driver.name = title(for: choice)
            driver.kind = title(for: choice)
            return driver
        case .dxvkKosmicKrisp:
            guard GraphicsRuntime.hasDXVKKosmicKrisp else {
                throw DriverError("\(DriverText.dxvkKosmicKrisp) is not in this copy of the app. Choose other graphics for this game.")
            }
            let folder = GraphicsRuntime.kosmicKrispDXVKFolder
            return ResolvedDriver(choice: choice, name: DriverText.dxvkKosmicKrisp, kind: "KosmicKrisp",
                                  version: GraphicsRuntime.kosmicKrispDXVKVersion, archs: "arm64",
                                  library: folder.appendingPathComponent("libvulkan_kosmickrisp.dylib"),
                                  icd: folder.appendingPathComponent("kosmickrisp_icd.json"))
        case .dxvkMoltenVK:
            guard GraphicsRuntime.hasDXVKMoltenVK else {
                throw DriverError("\(DriverText.dxvkMoltenVK) is not in this copy of the app. Choose other graphics for this game.")
            }
            let folder = GraphicsRuntime.moltenVKDXVKFolder
            return ResolvedDriver(choice: choice, name: DriverText.dxvkMoltenVK, kind: "MoltenVK", version: "local build", archs: "arm64",
                                  library: folder.appendingPathComponent("libMoltenVK.dylib"),
                                  icd: folder.appendingPathComponent("MoltenVK_icd.json"))
        case .kosmicKrisp:
            let library = Paths.graphics.appendingPathComponent("kosmickrisp/libvulkan_kosmickrisp.dylib")
            let icd = Paths.graphics.appendingPathComponent("kosmickrisp/kosmickrisp_icd.json")
            guard fm.isReadableFile(atPath: library.path), fm.isReadableFile(atPath: icd.path) else {
                throw DriverError("The bundled KosmicKrisp driver is missing from the app.")
            }
            return ResolvedDriver(choice: choice, name: DriverText.kosmicKrisp, kind: "KosmicKrisp",
                                  version: Self.kosmicKrispVersion, archs: "arm64", library: library, icd: icd)
        case .kiln:
            let folder = GraphicsRuntime.kilnFolder
            let library = folder.appendingPathComponent("libvulkan_kiln.dylib")
            let icd = folder.appendingPathComponent("icd.json")
            guard fm.isReadableFile(atPath: library.path), fm.isReadableFile(atPath: icd.path) else {
                throw DriverError("\(DriverText.kiln) is not in this copy of the app. Choose other graphics for this game.")
            }
            return ResolvedDriver(choice: choice, name: DriverText.kiln, kind: "Kiln",
                                  version: GraphicsRuntime.kilnVersion, archs: "arm64", library: library, icd: icd)
        case .kosmicKrispDetroit:
            let folder = GraphicsRuntime.kosmicKrispDetroitFolder
            let library = folder.appendingPathComponent("libvulkan_kosmickrisp_detroit.dylib")
            let icd = folder.appendingPathComponent("kosmickrisp_icd.json")
            guard fm.isReadableFile(atPath: library.path), fm.isReadableFile(atPath: icd.path) else {
                throw DriverError("\(DriverText.kosmicKrispDetroit) is not in this copy of the app. Choose other graphics for this game.")
            }
            return ResolvedDriver(choice: choice, name: DriverText.kosmicKrispDetroit, kind: "KosmicKrisp",
                                  version: GraphicsRuntime.kosmicKrispDetroitVersion, archs: "arm64", library: library, icd: icd)
        case .mgtOrbit:
            let folder = GraphicsRuntime.mgtOrbitFolder
            let library = folder.appendingPathComponent("libvulkan_orbit.dylib")
            let icd = folder.appendingPathComponent("icd.json")
            guard fm.isReadableFile(atPath: library.path), fm.isReadableFile(atPath: icd.path) else {
                throw DriverError("\(DriverText.mgtOrbit) is not in this copy of the app. Choose other graphics for this game.")
            }
            return ResolvedDriver(choice: choice, name: DriverText.mgtOrbit, kind: "Kiln",
                                  version: GraphicsRuntime.mgtOrbitVersion, archs: "arm64", library: library, icd: icd)
        case .custom(let name):
            guard let driver = customDriver(named: name) else {
                throw DriverError("The custom driver “\(name)” is not in Drivers any more. Choose another driver for this game.")
            }
            let folder = Paths.driverFolder(name)
            let library = folder.appendingPathComponent(driver.fileName)
            let icd = folder.appendingPathComponent("icd.json")
            let hasLibrary = !driver.fileName.isEmpty && fm.isReadableFile(atPath: library.path) && fm.isReadableFile(atPath: icd.path)
            let hasModules = ["aarch64-windows", "aarch64-unix"].contains {
                fm.fileExists(atPath: folder.appendingPathComponent($0, isDirectory: true).path)
            }
            guard hasLibrary || (driver.isDirect3D && hasModules) else {
                throw DriverError("The custom driver “\(name)” is missing its files in \(folder.path).")
            }
            guard driver.isDirect3D, let graphics = driver.graphics else {
                return ResolvedDriver(choice: choice, name: name, kind: driver.kind, version: driver.version,
                                      archs: driver.archs, library: library, icd: icd)
            }
            // A Direct3D path: the folder's Vulkan driver, or the one the app uses for that path.
            var resolved: ResolvedDriver
            if hasLibrary {
                resolved = ResolvedDriver(choice: choice, name: name, kind: driver.kind, version: driver.version,
                                          archs: driver.archs, library: library, icd: icd)
            } else {
                switch graphics {
                case "dxvk": resolved = try resolve(.dxvkKosmicKrisp)
                default: resolved = try resolve(.kosmicKrisp)
                }
                resolved.choice = choice
                resolved.name = title(for: choice)
            }
            resolved.customGraphics = graphics
            if hasModules { resolved.modulesRoot = folder }
            return resolved
        }
    }

    /// Removes a custom driver folder after asking. Games that used it are told on their next launch.
    func remove(_ name: String) {
        guard !Paths.isBundledDriver(name) else { return }   // the app's own: Settings offers no Remove for it
        let users = GameLibrary.shared.profiles.filter { $0.driver == .custom(name) }.map(\.name)
        let detail = users.isEmpty ? "No game uses it." : "Used by \(users.joined(separator: ", ")); those games need another driver afterwards."
        let answer = Alerts.show("Remove the driver “\(name)”?", "Its folder in Drivers is deleted. " + detail, buttons: ["Remove", "Cancel"])
        guard answer == 0 else { return }
        try? FileManager.default.removeItem(at: Paths.drivers.appendingPathComponent(name, isDirectory: true))
        reload()
    }

    // MARK: Import

    /// Asks for a driver file and copies it into Drivers/<name>/. Returns the new or existing driver's name.
    func importDriver() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add Driver"
        panel.message = "Choose a Vulkan driver .dylib. Select its ICD .json too if it has one."
        var types: [UTType] = [.json]
        if let dylib = UTType(filenameExtension: "dylib") { types.append(dylib) }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK else { return nil }
        do {
            return try importDriver(from: panel.urls, ask: Self.askAboutExisting)
        } catch {
            let alert = NSAlert.themed()
            alert.messageText = "The driver was not added"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return nil
        }
    }

    enum ExistingChoice { case replace, keepBoth, cancel }

    /// Testable core of the import. `ask` is only called when a different driver with that name exists.
    func importDriver(from urls: [URL], ask: (String) -> ExistingChoice) throws -> String? {
        let dylibs = urls.filter { $0.pathExtension.lowercased() == "dylib" }
        let jsons = urls.filter { $0.pathExtension.lowercased() == "json" }
        guard dylibs.count == 1, let dylib = dylibs.first else {
            throw DriverError(dylibs.isEmpty ? "Choose a driver library (.dylib)." : "Choose one driver library at a time.")
        }
        let icd = jsons.first ?? Self.siblingICD(of: dylib)
        let inspection = try Self.inspect(dylib)
        if !inspection.archs.contains("arm64") {
            throw DriverError("MGT Launcher's Wine runs natively on Apple silicon, so the driver needs an arm64 slice. This file has \(inspection.archs).")
        }

        var name = dylib.deletingPathExtension().lastPathComponent
        let existingFolder = Paths.drivers.appendingPathComponent(name, isDirectory: true)
        if FileManager.default.fileExists(atPath: existingFolder.path) {
            if let current = customDriver(named: name), Self.sameFiles(
                existing: existingFolder, driver: current, dylib: dylib, icd: icd) {
                return name
            }
            switch ask(name) {
            case .cancel:
                return nil
            case .keepBoth:
                name = uniqueName(base: name)
            case .replace:
                break
            }
        }
        try install(dylib: dylib, icd: icd, name: name, inspection: inspection)
        reload()
        return name
    }

    private func uniqueName(base: String) -> String {
        var index = 2
        while FileManager.default.fileExists(atPath: Paths.drivers.appendingPathComponent("\(base) \(index)").path) {
            index += 1
        }
        return "\(base) \(index)"
    }

    private func install(dylib: URL, icd: URL?, name: String, inspection: Inspection) throws {
        let fm = FileManager.default
        let folder = Paths.drivers.appendingPathComponent(name, isDirectory: true)
        let staging = Paths.drivers.appendingPathComponent(".\(name).new", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            let fileName = dylib.lastPathComponent
            let library = staging.appendingPathComponent(fileName)
            try fm.copyItem(at: dylib, to: library)
            let icdTarget = staging.appendingPathComponent("icd.json")
            if let icd {
                try fm.copyItem(at: icd, to: icdTarget)
                try? fm.copyItem(at: icd, to: staging.appendingPathComponent("original-icd.json"))
            } else {
                let spec: [String: Any] = [
                    "file_format_version": "1.0.0",
                    "ICD": ["library_path": fileName, "api_version": "1.4.0", "is_portability_driver": inspection.kind == "MoltenVK"],
                ]
                try JSONSerialization.data(withJSONObject: spec, options: [.prettyPrinted]).write(to: icdTarget)
            }
            _ = Shell.run("/usr/bin/xattr", ["-d", "com.apple.quarantine", library.path])
            let signed = Shell.run("/usr/bin/codesign", ["-s", "-", "-f", library.path])
            if Shell.run("/usr/bin/codesign", ["--verify", library.path]).status != 0 {
                throw DriverError(signed.output.isEmpty ? "The driver could not be signed for this Mac." : signed.output)
            }
            let meta = CustomDriver(name: name, kind: inspection.kind, version: inspection.version,
                                    archs: inspection.archs, fileName: fileName, added: Date(),
                                    sourceSHA256: Self.sha256(dylib))
            try JSONEncoder.pretty.encode(meta).write(to: staging.appendingPathComponent("driver.json"))
            // Replacing: the user chose Replace, so the previous copy of this driver goes.
            if fm.fileExists(atPath: folder.path) {
                _ = try fm.replaceItemAt(folder, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: folder)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    private static func askAboutExisting(_ name: String) -> ExistingChoice {
        let alert = NSAlert.themed()
        alert.messageText = "A driver named “\(name)” already exists"
        alert.informativeText = "Replace it with the file you chose, or keep both? Games that use “\(name)” use the replaced file."
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Keep Both")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .replace
        case .alertSecondButtonReturn: return .keepBoth
        default: return .cancel
        }
    }

    private static func sameFiles(existing folder: URL, driver: CustomDriver, dylib: URL, icd: URL?) -> Bool {
        guard driver.fileName == dylib.lastPathComponent, let source = driver.sourceSHA256,
              source == sha256(dylib) else { return false }
        let original = folder.appendingPathComponent("original-icd.json")
        if let icd {
            return sha256(original) == sha256(icd)
        }
        return !FileManager.default.fileExists(atPath: original.path)
    }

    static func sha256(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func siblingICD(of dylib: URL) -> URL? {
        let folder = dylib.deletingLastPathComponent()
        let stem = dylib.deletingPathExtension().lastPathComponent
        let names = ["\(stem)_icd.json", "\(stem).json", "MoltenVK_icd.json", "kosmickrisp_icd.json", "icd.json"]
        return names.map { folder.appendingPathComponent($0) }.first {
            FileManager.default.isReadableFile(atPath: $0.path)
        }
    }

    struct Inspection {
        var kind: String
        var version: String
        var archs: String
    }

    static func inspect(_ dylib: URL) throws -> Inspection {
        guard Shell.run("/usr/bin/file", ["-b", dylib.path]).output.contains("Mach-O") else {
            throw DriverError("That file is not a macOS library.")
        }
        let listed = Shell.run("/usr/bin/lipo", ["-archs", dylib.path]).output
            .split(whereSeparator: \.isWhitespace).map(String.init)
        guard !listed.isEmpty else { throw DriverError("The architectures in that library could not be read.") }
        var ordered = ["arm64", "x86_64"].filter { listed.contains($0) }
        ordered += listed.filter { !ordered.contains($0) }
        let text = Shell.run("/usr/bin/strings", ["-a", "-arch", "arm64", dylib.path]).output
        let molten = text.contains("vkGetMoltenVKConfigurationMVK") || text.contains("MoltenVK")
        let mesa = text.contains("kosmickrisp") || text.contains("KOSMICKRISP") || text.contains("Mesa ")
        let kind = molten ? "MoltenVK" : (mesa ? "KosmicKrisp" : "Vulkan driver")
        var version = ""
        if molten {
            version = firstMatch(#"(?m)^1\.[0-9]+\.[0-9]+$"#, in: text) ?? ""
        } else if mesa {
            version = firstMatch(#"Mesa ([0-9]+\.[0-9]+(?:\.[0-9]+)?)"#, in: text) ?? ""
        }
        return Inspection(kind: kind, version: version, archs: ordered.joined(separator: ", "))
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let index = match.numberOfRanges > 1 ? 1 : 0
        guard let range = Range(match.range(at: index), in: text) else { return nil }
        return String(text[range])
    }
}

/// Small synchronous helper for short tools (file, lipo, codesign). Reads pipes while the tool runs.
enum Shell {
    struct Result { var status: Int32; var output: String }

    static func run(_ tool: String, _ arguments: [String]) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return Result(status: -1, output: error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        return Result(status: process.terminationStatus, output: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

extension JSONDecoder {
    static let iso: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

extension JSONEncoder {
    static let pretty: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
}
