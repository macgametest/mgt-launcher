import AppKit

/// Hands the front to a Wine program that asks for it.
///
/// Since macOS 14 an app comes to the front only when the app in front yields to it. Wine's Mac driver does this among
/// Wine programs: one that shows its first window posts `WineAppWillActivateNotification` (its process id, Wine folder
/// and config folder) and asks to be activated; every Wine program in front with the same Wine folder yields to it.
/// MGT Launcher is in front after Play and is no Wine program, so without this the game's window opened behind it and
/// got neither the keyboard nor the controller until it was clicked.
///
/// MGT Launcher answers the same request the way Wine's own programs do, and only:
/// - while MGT Launcher itself is in front (a user who went to another app keeps it),
/// - for a running process whose Wine folder is one of MGT Launcher's (inside the data folder, a Wine setup, or a
///   game's own folder), never another Wine on the Mac,
/// - at most once every 30 seconds for the same process. A program that keeps losing the front and asking again would
///   otherwise bounce between itself and MGT Launcher: Rockstar's sign-in window lost the front while the user typed and
///   came back at once, in a loop (debug 581, 2026-12-04). A first window, and a splash screen followed by the main
///   window, are handed over as before.
/// Each hand-over is written to the app log.
@MainActor
final class WineActivation {
    static let shared = WineActivation()
    private var observer: NSObjectProtocol?
    /// When each process was last handed the front.
    private var handed: [pid_t: Date] = [:]
    private static let again: TimeInterval = 30

    /// The names Wine's Mac driver uses (dlls/winemac.drv/cocoa_app.m).
    private static let request = Notification.Name("WineAppWillActivateNotification")
    private static let pidKey = "ActivatingAppPID"
    private static let prefixKey = "ActivatingAppPrefix"

    func start() {
        guard observer == nil else { return }
        observer = DistributedNotificationCenter.default().addObserver(forName: Self.request, object: nil, queue: .main) { note in
            let info = note.userInfo
            let pid = (info?[Self.pidKey] as? NSNumber)?.int32Value ?? Int32((info?[Self.pidKey] as? String) ?? "") ?? 0
            let prefix = info?[Self.prefixKey] as? String ?? ""
            MainActor.assumeIsolated {
                // Heard whoever is in front: it also tells which program is the running game's (RunWindows).
                if pid > 0 { Engine.shared.wineProgramAnnounced(pid: pid, prefix: prefix) }
                WineActivation.shared.answer(pid: pid, prefix: prefix)
            }
        }
    }

    private func answer(pid: pid_t, prefix: String) {
        guard NSApp.isActive, pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
              let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              Self.isOurs(prefix) else { return }
        let now = Date()
        handed = handed.filter { now.timeIntervalSince($0.value) < Self.again }
        let name = app.localizedName ?? "a Wine program"
        if handed[pid] != nil {
            Engine.shared.report("Front: \(name) (process \(pid)) asked again within \(Int(Self.again)) s; MGT Launcher keeps the front")
            return
        }
        handed[pid] = now
        Engine.shared.report("Front: handed to \(name) (process \(pid))")
        NSApp.yieldActivation(to: app)
        // As Wine does: the program may have asked before the yield arrived; activating it from here covers that race.
        app.activate(from: NSRunningApplication.current, options: [])
    }

    /// A Wine folder MGT Launcher runs programs in: inside the data folder, a listed Wine setup, or a game's own folder.
    private static func isOurs(_ prefix: String) -> Bool {
        guard !prefix.isEmpty else { return false }
        let path = URL(fileURLWithPath: prefix, isDirectory: true).standardizedFileURL.path
        func same(_ url: URL) -> Bool { url.standardizedFileURL.path == path }
        let support = Paths.support.standardizedFileURL.path + "/"
        if (path + "/").hasPrefix(support) { return true }
        if WineSetupStore.allSetups().contains(where: { same($0.url) }) { return true }
        return GameLibrary.shared.games.contains { same($0.prefixURL) }
    }
}
