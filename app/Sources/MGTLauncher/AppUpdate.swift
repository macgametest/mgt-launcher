import AppKit
import SwiftUI

/// Checks GitHub for a newer MGT Launcher release: when asked, and once a day unless that is switched off (`DailyChecks`).
/// It only says so; nothing is downloaded or installed.
@MainActor
final class AppUpdate: ObservableObject {
    static let shared = AppUpdate()
    static let feed = URL(string: "https://api.github.com/repos/macgametest/mgt-launcher/releases/latest")!
    /// Every release, newest first: a pre-release looks here, since "latest" leaves pre-releases out.
    static let allReleases = URL(string: "https://api.github.com/repos/macgametest/mgt-launcher/releases?per_page=10")!

    @Published private(set) var checking = false
    @Published private(set) var result: String?
    @Published private(set) var releaseURL: URL?
    /// A newer release was found and the version label hasn't been clicked since: the label says so.
    @Published var unseenUpdate = false

    #if DEBUG
    nonisolated static let isDebug = true
    #else
    nonisolated static let isDebug = false
    #endif

    nonisolated static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }
    /// When this copy of the app was built (its program file's date).
    nonisolated static var builtDate: Date? {
        Bundle.main.executableURL.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
    }

    /// "Check for updates daily" on the welcome page and in Settings › About: on, unless the user switched it off.
    nonisolated static let dailyKey = "checkUpdatesDaily"
    static var dailyCheck: Bool { UserDefaults.standard.object(forKey: dailyKey) as? Bool ?? true }
    private static let lastKey = "lastUpdateCheck"

    /// At start, and every hour while the app is open: once a day, quietly.
    func checkDailyIfDue() {
        guard Self.dailyCheck, !checking else { return }
        let last = UserDefaults.standard.object(forKey: Self.lastKey) as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) > 86_400 else { return }
        check(asked: false)
    }

    nonisolated static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }
    /// The version the update check compares: "1.1.0-beta.1016" for a pre-release, else the plain version.
    nonisolated static var releaseVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "MGTReleaseVersion") as? String ?? currentVersion
    }
    /// The version as people read it: "1.1 beta build 1016".
    nonisolated static var displayVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "MGTDisplayVersion") as? String ?? currentVersion
    }
    nonisolated static var isPrerelease: Bool { releaseVersion.contains("-") }
    /// A release's version as people read it: "1.1.0-beta.1016" is "1.1 beta build 1016". Anything else stays as it is.
    nonisolated static func readable(_ version: String) -> String {
        let parts = version.split(separator: "-", maxSplits: 1)
        guard parts.count == 2 else { return version }
        let label = parts[1].split(separator: ".")
        guard label.count == 2, Int(label[1]) != nil else { return version }
        let numbers = parts[0].hasSuffix(".0") ? String(parts[0].dropLast(2)) : String(parts[0])
        return "\(numbers) \(label[0]) build \(label[1])"
    }

    /// `asked`: the user pressed Check for Updates. A daily check that gets no good answer says nothing and keeps what was known.
    func check(asked: Bool = true) {
        guard !checking else { return }
        checking = true
        if asked { result = nil; releaseURL = nil }
        Task {
            defer { checking = false }
            var request = URLRequest(url: Self.isPrerelease ? Self.allReleases : Self.feed)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("MGT Launcher", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 20
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                // Any answer counts as today's check; without internet it is tried again within the hour.
                UserDefaults.standard.set(Date(), forKey: Self.lastKey)
                guard asked || code == 200 else { return }
                if code == 404 {
                    result = "No MGT Launcher release has been published yet."
                    return
                }
                guard code == 200 else {
                    result = "GitHub answered \(code). Try again later."
                    return
                }
                struct Release: Decodable { var tag_name: String; var html_url: String; var draft: Bool? }
                let found: Release?
                if Self.isPrerelease {
                    found = try JSONDecoder().decode([Release].self, from: data).first { $0.draft != true }
                } else {
                    found = try JSONDecoder().decode(Release.self, from: data)
                }
                guard let release = found else {
                    result = "No MGT Launcher release has been published yet."
                    return
                }
                let latest = release.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                if Self.isNewer(latest, than: Self.releaseVersion) {
                    result = "MGT Launcher \(Self.readable(latest)) is available"
                    releaseURL = URL(string: release.html_url)
                    unseenUpdate = true
                } else {
                    result = "Up to date"
                    releaseURL = nil
                }
            } catch {
                if asked { result = "Could not reach GitHub." }
            }
        }
    }

    /// Semantic version compare: 1.10 > 1.9, a prerelease is older than its release, and beta.1017 > beta.1016.
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        func split(_ text: String) -> ([Int], String?) {
            let parts = text.split(separator: "-", maxSplits: 1)
            let numbers = parts.first.map { $0.split(separator: ".").map { Int($0) ?? 0 } } ?? []
            return (numbers, parts.count > 1 ? String(parts[1]) : nil)
        }
        let (a, aPre) = split(candidate)
        let (b, bPre) = split(current)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        switch (aPre, bPre) {
        case (nil, nil): return false
        case (nil, _?): return true
        case (_?, nil): return false
        case let (x?, y?):
            // "beta.1017" against "beta.1016": label parts in order, numbers as numbers.
            let xs = x.split(separator: "."), ys = y.split(separator: ".")
            for index in 0..<max(xs.count, ys.count) {
                guard index < xs.count else { return false }
                guard index < ys.count else { return true }
                if let p = Int(xs[index]), let q = Int(ys[index]) {
                    if p != q { return p > q }
                } else if xs[index] != ys[index] {
                    return xs[index] > ys[index]
                }
            }
            return false
        }
    }
}

