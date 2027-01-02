import Foundation

/// Turns a game's settings into engine arguments.
@MainActor
enum LaunchPlanner {
    enum Plan {
        case ready(LaunchRequest)
        case problem(String)
    }

    /// Choices for one Test Run. Play has none, so it never overrides the game's own settings.
    struct RunOptions: Equatable {
        var display: DisplayMode?
        /// nil: the game's own choice, else Settings'.
        var metalHUD: Bool?
        var detailedLog = false
        /// Run with Trace (debug builds): a preset id of engine/trace-presets.json.
        var trace: String? = nil
        /// Run with Log (debug builds): a preset id of engine/log-presets.json.
        var logRun: String? = nil
        /// Test Run on a virtual monitor: its size ("1280x720").
        var virtualMonitor: String? = nil
    }

    /// `driverOverride` runs once with another driver without changing the game's setting.
    /// `epic` carries Legendary's launch information (exe, login arguments) for Epic games.
    /// `driverLog`: the Vulkan driver's own log output, on for Test Run and off (errors only) for Play.
    static func plan(_ game: Game, driverOverride: DriverChoice? = nil, epic: Stores.EpicLaunch? = nil,
                     drivers: DriverStore? = nil, driverLog: Bool, run: RunOptions? = nil) -> Plan {
        let drivers = drivers ?? .shared
        let choice = driverOverride ?? game.resolvedDriver
        var game = game
        // The store's working folder applies only when its record is this copy's folder.
        var storeFolderIsOurs = false
        if let epic {
            // MGT starts the game from the folder in its own record, never from a store's record somewhere else:
            // the chosen .exe starts when it is there, with the store's login arguments; the
            // store's .exe only when the record's .exe is missing.
            let folder = (epic.gameDirectory ?? epic.exe.deletingLastPathComponent()).standardizedFileURL.path + "/"
            let chosen = game.exeURL?.standardizedFileURL
            if let chosen, FileManager.default.fileExists(atPath: chosen.path) {
                storeFolderIsOurs = chosen.path.hasPrefix(folder)
                if !storeFolderIsOurs {
                    Engine.shared.report("\(game.name): the store's record is \(folder.dropLast()); starting this copy's \(chosen.lastPathComponent)")
                } else if chosen != epic.exe.standardizedFileURL {
                    Engine.shared.report("\(game.name): starting the chosen \(chosen.lastPathComponent) instead of the store's \(epic.exe.lastPathComponent)")
                }
            } else {
                game.exePath = epic.exe.path
                storeFolderIsOurs = true
            }
        }
        // The renderer setting that goes with the chosen graphics (profile renderers); a renderer may also name
        // another program in the same folder.
        let renderer = game.renderer(for: choice)
        if let name = renderer?.exe, let current = game.exeURL, epic == nil || game.builtin == nil {
            let other = current.deletingLastPathComponent().appendingPathComponent(name)
            if other.lastPathComponent.lowercased() != current.lastPathComponent.lowercased() {
                guard FileManager.default.fileExists(atPath: other.path) else {
                    return .problem("The \(renderer?.title ?? "chosen") renderer needs \(name), which is not in the game's folder.")
                }
                if game.builtin == nil { game.exePath = other.path }
            }
        }
        guard let exe = game.exeURL, game.isInstalled else {
            return .problem(game.exePath.isEmpty
                ? "Choose the game's .exe in its settings first."
                : "The executable is not there any more:\n\(game.exePath)\nIs the drive connected?")
        }
        let driver: ResolvedDriver
        do {
            driver = try drivers.resolve(choice)
        } catch {
            return .problem(error.localizedDescription)
        }

        var arguments: [String]
        if game.builtin == .doom2016 && epic == nil {
            // The original DOOM (2016) path: Chroma DLL restore, its own cvars.
            arguments = ["--game", exe.deletingLastPathComponent().path]
            // The game's chosen program (DOOMx64.exe since 2026-11-18), unless a renderer names another.
            if let name = renderer?.exe ?? (exe.lastPathComponent.caseInsensitiveCompare("DOOMx64vk.exe") == .orderedSame ? nil : exe.lastPathComponent) {
                arguments += ["--game-exe", name]
            }
        } else {
            arguments = ["--exe", exe.path]
            if let builtin = game.builtin {
                arguments += ["--profile", builtin.rawValue]
            }
        }
        // Test Run's Run in window, or Play's window mode from More display options.
        if let display = run.map({ $0.display }) ?? game.playDisplay {
            if game.canSetDisplayMode {
                arguments += ["--display", display.engineValue]
            } else if display == .windowed, choice.hasWindowSwitch {
                // No display arguments for this game: DXVK's own switch keeps Direct3D 9 games in a window.
                arguments += ["--env", "DXVK_FORCE_WINDOWED=1"]
            }
        }
        // The HUD in Play and Test Run: the game's own choice (its window, Display), else Settings' switch.
        // A store launcher's own programs never get the HUD (its profile says so); its games get it from their own
        // settings in the setup's per-program settings file (StoreLaunchers).
        if run?.metalHUD ?? game.metalHUD ?? UserDefaults.standard.bool(forKey: "metalHUD"), !StoreLaunchers.hidesHUD(game) {
            arguments.append("--metal-hud")
            // Settings › Games › Metal HUD config file: the user's plist, read at each launch.
            if let file = UserDefaults.standard.string(forKey: MetalHUDFile.key), !file.isEmpty {
                arguments += ["--env", "MGT_METAL_HUD_CONFIG=\(file)"]
            }
        }
        if run?.detailedLog == true { arguments.append("--detailed-log") }
        if AppUpdate.isDebug, let trace = run?.trace, !trace.isEmpty { arguments += ["--trace", trace] }
        if AppUpdate.isDebug, let preset = run?.logRun, !preset.isEmpty { arguments += ["--log-run", preset] }
        arguments += driver.engineArguments
        arguments += ["--driver-log", driverLog ? "on" : "off"]
        arguments += ["--launch-title", game.name.isEmpty ? exe.deletingPathExtension().lastPathComponent : game.name]
        // Values that may start with a dash ("-dx11") go as --option=value, or the engine reads them as its own options.
        let extra = [renderer?.arguments ?? "", game.launchArguments]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
        if !extra.isEmpty { arguments.append("--exe-args=\(extra)") }
        if storeFolderIsOurs, let working = epic?.workingDirectory { arguments += ["--workdir", working.path] }
        // Amazon's DRM variables (entitlement and product ids, the SDK folder), sorted so the log reads the same each time.
        for (name, value) in (epic?.environment ?? [:]).sorted(by: { $0.key < $1.key }) { arguments += ["--env", "\(name)=\(value)"] }
        // Profile variables (only with their driver) and the user's own; launch.py logs them.
        GameInstaller.placeSetupFiles(for: game)
        var variables = effectiveEnvironment(game, driver: choice, create: true)
        if let scale = game.metalFXScale, choice.isMullion || choice.countsAsMGTDXMT {
            // MetalFX spatial upscaling on the driver's swapchain: the game's resolution times the factor. Put in front of
            // the list (DXMT_CONFIG, MULLION_CONFIG) made of the profile's, the Windows PC's and the user's items, which keep theirs.
            let name = choice.isMullion ? "MULLION" : "DXMT"
            variables.append(("\(name)_METALFX_SPATIAL_SWAPCHAIN", "1"))
            let factor = "d3d11.metalSpatialUpscaleFactor=\(scale)"
            if let index = variables.firstIndex(where: { $0.0 == "\(name)_CONFIG" }) {
                variables[index].1 = variables[index].1.isEmpty ? factor : "\(factor);\(variables[index].1)"
            } else {
                variables.append(("\(name)_CONFIG", factor))
            }
        }
        if let scale = game.metalFXScale, choice == .kosmicKrispDetroit, !variables.contains(where: { $0.0 == "MGT_KK_METALFX" }) {
            // The same on this driver's Vulkan swapchain. One typed in Variables wins.
            variables.append(("MGT_KK_METALFX", "\(scale)"))
        }
        GraphicsOption.apply(to: &variables, for: game, driver: choice)
        HideWine.apply(to: &variables, for: game)
        if HideWine.isOffered(for: game), game.hideWine == nil { arguments.append("--hide-wine") }
        // Never by itself where anti-cheat is known; launch.py looks beside the program too.
        if AntiCheat.isKnown(for: game) { arguments.append("--keep-wine-visible") }
        if let shown = WindowsPCStore.shared.logName(for: game) {
            // Only for the launch log: which Windows PC this launch shows the game.
            variables.append(("MGT_WINDOWS_PC", shown))
        }
        // MGT_HIDEFILE names files of the game's folder: our Wine needs that folder. Without one launch.py takes the .exe's.
        if variables.contains(where: { $0.0 == "MGT_HIDEFILE" }), !variables.contains(where: { $0.0 == "MGT_HIDEFILE_FOLDER" }),
           let folder = Self.wholeFolder(of: game, exe: exe) {
            variables.append(("MGT_HIDEFILE_FOLDER", folder))
        }
        for (name, value) in variables {
            arguments += ["--env", "\(name)=\(value)"]
        }
        // A driver with an offline build of its graphics: its store's place, after the user's variables (a custom
        // MGT_GRAPHICS_DIR there names the folder that holds the drivers' builds; the driver gets its own one in it).
        if OfflineShaderBuild.driverKind(choice) != nil, let store = OfflineShaderBuild.storeURL(game, driver: choice) {
            arguments += ["--env", "MGT_GRAPHICS_DIR=\(store.path)"]
        }
        if game.nvidiaDLSS && choice.hasDLSS {
            arguments.append("--nvidia-dlss")
        }
        if Translator.isCrossArchitecture(game) { arguments += ["--translator", Translator.crossArchitecture] }
        let overrides = game.dllOverrides.trimmingCharacters(in: .whitespacesAndNewlines)
        if !overrides.isEmpty { arguments.append("--dll-overrides=\(overrides)") }
        if let display = GameDisplay.value(for: game) { arguments += ["--env", "\(GameDisplay.variable)=\(display)"] }
        if let monitor = run?.virtualMonitor {
            // Without Hi Res (its pixels would make the window half as large) and without taking over the display.
            arguments += ["--virtual-monitor", monitor]
        } else {
            if game.hiResDisplay { arguments.append("--hi-res") }
            if game.fullscreenTakeover { arguments.append("--capture-displays") }
        }
        // Nothing for a launcher's game that is known to be 64-bit: a saved choice can be from its launcher's program.
        if game.largeAddressAware, GameNotes.shared.note(for: game)?.is64Bit != true { arguments += ["--env", "WINE_LARGE_ADDRESS_AWARE=1"] }
        // After the user's variables, so the switch wins over a WINEMSYNC typed in the environment list. Not for a game
        // that joins its launcher's session: the session's server and every program in it must agree, so the
        // launcher's own setting decides (a game's old value stays saved, unused).
        if game.msyncOff && game.startsThrough == nil { arguments += ["--env", "WINEMSYNC=0"] }
        if game.mtld3dCacheOff && choice.isMTLd3D { arguments += ["--env", "MGT_MTLD3D_SHADER_CACHE=0"] }
        arguments += ShaderCaches.arguments(for: game, choice: choice, exe: exe)
        // Debug builds: a Wine chosen in the game window that has its own setup runs the game there, as it is.
        let ownSetup = WineRuntimes.debugSetup(for: game)
        let runPrefix = ownSetup?.url ?? game.prefixURL
        arguments += ["--prefix", runPrefix.path]
        if ownSetup == nil {
            // This game's Windows version for its program only ("" takes out one written before), and its machine
            // name for the Wine session it starts (the default MGT-PC needs no argument).
            arguments += ["--app-windows-version", game.windowsVersion ?? ""]
            // A launcher's game: also for its main program, which the tile's starter is not.
            if let program = game.launcherProgram.map({ URL(fileURLWithPath: $0).lastPathComponent }), !program.isEmpty,
               program.caseInsensitiveCompare(exe.lastPathComponent) != .orderedSame {
                arguments += ["--app-windows-version-program", program]
            }
            if let name = game.machineName.flatMap(WindowsPCStore.machineName), name != WindowsPCStore.defaultMachineName {
                arguments += ["--machine-name", name]
            }
        }
        if ownSetup != nil {
            // launch.py changes nothing in that setup (no runtimes, Windows version, DLSS files, controller entries).
            arguments.append("--setup-as-is")
        } else if let setup = game.wineSetup {
            // A custom setup: its type decides the runtimes, and it reports the Windows version chosen for it.
            if setup.isMissing {
                return .problem("The Wine setup “\(setup.displayName)” is not found at \(setup.url.path). If it is on an external drive, connect it.")
            }
            if setup.type.dependencies != "basic" { arguments += ["--gog-dependencies", setup.type.dependencies] }
            arguments += ["--windows-version", setup.windowsVersion.rawValue]
        } else if game.prefixKind != .newer {
            // Older games get Microsoft's runtimes too; in the newer games prefix those would change other games.
            arguments += ["--gog-dependencies", "full"]
        }
        var environment: [String: String] = [:]
        if let epic, !epic.arguments.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: epic.arguments),
           let json = String(data: data, encoding: .utf8) {
            environment["MGT_SECRET_ARGS"] = json
        }

