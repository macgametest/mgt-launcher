import Foundation

/// What runs, in the words of the status bar, the Stop All question and the quit question. Games and store
/// launchers are counted, not their programs; Wine's own programs only in the number of processes.
struct RunningNow: Equatable {
    /// Names, sorted.
    var games: [String] = []
    var launchers: [String] = []
    /// File names of Windows programs that belong to neither.
    var others: [String] = []
    /// Programs that could not be told apart.
    var unclear = 0

    private var otherCount: Int { others.count + unclear }
    /// Something that can lose unsaved work: a launcher alone cannot.
    var hasUnsaved: Bool { !games.isEmpty || otherCount > 0 }
    var onlyLaunchers: Bool { !hasUnsaved && !launchers.isEmpty }

    private static func count(_ number: Int, _ one: String, _ many: String) -> String { "\(number) \(number == 1 ? one : many)" }

    /// "1 game · 1 launcher". Other programs only while no game runs (a game's crash reporter is not worth a place).
    var summary: String {
        var parts: [String] = []
        if !games.isEmpty { parts.append(Self.count(games.count, "game", "games")) }
        if !launchers.isEmpty { parts.append(Self.count(launchers.count, "launcher", "launchers")) }
        if games.isEmpty, otherCount > 0 { parts.append(Self.count(otherCount, "other program", "other programs")) }
        return parts.joined(separator: " · ")
    }

    /// The title of a question: "<Game> is still running", "<Launcher> is open".
    var title: String {
        if games.count == 1 { return "\(games[0]) is still running" }
        if games.count > 1 { return "\(games.count) games are still running" }
        if otherCount > 0 { return otherCount == 1 ? "1 Windows program is still running" : "\(otherCount) Windows programs are still running" }
        if launchers.count == 1 { return "\(launchers[0]) is open" }
        if launchers.count > 1 { return "\(launchers.count) launchers are open" }
        return "Wine is still running in the background"
    }

    /// What is closed besides the games: "<Launcher> closes too." Empty without a launcher.
    var launcherNote: String {
        guard !launchers.isEmpty else { return "" }
        let names = launchers.joined(separator: " and ")
        return launchers.count == 1 ? "\(names) closes too. A download in it is interrupted."
                                    : "\(names) close too. Downloads in them are interrupted."
    }

    /// The Stop All question's text and the quit question's.
    var stopMessage: String {
        [hasUnsaved ? "Stop all games? Unsaved progress is lost." : "", launcherNote].filter { !$0.isEmpty }.joined(separator: " ")
    }
    var quitMessage: String {
        [hasUnsaved ? "Quitting stops all games. Unsaved progress is lost." : "", launcherNote].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The tooltip's list: "Running: Hogwarts Legacy. Open: Rockstar Games Launcher. Other programs: setup.exe." Nil
    /// when there is nothing but Wine's own.
    var list: String? {
        var parts: [String] = []
        if !games.isEmpty { parts.append("Running: \(games.joined(separator: ", ")).") }
        if !launchers.isEmpty { parts.append("Open: \(launchers.joined(separator: ", ")).") }
        var names = others
        if unclear > 0 { names.append(Self.count(unclear, "program that can't be identified", "programs that can't be identified")) }
        if !names.isEmpty { parts.append("Other programs: \(names.joined(separator: ", ")).") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}
