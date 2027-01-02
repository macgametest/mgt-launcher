import Foundation

// MARK: More than one option in a profile

/// One way a game runs, in its profile (BundledProfile.options, the recommended one first): its graphics and what goes with
/// them. What an option leaves out is the profile's own value; an empty text takes the profile's value away.
struct ProfileOption: Codable, Identifiable, Hashable {
    var id: String
    /// Only when two options have the same graphics ("D3DMetal, smoother videos"); else the graphics' name is shown.
    var title: String?
    var driver: DefaultDriverRule
    var translator: String?
    var windowsPC: String?
    var windowsVersion: String?
    var machineName: String?
    var nvidiaDLSS: Bool?
    var launchArguments: String?
    /// Added to the profile's variables; one with the same name takes its place.
    var environment: [ProfileVariable]?
    /// One short line for the Graphics menu.
    var note: String?
    /// The first build this option runs on.
    var minBuild: Int?
}

/// The settings a game takes over from its profile when it is linked to one, as they were then: a value the user has not
/// changed since follows the profile. (Graphics, translator and variables are never copied: they are read from the profile.)
struct ProfileValues: Codable, Equatable {
    /// nil: not followed (a store launcher decides its games' window and arguments).
    var displayMode: DisplayMode? = .windowed
    var launchArguments: String? = ""
    var windowsPC: String?
    var windowsVersion: String?
    var machineName: String?
    var nvidiaDLSS = false
    var largeAddressAware = false
}

extension BundledProfile {
    /// The option a game uses. Automatic: the first that runs on this build. Chosen graphics: the option with them (`id`
    /// picks one when several have them); graphics no option names get the first one's other settings.
    func option(driver: DriverChoice, id: String? = nil, build: Int = ProfileStore.build) -> ProfileOption? {
        guard let options, let first = options.first else { return nil }
        let runs = { (option: ProfileOption) in (option.minBuild ?? 0) <= build }
        let recommended = options.first(where: runs) ?? first
        guard driver != .automatic else { return recommended }
        let same = options.filter { $0.driver.choice == driver }
        return same.first { $0.id == id } ?? same.first(where: runs) ?? same.first ?? recommended
    }

    /// The profile with one option's settings in place of its own.
    func with(_ option: ProfileOption?) -> BundledProfile {
        guard let option else { return self }
        var profile = self
        func put(_ value: String?, _ key: WritableKeyPath<BundledProfile, String?>) {
            if let value { profile[keyPath: key] = value.isEmpty ? nil : value }
        }
        profile.defaultDriver = option.driver
        put(option.translator, \.translator)
        put(option.windowsPC, \.windowsPC)
        put(option.windowsVersion, \.windowsVersion)
        put(option.machineName, \.machineName)
        if let dlss = option.nvidiaDLSS { profile.nvidiaDLSS = dlss }
        if let arguments = option.launchArguments { profile.launchArguments = arguments }
        if let own = option.environment {
            let names = Set(own.map(\.name))
            profile.environment = (environment ?? []).filter { !names.contains($0.name) } + own
        }
        if let build = option.minBuild { profile.minBuild = max(build, minBuild ?? 0) }
        return profile
    }

    func forGame(_ game: Game) -> BundledProfile {
        options == nil ? self : with(option(driver: game.driver, id: game.profileOption))
    }

    /// What a game takes over from it.
    func values(for game: Game) -> ProfileValues {
        ProfileValues(displayMode: game.startsThrough == nil ? displayMode : nil, launchArguments: game.startsThrough == nil ? launchArguments : nil,
                      windowsPC: windowsPC, windowsVersion: windowsVersion, machineName: machineName,
                      nvidiaDLSS: nvidiaDLSS ?? false, largeAddressAware: largeAddressAware ?? false)
    }

    /// The build it needs when this one is older.
    var missingBuild: Int? { minBuild.flatMap { $0 > ProfileStore.build ? $0 : nil } }
    /// The build it runs better with when this one is older.
    var betterBuild: Int? { missingBuild == nil ? betterWith.flatMap { $0 > ProfileStore.build ? $0 : nil } : nil }

    /// Made of parts that are in the app (a launcher's installer, a driver or files of its own): never for another game's
    /// program, and never from outside the app.
    var needsAppParts: Bool {
        installer != nil || setupSystemFiles != nil || offlineShaderBuild != nil || optionalParts != nil
    }
}

