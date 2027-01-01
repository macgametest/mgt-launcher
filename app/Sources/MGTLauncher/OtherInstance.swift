import AppKit

/// Another MGT Launcher already open. macOS opens a second copy of an app from another place (a debug build beside the
/// release, two debug builds) without asking, and every build has the same bundle id. Two launchers on one data folder
/// overwrite each other's library, settings and Wine setup list, and can run Wine in the same setup at once. So the
/// second one asks at start, before it reads any data; opening it anyway is the user's choice.
/// Not asked for a data folder of its own (MGT_SUPPORT_DIR: tests and scratch copies) or an automated run.
@MainActor
enum OtherInstance {
    /// Set when the user opened this launcher beside another one: said in the app log once the engine is up.
    static var openedBeside: String?

    static func askAtStart() {
        let environment = ProcessInfo.processInfo.environment
        var test = false
        #if DEBUG
        // MGT_OTHER_INSTANCE_TEST=1: prints what it would ask (nothing shown, any data folder) and quits.
        test = environment["MGT_OTHER_INSTANCE_TEST"] == "1"
        #endif
        guard test || (environment["MGT_SUPPORT_DIR"] ?? "").isEmpty, test || !AutoRun.isActive else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        // Also the bundle id builds had before com.mgt.launcher.
        let others = ["com.mgt.launcher", "com.mgt.MGTLauncher"]
            .flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .filter { $0.processIdentifier != me && !$0.isTerminated }
        guard let other = others.first else {
            if test { print("other instance: none"); exit(0) }
            return
        }
        let build = other.bundleURL.flatMap { Bundle(url: $0) }?.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let name = build.map { "build \($0)" } ?? "another build"
        let place = other.bundleURL?.path ?? "another place"
        let more = others.count > 1 ? " (and \(others.count - 1) more)" : ""
        let alert = NSAlert()
        alert.messageText = "MGT Launcher is already open"
        alert.informativeText = "MGT Launcher \(name) is running from \(place)\(more).\n\nTwo launchers on the same data "
            + "folder can overwrite each other's library, settings and Wine setups. This one is build \(AppUpdate.build)."
        alert.addButton(withTitle: "Switch to It")     // Return
        alert.addButton(withTitle: "Open Anyway")
        if test {
            print("other instance: \(alert.messageText) | \(alert.informativeText.replacingOccurrences(of: "\n", with: " ")) | "
                  + alert.buttons.map(\.title).joined(separator: " / "))
            exit(0)
        }
        NSApplication.shared.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            other.activate()
            exit(0)
        }
        openedBeside = "Opened beside MGT Launcher \(name) (\(place)): the user chose Open Anyway"
    }
}
