import AppKit

/// The display a game opens on, on a Mac with several (its window, Display, Open on). For the game it is the main one, with its
/// size, screen sizes and refresh rate: Wine patch 0159 takes it from MGT_GAME_DISPLAY, a number macOS gives anew, so what is
/// saved is the display's own id. Its name is saved for the time it is not connected.
struct GameDisplay: Codable, Hashable, Identifiable {
    var id: String
    var name: String

    static let variable = "MGT_GAME_DISPLAY"

    @MainActor static var connected: [GameDisplay] {
        NSScreen.screens.compactMap { screen in screen.displayName.map { GameDisplay(id: $0, name: screen.localizedName) } }
    }

    @MainActor var screen: NSScreen? { NSScreen.screens.first { $0.displayName == id } }

    /// The choice that counts for a game: one that joins its launcher's Wine session is on the launcher's display.
    @MainActor private static func choice(for game: Game) -> GameDisplay? {
        (StoreLaunchers.sessionOwner(of: game) ?? game).openOn
    }

    /// The display a game opens on now: the chosen one, or the main one when none is chosen or it is not connected.
    @MainActor static func screen(for game: Game) -> NSScreen? { choice(for: game)?.screen ?? WindowPlaces.mainDisplay }

    /// The game's window shows the choice with several displays, and with one as long as another is chosen.
    @MainActor static func isOffered(for game: Game) -> Bool {
        StoreLaunchers.sessionOwner(of: game) == nil && (NSScreen.screens.count > 1 || game.openOn != nil)
    }

    /// What Wine is told; nil with one display: nothing to tell. With several also for the main one, so that "full screen
    /// takes over the display" takes only the game's. All programs of an open session count from the same display.
    @MainActor static func value(for game: Game) -> String? {
        if let owner = StoreLaunchers.sessionOwner(of: game), let session = LauncherSessions.shared.open[owner.id] { return session.gameDisplay }
        if let chosen = choice(for: game), chosen.screen == nil {
            Engine.shared.report("\(game.name): \(chosen.name) is not connected; the game opens on the main screen")
        }
        guard NSScreen.screens.count > 1 else { return nil }
        return screen(for: game)?.displayNumber.map(String.init)
    }
}

extension NSScreen {
    var displayNumber: CGDirectDisplayID? { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }

    /// The same display again after a restart or in another arrangement; also right with two alike.
    var displayName: String? {
        guard let uuid = displayNumber.flatMap({ CGDisplayCreateUUIDFromDisplayID($0)?.takeRetainedValue() }) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }
}
