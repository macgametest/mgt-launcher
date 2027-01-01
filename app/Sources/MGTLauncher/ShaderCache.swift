import AppKit
import Foundation

/// Apple's Metal compiler for the offline build of a game's graphics (OfflineShaderBuild): whether it works, where
/// Xcode is, and the download of the Metal Toolchain; and the progress a build shows on the game's tile.
@MainActor
final class ShaderCache: ObservableObject {
    static let shared = ShaderCache()

    /// Build progress per game id (0…100).
    @Published private(set) var building: [String: Double] = [:]
    @Published private(set) var buildText: [String: String] = [:]
    @Published private(set) var downloadingToolchain = false
    /// While Apple's tool downloads: when it started and the last line it printed.
    @Published private(set) var toolchainStarted: Date?
    @Published private(set) var toolchainLastLine = ""
    /// Downloaded share, from Apple's "Downloading... (420 MB of 838.9 MB downloaded)" lines; nil before the first.
    @Published private(set) var toolchainFraction: Double?
    /// Why the last download ended without the toolchain (cancelled, stalled, failed); nil after success.
    @Published private(set) var toolchainProblem: String?
    private var toolchainProcess: Process?
    private var toolchainLastOutput = Date()
    private var toolchainWatch: Timer?
    private var toolchainCancelled = false
    /// No output and no progress for this long: Apple's tool is taken to be stuck.
    private static let toolchainStall: TimeInterval = 10 * 60

    private let engine = Engine.shared

    /// Another preparation of this game's graphics (OfflineShaderBuild) shows its progress on the tile the same way.
    func showProgress(_ id: String, percent: Double?, text: String? = nil) {
        building[id] = percent
        buildText[id] = percent == nil ? nil : text
    }

    // MARK: Apple's Metal compiler

    /// `xcrun -f metal` can find a shim even without the Metal Toolchain, so the compiler is run.
    nonisolated static func metalWorks() -> Bool {
        guard let developer = xcodeDeveloperDir else {
            return Shell.run("/usr/bin/xcrun", ["-sdk", "macosx", "metal", "--version"]).status == 0
        }
        return Shell.run("/usr/bin/env", ["DEVELOPER_DIR=\(developer)", "/usr/bin/xcrun", "-sdk", "macosx", "metal", "--version"]).status == 0
    }

    /// Xcode's Developer folder: the selected one, or an Xcode in Applications while only the Command Line Tools are
    /// selected. Tools run with DEVELOPER_DIR set to it, so no `sudo xcode-select` is needed.
    nonisolated static var xcodeDeveloperDir: String? {
        let selected = Shell.run("/usr/bin/xcode-select", ["-p"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidates = [selected]
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode") {
            candidates.append(app.appendingPathComponent("Contents/Developer").path)
        }
        candidates += ["/Applications/Xcode.app/Contents/Developer", "/Applications/Xcode-beta.app/Contents/Developer"]
        return candidates.first { $0.hasSuffix(".app/Contents/Developer")
            && FileManager.default.isExecutableFile(atPath: $0 + "/usr/bin/xcodebuild") }
    }

    nonisolated static var xcodeInstalled: Bool { xcodeDeveloperDir != nil }

    func downloadToolchain(completion: @escaping (Bool) -> Void) {
        guard !downloadingToolchain else { return }
        downloadingToolchain = true
        toolchainProblem = nil
        toolchainCancelled = false
        toolchainStarted = Date()
        toolchainLastOutput = Date()
        toolchainLastLine = ""
        toolchainFraction = nil
        engine.status = "Downloading Apple's Metal Toolchain…"
        engine.report("Metal Toolchain: xcodebuild -downloadComponent MetalToolchain")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["xcodebuild", "-downloadComponent", "MetalToolchain"]
        process.standardInput = FileHandle.nullDevice
        if let developer = Self.xcodeDeveloperDir {
            process.environment = ProcessInfo.processInfo.environment.merging(["DEVELOPER_DIR": developer]) { $1 }
        }
        toolchainProcess = engine.run(process, onLine: { [weak self] line in
            guard let self else { return }
            self.toolchainLastOutput = Date()
            self.toolchainLastLine = line
            if let fraction = Self.downloadFraction(line) { self.toolchainFraction = fraction }
            if line.localizedCaseInsensitiveContains("license") {
                self.toolchainProblem = "Xcode's licence hasn't been accepted yet. Open Xcode once, accept it, then press Download again."
            }
            // Apple's tool prints "Downloading... (420 MB of 838.9 MB downloaded)", without a percent sign.
            if line.contains("%") || line.contains(" downloaded)") { self.engine.status = "Apple's Metal Toolchain: \(line)" }
            self.engine.report("Metal Toolchain: \(line)")
        }, onExit: { [weak self] code in
            guard let self else { return }
            self.toolchainWatch?.invalidate()
            self.toolchainWatch = nil
            self.toolchainProcess = nil
            self.downloadingToolchain = false
            self.toolchainStarted = nil
            let ok = code == 0 && Self.metalWorks()
            if !ok && self.toolchainProblem == nil {
                self.toolchainProblem = self.toolchainCancelled ? "The download was cancelled."
                    : "The download did not finish (exit \(code))."
            }
            self.engine.status = ok ? "Apple's Metal Toolchain is installed." : (self.toolchainProblem ?? "")
            self.engine.report("Metal Toolchain: \(self.engine.status)")
            completion(ok)
        })
        toolchainWatch = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.downloadingToolchain,
                      Date().timeIntervalSince(self.toolchainLastOutput) > Self.toolchainStall else { return }
                self.toolchainProblem = "Apple's tool printed nothing for 10 minutes, so the download was stopped."
                self.toolchainProcess?.terminate()
            }
        }
    }

    /// "Downloading... (420,1 MB of 838,9 MB downloaded)" -> 0.5. Sizes use the Mac's decimal separator.
    nonisolated static func downloadFraction(_ line: String) -> Double? {
        let pattern = #"\(([\d.,]+) (bytes|kB|MB|GB) of ([\d.,]+) (bytes|kB|MB|GB) downloaded\)"#
        guard let match = line.range(of: pattern, options: .regularExpression) else { return nil }
        let parts = line[match].dropFirst().split(separator: " ")
        guard parts.count >= 5 else { return nil }
        func bytes(_ number: Substring, _ unit: Substring) -> Double? {
            guard let value = Double(number.replacingOccurrences(of: ",", with: ".")) else { return nil }
            let scale: Double = ["kB": 1e3, "MB": 1e6, "GB": 1e9][String(unit)] ?? 1
            return value * scale
        }
        guard let done = bytes(parts[0], parts[1]), let total = bytes(parts[3], parts[4]), total > 0 else { return nil }
        return min(1, done / total)
    }

    /// Ends Apple's download tool; the window then offers the other ways to get the toolchain.
    func cancelToolchainDownload() {
        guard downloadingToolchain else { return }
        toolchainCancelled = true
        toolchainProcess?.terminate()
    }

}