        return .ready(LaunchRequest(
            gameID: game.id,
            title: game.name.isEmpty ? exe.deletingPathExtension().lastPathComponent : game.name,
            arguments: arguments,
            driverName: driver.name,
            customDriver: choice.isCustom,
            watchDoomCrash: game.builtin == .doom2016,
            exeName: exe.lastPathComponent,
            prefixPath: runPrefix.path,
            folderExeNames: Self.folderExes(exe),
            gameFolders: RunWindows.folders(exe: exe, installFolder: game.installFolder, prefix: runPrefix.path),
            environment: environment
        ))
    }

    /// The game's whole folder: a launcher's game's recorded one, or the install folder the .exe is in.
    private static func wholeFolder(of game: Game, exe: URL) -> String? {
        if let recorded = StoreLaunchers.recordedFolder(of: game) { return recorded }
        guard let folder = game.installFolder, !folder.isEmpty, exe.path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/") else { return nil }
        return folder
    }

    /// The game folder's .exe files as Wine shows them in `ps` (drive letter left out): "\\volumes\\games\\fnv\\falloutnv.exe".
    private static func folderExes(_ exe: URL) -> Set<String> {
        let folder = exe.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let windowsFolder = folder.path.replacingOccurrences(of: "/", with: "\\").lowercased()
        return Set(names.filter { $0.lowercased().hasSuffix(".exe") && !$0.lowercased().hasPrefix("unins") }
            .map { windowsFolder + "\\" + $0.lowercased() })
    }

    /// Variables for this run: the profile's (filtered by driver, templates filled in), then the
    /// game's own extra variables, which win on a name clash.
    static func effectiveEnvironment(_ game: Game, driver: DriverChoice, create: Bool = false) -> [(String, String)] {
        var result: [(String, String)] = []
        for variable in profileEnvironment(game, driver: driver, create: create) {
            result.append((variable.name, variable.value))
        }
        // The Windows PC after the profile's variables and before the game's own, which win for the values they name.
        // MGT_CALL_LOG is the debug builds' "Log calls" switch; a release build has no switch, so one left on in a debug
        // build writes nothing there (MGT_CALL_LOG_DIR, set by hand, still works).
        var own = game.extraEnvironment
        if !AppUpdate.isDebug { own.removeValue(forKey: "MGT_CALL_LOG") }
        return WindowsPCStore.shared.launch(for: game, driver: driver).variables(profile: result, own: own)
    }

    /// The profile's variables that apply with `driver`, with {gameFolder} and {setupCache} filled in.
    static func profileEnvironment(_ game: Game, driver: DriverChoice, create: Bool = false) -> [ProfileVariable] {
        guard let profile = GameLibrary.shared.profile(for: game) else { return [] }
        let folder = game.exeURL?.deletingLastPathComponent().path ?? ""
        return (profile.environment ?? []).compactMap { variable in
            if let when = variable.whenDriver, when != driver.profileRuleName { return nil }
            if let store = variable.whenStore, store != game.source.store?.rawValue { return nil }
            if game.optionalPartsOff, profile.optionalParts?.variables.contains(variable.name) == true { return nil }
            if game.profileVariablesOff.contains(variable.name) { return nil }
            if let version = variable.whenGameVersion, GameInstaller.installedVersion(of: game) != version { return nil }
            var value = variable.value.replacingOccurrences(of: "{gameFolder}", with: folder)
            // The folder of this driver's build next to the game (games with an offline build of their graphics).
            if value.contains("{graphicsStore}") {
                guard let store = OfflineShaderBuild.storeURL(game, driver: driver) else { return nil }
                value = value.replacingOccurrences(of: "{graphicsStore}", with: store.path + "/")
            }
            value = value.replacingOccurrences(of: "{resourcesWindows}",
                                               with: "Z:" + Paths.resources.path.replacingOccurrences(of: "/", with: "\\"))
            value = value.replacingOccurrences(of: "{resources}", with: Paths.resources.path)
            if value.contains("{setupCache}") {
                let cache = game.prefixURL.appendingPathComponent("MGT-DriverCache.noindex", isDirectory: true)
                if create { try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true) }
                value = value.replacingOccurrences(of: "{setupCache}", with: cache.path)
            }
            return ProfileVariable(name: variable.name, value: value, whenDriver: variable.whenDriver, whenStore: variable.whenStore)
        }
    }
}