extension Game {
    /// Takes `new` in place of `old` in every setting that still has the old value: the user's own changes stay.
    mutating func take(_ new: ProfileValues, from old: ProfileValues) {
        if let was = old.displayMode, let now = new.displayMode, displayMode == was { displayMode = now }
        if let was = old.launchArguments, let now = new.launchArguments, launchArguments == was { launchArguments = now }
        if windowsPC == old.windowsPC { windowsPC = new.windowsPC }
        if windowsVersion == old.windowsVersion { windowsVersion = new.windowsVersion }
        if machineName == old.machineName { machineName = new.machineName }
        if nvidiaDLSS == old.nvidiaDLSS { nvidiaDLSS = new.nvidiaDLSS }
        if largeAddressAware == old.largeAddressAware { largeAddressAware = new.largeAddressAware }
    }

    /// The Graphics menu: other graphics bring what goes with them in the game's profile (translator, PC, arguments,
    /// variables). `option` only when several options have the same graphics.
    @MainActor mutating func chooseGraphics(_ choice: DriverChoice, option: String? = nil) {
        let library = GameLibrary.shared
        let before = library.profile(for: self)?.values(for: self)
        (driver, profileOption) = (choice, option)
        guard let before, let after = library.profile(for: self)?.values(for: self) else { return }
        take(after, from: profileValues ?? before)
        if basedOn != nil { profileValues = after }
    }
}

// MARK: Where the profiles come from

/// Every game profile the app uses. Three places, the later one wins for a game: the app's own files; a pack in the data
/// folder (Library/Profiles/Online/profiles.json, made by app/scripts/profiles.py); in debug builds the profiles saved on this
/// Mac (Library/Profiles/Local, Save as Profile). A profile that can't be read is left out and named, never the others.
enum ProfileStore {
    struct Loaded {
        var profiles: [BundledProfile] = []
        /// Profile id → where it is from, for those that are not the app's own.
        var origins: [String: Origin] = [:]
        var problems: [String] = []
        /// The number of the pack in use; 0: the app's own profiles.
        var number = 0
    }
    enum Origin: String { case pack, thisMac }

    /// What a pack holds beside its profiles. `format`: a newer one is not read by this app.
    static let format = 1

    /// This app's build; a copy without a number counts as the newest.
    static let build = Int(AppUpdate.build) ?? .max

    static var shipped: URL { Paths.resources.appendingPathComponent("Profiles", isDirectory: true) }

    /// A pack has no signature yet, so only debug builds read one.
    static func load() -> Loaded {
        load(shipped: shipped, pack: AppUpdate.isDebug ? Paths.onlineProfiles : nil,
             local: AppUpdate.isDebug ? Paths.localProfiles : nil,
             rules: ProfileRules.read(Paths.resources.appendingPathComponent("ProfileRules.json")))
    }

    static func load(shipped: URL, pack: URL?, local: URL?, rules: ProfileRules?) -> Loaded {
        var result = Loaded()
        var byID: [String: BundledProfile] = [:]
        for file in files(shipped) {
            switch decode(file) {
            case .success(let profile): byID[profile.id] = profile
            case .failure(let why): result.problems.append("The game profile \(file.lastPathComponent) could not be read and is left out: \(why)")
            }
        }
        if let pack, let data = try? Data(contentsOf: pack) {
            take(pack: data, over: shippedNumber(shipped), rules: rules, into: &byID, &result)
        }
        for file in local.map(files) ?? [] {
            switch decode(file) {
            case .success(let profile):
                // One that came into the app or a pack later, and was changed since, is newer than this Mac's.
                if let other = byID[profile.id]?.updated, let own = profile.updated, other > own { continue }
                byID[profile.id] = profile
                result.origins[profile.id] = .thisMac
            case .failure(let why): result.problems.append("Your game profile \(file.lastPathComponent) could not be read and is left out: \(why)")
            }
        }
        result.profiles = byID.values.sorted { $0.order != $1.order ? $0.order < $1.order : $0.id < $1.id }
        return result
    }

