import AppKit
import SwiftUI

// MARK: New Wine Setup…

/// Name, type (64-bit / 32-bit / Plain Wine), Windows version and location; Create lists the setup and builds it now.
/// From a game window (`game` set) the name is the game's and the type follows its .exe; `onCreated` gets the setup.
struct NewWineSetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var engine = Engine.shared
    var game: Game?
    var onCreated: (WineSetup) -> Void

    @State private var name = ""
    @State private var type: WineSetupType = .games64
    @State private var version: WindowsVersion = .win10
    @State private var parent = WineSetupStore.defaultParent
    @State private var started = false
    @State private var refused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Wine Setup").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
            VStack(alignment: .leading, spacing: 4) {
                FieldCaption(title: "Name", format: "shown in the menus as “Name · \(version.short)”")
                TextField("", text: $name).textFieldStyle(.mgt).accessibilityLabel("Name")
                    .onChange(of: name) { _, new in
                        let allowed = WineSetupStore.allowedName(new)
                        if allowed != new { name = allowed; refused = true }
                    }
                if refused {
                    Text("A name can't contain \\ / : * ? \" < > | or start with a dot.")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
                if let problem {
                    Text(problem).font(.system(size: 11)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                FieldCaption(title: "Set up for", format: "both run 32- and 64-bit programs; this decides which runtimes are installed")
                Picker("Set up for", selection: $type) {
                    ForEach(WineSetupType.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .focusEffectDisabled()
                Text(type.detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                FieldCaption(title: "Windows version", format: "what Windows the games see")
                Picker("Windows version", selection: $version) {
                    ForEach(WindowsVersion.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .focusEffectDisabled()
            }
            VStack(alignment: .leading, spacing: 4) {
                FieldCaption(title: "Location", format: "a folder named after the setup is made here")
                HStack(spacing: 8) {
                    Text(parent.path).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose…", action: chooseParent).buttonStyle(QuietButtonStyle()).focusEffectDisabled()
                        .help("Choose another folder, for example on an external drive")
                }
            }
            HStack {
                if started {
                    ProgressView().controlSize(.small)
                    Text(engine.status).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
                    .focusEffectDisabled().disabled(started)
                Button("Create", action: create).buttonStyle(EmberButtonStyle()).keyboardShortcut(.defaultAction)
                    .focusEffectDisabled().disabled(started || engine.isBusy || problem != nil)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background(Theme.background)
        .onAppear(perform: setDefaults)
        .onChange(of: type) { _, new in version = new.defaultVersion }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Why Create is off: no name, a taken name, or a folder of that name already at the location.
    private var problem: String? {
        if trimmedName.isEmpty { return "Enter a name." }
        if WineSetupStore.shared.nameTaken(trimmedName) {
            return "A Wine setup named “\(trimmedName)” already exists. Choose another name."
        }
        let folder = WineSetupStore.folder(named: trimmedName, in: parent)
        if FileManager.default.fileExists(atPath: folder.path) {
            return "A folder named “\(folder.lastPathComponent)” already exists here. Choose another name or location."
        }
        return nil
    }

    private func setDefaults() {
        let store = WineSetupStore.shared
        if let game, !game.name.isEmpty {
            name = WineSetupStore.allowedName(game.name)   // "Half-Life: Source" -> "Half-Life Source"
            if !game.startsByLauncherLink, let exe = game.exeURL, ExeInspector.inspect(exe)?.is64Bit == false { type = .games32 }
        } else {
            name = store.nextGenericName()
        }
        version = type.defaultVersion
    }

    private func chooseParent() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose where the Wine setup's folder goes."
        if panel.runModal() == .OK, let url = panel.url { parent = url }
    }

    private func create() {
        let store = WineSetupStore.shared
        guard problem == nil else { return }
        let folder = WineSetupStore.folder(named: trimmedName, in: parent)
        let setup = WineSetup(name: trimmedName, folder: folder.path, type: type, windowsVersion: version)
        started = true
        WindowsSetupActions.create(setup) { _ in
            // Listed either way: a setup that didn't finish is completed by its first launch.
            if store.setup(setup.id) != nil { onCreated(setup) }
            dismiss()
        }
    }
}

// MARK: Remove Wine Setup…

/// Lists the games installed inside the setup (their files go with it) and the games using it with files elsewhere
/// (their files stay); all of them leave the library. Open C Drive and the personal-files backup come before Remove.
struct RemoveWineSetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = GameLibrary.shared
    var setup: WineSetup

    private enum BackupState: Equatable { case idle, measuring, confirm(Int64), working, done(URL), failed(String) }
    @State private var backup: BackupState = .idle

    private var users: [Game] {
        library.profiles.filter { library.isChecked($0.id) && $0.prefixChoice == .custom && $0.wineSetupID == setup.id }
    }
    private func isInside(_ game: Game) -> Bool {
        setup.url.containsFile(game.exePath)
    }

    var body: some View {
        let inside = users.filter(isInside), elsewhere = users.filter { !isInside($0) }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 22)).foregroundStyle(Theme.warning)
                Text("Remove “\(setup.displayName)”?").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
            }
            if !inside.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(inside.count) \(inside.count == 1 ? "game is" : "games are") installed inside it. \(inside.count == 1 ? "Its" : "Their") files will be deleted:")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(.red)
                    Text(inside.map(\.name).sorted().joined(separator: ", ")).font(.system(size: 12)).foregroundStyle(Theme.text)
                }
            }
            if !elsewhere.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(elsewhere.count) \(elsewhere.count == 1 ? "game uses" : "games use") it with files elsewhere. \(elsewhere.count == 1 ? "Its" : "Their") files stay:")
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
                    Text(elsewhere.map(\.name).sorted().joined(separator: ", ")).font(.system(size: 12)).foregroundStyle(Theme.text)
                }
            }
            Text((users.isEmpty ? "No game in your library uses it. " : users.count == 1 ? "The game leaves the library; add it again to use another Wine setup. " : "All of them leave the library; add them again to use another Wine setup. ")
                 + "Saves and settings stored in this setup go with it; saves in Documents are on your Mac and stay. "
                 + "The setup goes to the Trash.")
                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            backupLine
            HStack(spacing: 8) {
                Button("Open C Drive") { WindowsSetupActions.openCDrive(setup.url) }
                    .buttonStyle(QuietButtonStyle()).focusEffectDisabled()
                    .help("Opens the setup in Finder, to copy anything you want to keep first")
                if backup == .idle || isFailed {
                    Button("Back Up Personal Files…", action: measure)
                        .buttonStyle(QuietButtonStyle()).focusEffectDisabled()
                        .help("Zips the setup's AppData, Saved Games and Public Documents, without caches and logs")
                }
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction).focusEffectDisabled()
                Button("Remove Wine Setup") { remove(users) }
                    .buttonStyle(QuietButtonStyle(destructive: true)).focusEffectDisabled()
                    .disabled(backup == .measuring || backup == .working)
            }
        }
        .padding(20)
        .frame(width: 560)
        .background(Theme.background)
    }

    private var isFailed: Bool { if case .failed = backup { return true }; return false }

    @ViewBuilder private var backupLine: some View {
        switch backup {
        case .idle:
            EmptyView()
        case .measuring:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Measuring personal files…").font(.system(size: 12)) }
        case .confirm(let bytes):
            VStack(alignment: .leading, spacing: 6) {
                Text("About \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)): AppData, Saved Games and Public Documents (caches and logs left out).")
                    .font(.system(size: 12)).foregroundStyle(Theme.text)
                Text("Not included: ProgramData (open the C drive to copy anything from it yourself). Saves in Documents are on your Mac.")
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                HStack {
                    Button("Back Up", action: runBackup).buttonStyle(EmberButtonStyle(prominent: false)).focusEffectDisabled()
                    Button("Don't Back Up") { backup = .idle }.buttonStyle(QuietButtonStyle()).focusEffectDisabled()
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.text.opacity(0.05)))
        case .working:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Backing up personal files…").font(.system(size: 12)) }
        case .done(let zip):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Backed up to \(zip.lastPathComponent). Restore by hand: unzip it into a setup's C drive, users folder.")
                    .font(.system(size: 12)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([zip]) }
                    .buttonStyle(QuietButtonStyle()).focusEffectDisabled()
            }
        case .failed(let message):
            Text("The backup did not finish: \(message)").font(.system(size: 12)).foregroundStyle(.red)
        }
    }

    private func measure() {
        backup = .measuring
        let url = setup.url
        Task.detached {
            let bytes = PersonalFiles.collect(in: url).bytes
            await MainActor.run { backup = .confirm(bytes) }
        }
    }

    private func runBackup() {
        backup = .working
        let setup = setup
        Task.detached {
            let result = PersonalFiles.backUp(setup)
            await MainActor.run {
                switch result {
                case .success(let zip):
                    backup = .done(zip)
                    Engine.shared.report("Wine setups: personal files of \(setup.displayName) backed up to \(zip.path)")
                case .failure(let error):
                    backup = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func remove(_ users: [Game]) {
        if SeparateSetups.inUse(setup.url) {
            Alerts.show("This Wine setup is in use", "Quit the game or installer running in it first.")
            return
        }
        // Games installed inside the setup go with it: they leave the library, definitions included.
        for game in users { library.removeFromLibrary(game.id) }
        if FileManager.default.fileExists(atPath: setup.url.path) {
            Launcher.shared.trash(setup.url, what: "The Wine setup “\(setup.displayName)”")
        }
        WineSetupStore.shared.remove(setup.id)
        Engine.shared.status = "Removed “\(setup.displayName)”" + (users.isEmpty ? "." : "; \(users.count) \(users.count == 1 ? "game" : "games") left the library.")
        dismiss()
    }
}

// MARK: Personal files backup

/// The parts of a setup where Windows keeps per-user saves and settings, without caches, logs and the links to the
/// Mac's own folders (Documents and the like are on the Mac already). ProgramData is left out: anything goes there.
enum PersonalFiles {
    /// Folder names skipped anywhere (compared without case); names ending in "cache" are skipped too.
    static let skippedNames: Set<String> = ["temp", "tmp", "caches", "crashdumps", "crashes", "crashreportclient", "logs",
                                            "epicgameslauncher"]
    /// Paths skipped below the user folder.
    static let skippedPaths: Set<String> = ["appdata/local/microsoft"]

    struct Found { var files: [String]; var bytes: Int64 }

    /// Paths relative to drive_c, and their total size.
    static func collect(in setup: URL) -> Found {
        let driveC = setup.appendingPathComponent("drive_c", isDirectory: true)
        let users = driveC.appendingPathComponent("users", isDirectory: true)
        let own = WindowsUser.name(in: setup).flatMap { FileManager.default.fileExists(atPath: users.appendingPathComponent($0).path) ? $0 : nil }
        var roots: [(String, String)] = []   // (path below drive_c, path below the user folder for skippedPaths)
        if let own {
            roots.append(("users/\(own)/AppData", "appdata"))
            roots.append(("users/\(own)/Saved Games", "saved games"))
        }
        roots.append(("users/Public/Documents", "public documents"))
        var found = Found(files: [], bytes: 0)
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .totalFileAllocatedSizeKey]
        for (relative, userRelative) in roots {
            let root = driveC.appendingPathComponent(relative, isDirectory: true)
            guard let values = try? root.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink != true,
                  let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [], errorHandler: nil)
            else { continue }
            let rootPath = root.standardizedFileURL.path
            for case let url as URL in items {
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
                if values.isSymbolicLink == true {
                    items.skipDescendants()
                    continue
                }
                let below = String(url.standardizedFileURL.path.dropFirst(rootPath.count + 1))
                if values.isDirectory == true {
                    let name = url.lastPathComponent.lowercased()
                    if skippedNames.contains(name) || name.hasSuffix("cache")
                        || skippedPaths.contains("\(userRelative)/\(below.lowercased())") {
                        items.skipDescendants()
                    }
                    continue
                }
                found.files.append("\(relative)/\(below)")
                found.bytes += Int64(values.totalFileAllocatedSize ?? 0)
            }
        }
        return found
    }

    /// Zips the personal files into Backups/Wine Setups/<name> – <date>.zip.
    static func backUp(_ setup: WineSetup) -> Result<URL, Error> {
        let found = collect(in: setup.url)
        guard !found.files.isEmpty else { return .failure(DriverError("No personal files were found in this setup.")) }
        let folder = Paths.backups.appendingPathComponent("Wine Setups", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let stamp = DateFormatter()
            stamp.dateFormat = "yyyy-MM-dd HH.mm"
            let safe = setup.displayName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            let zip = folder.appendingPathComponent("\(safe) – \(stamp.string(from: Date())).zip")
            let list = FileManager.default.temporaryDirectory.appendingPathComponent("mgt-backup-\(UUID().uuidString).txt")
            try found.files.joined(separator: "\n").write(to: list, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: list) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            process.arguments = ["-q", "-y", "-@", zip.path]
            process.currentDirectoryURL = setup.url.appendingPathComponent("drive_c", isDirectory: true)
            process.standardInput = try FileHandle(forReadingFrom: list)
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: zip)
                return .failure(DriverError("zip exited \(process.terminationStatus)."))
            }
            return .success(zip)
        } catch {
            return .failure(error)
        }
    }
}