/// What the app looks for by itself, once a day: its own updates and new game profiles. Each has a switch on the welcome page and
/// in Settings › About, both on. Nothing is asked before the welcome page was seen, where they can be switched off first.
@MainActor
enum DailyChecks {
    static let promise = "Asks GitHub and macgametest.com. No account, no game names, nothing about your Mac."
    private static var timer: Timer?

    /// Test runs, debug pictures and scratch data ask nobody by themselves.
    private static var isTestRun: Bool {
        let environment = ProcessInfo.processInfo.environment
        return AutoRun.isActive || environment["MGT_SNAPSHOT"] != nil || !(environment["MGT_SUPPORT_DIR"] ?? "").isEmpty
    }

    /// At start, and when the welcome page is done. An app that stays open for days looks too.
    static func start() {
        guard !isTestRun, Welcome.shared.wasShown else { return }
        lookIfDue()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in MainActor.assumeIsolated { lookIfDue() } }
    }

    private static func lookIfDue() {
        AppUpdate.shared.checkDailyIfDue()
        ProfileUpdates.shared.lookIfDue()
    }
}

/// The version at the left of the library's bottom bar. A found update stays named on the label until clicked. Release builds:
/// a click checks for updates. Debug builds: the build number and date.
struct VersionBadge: View {
    @ObservedObject private var updates = AppUpdate.shared
    @State private var showing = false
    @State private var hovering = false

    private var label: String {
        let debug = AppUpdate.isDebug ? " debug" + (AppUpdate.isPrerelease ? "" : " · build \(AppUpdate.build)") : ""
        return "v\(AppUpdate.displayVersion)" + debug + (updates.unseenUpdate ? " · Update available" : "")
    }

    var body: some View {
        Button {
            showing = true
            updates.unseenUpdate = false
            if !AppUpdate.isDebug && !updates.checking { updates.check() }
        } label: {
            // The MGT mark, then the version: reads "MGT v1.1 beta build 1016".
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                MGTMark(size: 12)
                Text(label)
                    .font(.system(size: 11, weight: updates.unseenUpdate ? .semibold : .regular))
                    .foregroundStyle(updates.unseenUpdate ? Theme.ember : Theme.textSecondary)
                    .underline(hovering)
                    .lineLimit(1)
                    .fixedSize()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .help(AppUpdate.isDebug ? "Which build this is" : "Check for updates")
        .popover(isPresented: $showing, arrowEdge: .top) {
            details.padding(14).frame(width: 280, alignment: .leading).quietFocus()
        }
    }

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("MGT Launcher \(AppUpdate.displayVersion)").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
            if AppUpdate.isDebug {
                let built = AppUpdate.builtDate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "unknown"
                Text("Debug build \(AppUpdate.build), built \(built).")
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                if let result = updates.result {
                    Text(result).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                if updates.releaseURL != nil {
                    Text("A release would replace this debug build.").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
            } else if updates.checking {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Checking for updates…").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                }
            } else {
                Text(updates.result ?? "").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    if let url = updates.releaseURL {
                        Button("Download") { NSWorkspace.shared.open(url) }.buttonStyle(EmberButtonStyle())
                    }
                    // Same action as the app menu's and Settings' Check for Updates.
                    Button("Check for Updates") { updates.check() }.buttonStyle(QuietButtonStyle())
                }
            }
        }
    }
}