    private static func take(pack data: Data, over own: Int, rules: ProfileRules?, into byID: inout [String: BundledProfile], _ result: inout Loaded) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let version = object["format"] as? Int,
              let number = object["number"] as? Int, let list = object["profiles"] as? [[String: Any]] else {
            result.problems.append("The downloaded game profiles are damaged; the app's own are used.")
            return
        }
        guard version <= format, let rules else {
            result.problems.append("The downloaded game profiles need a newer MGT Launcher; the app's own are used.")
            return
        }
        // An app newer than the pack brings newer profiles itself.
        guard number >= own else { return }
        result.number = number
        for entry in list {
            let name = entry["name"] as? String ?? entry["id"] as? String ?? "without a name"
            if let problem = rules.problem(entry) {
                result.problems.append("The downloaded profile \(name) is left out: it \(problem).")
                continue
            }
            guard let text = try? JSONSerialization.data(withJSONObject: entry) else { continue }
            switch decode(text) {
            case .success(let profile):
                // A profile with parts of the app comes with the app only.
                if byID[profile.id]?.needsAppParts == true { continue }
                byID[profile.id] = profile
                result.origins[profile.id] = .pack
            case .failure(let why): result.problems.append("The downloaded profile \(name) could not be read and is left out: \(why)")
            }
        }
    }

    /// The number the app's own profiles have (build_app.sh writes it beside them).
    static func shippedNumber(_ folder: URL) -> Int {
        (try? String(contentsOf: folder.appendingPathComponent("number"), encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
    }

    private static func files(_ folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private struct Failure: Error, CustomStringConvertible { var description: String }

    private static func decode(_ file: URL) -> Result<BundledProfile, Failure> {
        guard let data = try? Data(contentsOf: file) else { return .failure(Failure(description: "the file could not be opened")) }
        return decode(data)
    }

    private static func decode(_ data: Data) -> Result<BundledProfile, Failure> {
        do { return .success(try JSONDecoder().decode(BundledProfile.self, from: data)) } catch let error as DecodingError {
            switch error {
            case .keyNotFound(let key, _): return .failure(Failure(description: "“\(key.stringValue)” is missing"))
            case .typeMismatch(_, let place), .valueNotFound(_, let place), .dataCorrupted(let place):
                let field = place.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: " › ")
                return .failure(Failure(description: field.isEmpty ? "it is not a profile" : "“\(field)” has a value this app doesn't know"))
            @unknown default: return .failure(Failure(description: "it is not a profile"))
            }
        } catch { return .failure(Failure(description: "it is not a profile")) }
    }
}

/// What a profile from outside the app may hold (resources/ProfileRules.json, also read by app/scripts/profiles.py): settings
/// only, nothing that starts or loads a program.
struct ProfileRules {
    var fields: Set<String>
    var variables: Set<String>

    static func read(_ file: URL) -> ProfileRules? {
        guard let data = try? Data(contentsOf: file), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fields = object["fields"] as? [String], let variables = object["variables"] as? [String] else { return nil }
        return ProfileRules(fields: Set(fields), variables: Set(variables))
    }

    /// Why the profile is refused ("sets X, which is not allowed"); nil when it may be used.
    func problem(_ profile: [String: Any]) -> String? {
        if let extra = Set(profile.keys).subtracting(fields).sorted().first { return "sets “\(extra)”, which only the app may" }
        for part in [profile] + (profile["options"] as? [[String: Any]] ?? []) {
            for variable in part["environment"] as? [[String: Any]] ?? [] {
                guard let name = variable["name"] as? String, let value = variable["value"] as? String else { return "has a variable without a name or value" }
                if !variables.contains(name) { return "sets \(name), which only the app may" }
                if value.contains("{") { return "names a place of this Mac in \(name)" }
                if name == "WINEDLLOVERRIDES", !Self.onlyWinesOwn(value) { return "loads other DLLs with WINEDLLOVERRIDES" }
            }
        }
        return nil
    }

    /// Each DLL is switched off ("x=", "x=d") or Wine's own ("x=b").
    static func onlyWinesOwn(_ overrides: String) -> Bool {
        overrides.split(separator: ";").allSatisfy { part in
            guard let equal = part.firstIndex(of: "=") else { return false }
            return ["", "b", "d"].contains(part[part.index(after: equal)...].trimmingCharacters(in: .whitespaces))
        }
    }
}
