import SwiftUI

/// What runs a game's 64-bit x86 code: Apple's CrossArchitecture (Game Porting Toolkit) or FEX, part of the app's Wine,
/// chosen per game. Automatic is CrossArchitecture, FEX for the games known not to run on it. launch.py puts
/// CrossArchitecture's folder first in the game's DLL path (apply_translator); FEX is the Wine's own and changes nothing.
/// 32-bit code always runs on FEX. Both report the same processor to a program. Without
/// CrossArchitecture in the app, or before macOS 26.4, everything runs on FEX and there is no menu; on macOS 26 Automatic
/// is FEX (ApplesParts).
@MainActor
enum Translator {
    /// The saved values (Game.translator, a profile's translator) and the engine's --translator; nil is Automatic.
    nonisolated static let crossArchitecture = "crossarchitecture"
    nonisolated static let fex = "fex"
    nonisolated static let crossArchitectureTitle = "CrossArchitecture"
    nonisolated static let fexTitle = "FEX"

    /// CrossArchitecture is in this copy of the app, and this Mac can run it.
    static var isAvailable: Bool { GraphicsRuntime.hasCrossArchitecture }

    /// Games without a profile that Automatic keeps on FEX, by their program, and why.
    private static let fexPrograms = [
        "lego2kdrive.exe": "it stops at its main menu on CrossArchitecture",
        "d2r.exe": "its protection runs with fixes made in FEX",
        "diablo iv.exe": "its protection runs with fixes made in FEX",
    ]

    /// Why the choice does nothing for this game; nil when it can be made.
    static func problem(_ game: Game) -> String? {
        if GameLibrary.shared.profile(for: game)?.environment?.contains(where: { $0.name == "MGT_SETUP_FEX" }) == true {
            return "This game has a FEX of its own."
        }
        if is64Bit(game) == false { return "32-bit \(StoreLaunchers.isLauncher(game) ? "launchers" : "games") always run on FEX." }
        return nil
    }

    static func isOffered(_ game: Game) -> Bool { isAvailable }

    /// What Automatic uses, and why when that is FEX.
    static func automatic(for game: Game) -> (isCrossArchitecture: Bool, reason: String?) {
        if !ApplesParts.isAutomatic { return (false, "CrossArchitecture is not tested on macOS 26") }
        if let set = GameLibrary.shared.profile(for: game)?.translator {
            return set == crossArchitecture ? (true, nil) : (false, "set in its profile")
        }
        // A store launcher's own programs: only where its profile says so (its games follow their own setting).
        if StoreLaunchers.isLauncher(game) { return (false, "store launchers run on it") }
        if let why = [game.launcherProgram, game.exePath].compactMap({ $0 })
            .compactMap({ fexPrograms[URL(fileURLWithPath: $0).lastPathComponent.lowercased()] }).first { return (false, why) }
        return (true, nil)
    }

    /// The game really starts with it.
    static func isCrossArchitecture(_ game: Game) -> Bool {
        guard isOffered(game), problem(game) == nil else { return false }
        return game.translator.map { $0 == crossArchitecture } ?? automatic(for: game).isCrossArchitecture
    }

    /// What runs the game's code and why, in a line under the menu (while a game is added); nil without a menu.
    static func explanation(_ game: Game) -> String? {
        guard isOffered(game) else { return nil }
        if let problem = problem(game) { return "Translator: \(problem)" }
        let automatic = automatic(for: game)
        let name = isCrossArchitecture(game) ? "Apple's \(crossArchitectureTitle) (CAF)" : fexTitle
        guard game.translator != nil else { return "Translator: \(name)" + (automatic.reason.map { " (\($0))" } ?? "") + "." }
        guard isCrossArchitecture(game), let why = automatic.reason else { return "Translator: \(name), your choice." }
        return "Translator: \(name), your choice. Automatic uses \(fexTitle) (\(why))."
    }

    private static func is64Bit(_ game: Game) -> Bool? {
        if game.startsByLauncherLink { return GameNotes.shared.note(for: game)?.is64Bit }
        return game.inspectedProgram.flatMap { ExeInspector.inspect($0)?.is64Bit }
    }
}

/// The Translator menu beside Graphics in the game window.
struct TranslatorMenu: View {
    @Binding var game: Game

    private static let help = "What runs the Windows code of 64-bit games on Apple silicon. Automatic uses " + (ApplesParts.isAutomatic
        ? "Apple's CrossArchitecture (CAF), and FEX for games known not to run on it." : "FEX on macOS 26; Apple's CrossArchitecture (CAF) is not tested there.") + " If a game crashes or does not start, try the other one. Used from the next start."

    var body: some View {
        let problem = Translator.problem(game)
        let automatic = Translator.automatic(for: game)
        Menu {
            row(nil, "Automatic", (automatic.isCrossArchitecture ? Translator.crossArchitectureTitle : Translator.fexTitle)
                + (automatic.reason.map { ": \($0)" } ?? ""))
            row(Translator.crossArchitecture, Translator.crossArchitectureTitle, "Apple")
            row(Translator.fex, Translator.fexTitle, "Part of the app's Wine")
        } label: {
            Text(Translator.isCrossArchitecture(game) ? "CAF" : Translator.fexTitle).lineLimit(1)
        }
        .disabled(problem != nil)
        .fixedSize()
        .help(problem.map { "Translator: \($0)" } ?? "Translator: \(Self.help)")
        .accessibilityLabel("Translator")
    }

    private func row(_ value: String?, _ title: String, _ note: String) -> some View {
        Button { game.translator = value } label: {
            if game.translator == value { Label(title, systemImage: "checkmark") } else { Text(title) }
            Text(note)
        }
    }
}
