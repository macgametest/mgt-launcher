import AppKit
import SwiftUI

/// Where the launcher's windows open on a Mac with several displays: on the display the launcher's main window is on. macOS puts a
/// window that opens at its saved or default place on the main display, also when it was last on another one (seen on 27.2),
/// so the app keeps the places itself and sets them. A window that is open is never moved.
@MainActor enum WindowPlaces {
    /// The window's top left corner, from the top left of its display's usable part.
    struct Place: Codable, Equatable {
        var display: String
        var x: CGFloat
        var y: CGFloat
    }

    static let libraryName = "library"
    private static let key = "windowPlaces"
    private static weak var library: NSWindow?
    /// Every window we place, open or closed: SwiftUI shows a closed one again as it is, without a word.
    private static let known = NSMapTable<NSWindow, Follower>.weakToStrongObjects()
    private static var watching = false
    /// The display the closed windows were last put on.
    private static var closedOn: NSScreen?

    /// The one with the menu bar: macOS puts new windows there, and games open there unless they have a display of their own (GameDisplay).
    static var mainDisplay: NSScreen? { NSScreen.screens.first }

    /// The display the main window is on; it closed or minimised: where it was last; unknown: the main display.
    static var launcherDisplay: NSScreen? {
        if let library, library.isVisible, let screen = display(of: library.frame) { return screen }
        return places[libraryName].flatMap { screen(named: $0.display) } ?? mainDisplay
    }

    /// Called for a window that is about to open, and once more a moment later: SwiftUI can set its own place in between.
    static func opened(_ window: NSWindow) {
        guard known.object(forKey: window) == nil else { return }
        known.setObject(Follower(), forKey: window)
        watch()
        if name(of: window) == libraryName { library = window }
        put(window)
        DispatchQueue.main.async {
            // A sheet belongs to its window, a popover to its button.
            guard window.sheetParent == nil, window.styleMask.contains(.titled) else { known.removeObject(forKey: window); return }
            put(window)
            known.object(forKey: window)?.follow(window)
        }
    }

    /// The middle of the launcher's display (a little above, as macOS centers), for windows that keep no place.
    static func center(_ window: NSWindow) {
        guard let screen = launcherDisplay else { return window.center() }
        window.setFrame(centered(window.frame.size, in: screen.visibleFrame, apartFrom: window), display: false)
    }

    private static func put(_ window: NSWindow) {
        let name = name(of: window), saved = name.flatMap { places[$0] }
        let own = saved.flatMap { screen(named: $0.display) }
        if name == libraryName, own == nil { return }   // never placed, or its display is gone: macOS' choice
        guard let screen = name == libraryName ? own : launcherDisplay else { return }
        var frame: NSRect
        if let saved, own == screen {
            let room = screen.visibleFrame
            frame = NSRect(x: room.minX + saved.x, y: room.maxY - saved.y - window.frame.height, width: window.frame.width, height: window.frame.height)
            frame = fitted(frame, in: room)
        } else {
            frame = centered(window.frame.size, in: screen.visibleFrame, apartFrom: window)
        }
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    private static func centered(_ size: NSSize, in room: NSRect, apartFrom window: NSWindow) -> NSRect {
        var frame = NSRect(x: (room.midX - size.width / 2).rounded(), y: (room.minY + (room.height - size.height) * 0.6).rounded(), width: size.width, height: size.height)
        // Beside another of our windows that is already there, not on it.
        for _ in 0..<8 where NSApp.windows.contains(where: { $0 !== window && $0.isVisible && $0.frame.minX == frame.minX && $0.frame.maxY == frame.maxY }) {
            frame = frame.offsetBy(dx: 26, dy: -26)
        }
        return fitted(frame, in: room)
    }

    /// Whole on the display; a window larger than it gets the display's size.
    private static func fitted(_ frame: NSRect, in room: NSRect) -> NSRect {
        let width = min(frame.width, room.width), height = min(frame.height, room.height)
        return NSRect(x: min(max(frame.minX, room.minX), room.maxX - width), y: min(max(frame.maxY - height, room.minY), room.maxY - height),
                      width: width, height: height)
    }

    /// Tells of a window's moves and changes of size as long as the window exists.
    private final class Follower {
        private var observers: [NSObjectProtocol] = []

        @MainActor func follow(_ window: NSWindow) {
            guard observers.isEmpty else { return }
            observers = [NSWindow.didMoveNotification, NSWindow.didResizeNotification].map { change in
                NotificationCenter.default.addObserver(forName: change, object: window, queue: .main) { [weak window] _ in
                    MainActor.assumeIsolated { if let window { WindowPlaces.changed(window) } }
                }
            }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }

    private static func changed(_ window: NSWindow) {
        guard window.isVisible, !window.styleMask.contains(.fullScreen) else { return }
        save(window)
        if window === library { moveClosedWindows() }
    }

    /// The launcher is on another display now: its closed windows go there unseen, so that they open there.
    private static func moveClosedWindows(always: Bool = false) {
        guard let screen = launcherDisplay, always || screen != closedOn else { return }
        closedOn = screen
        for case let window as NSWindow in known.keyEnumerator() where !window.isVisible && !window.isMiniaturized && window !== library { put(window) }
    }

    private static func save(_ window: NSWindow) {
        guard let name = name(of: window), let screen = display(of: window.frame), let display = screen.displayName else { return }
        let place = Place(display: display, x: window.frame.minX - screen.visibleFrame.minX, y: screen.visibleFrame.maxY - window.frame.maxY)
        guard places[name] != place else { return }
        places[name] = place
        if let data = try? JSONEncoder().encode(places) { UserDefaults.standard.set(data, forKey: key) }
    }

    private static var places: [String: Place] = UserDefaults.standard.data(forKey: key)
        .flatMap { try? JSONDecoder().decode([String: Place].self, from: $0) } ?? [:]

    /// The scene's name ("log", "game-AppWindow-1"); nil for a window made without one.
    private static func name(of window: NSWindow) -> String? {
        guard let name = window.identifier?.rawValue, !name.isEmpty else { return nil }
        return name
    }

    /// A question or file panel of its own opens on the launcher's display too; a display that comes or goes changes the places.
    private static func watch() {
        guard !watching else { return }
        watching = true
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow, NSApp.modalWindow === window, window.sheetParent == nil,
                      let screen = launcherDisplay, display(of: window.frame) != screen else { return }
                center(window)
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { moveClosedWindows(always: true) }
        }
    }

    private static func screen(named name: String) -> NSScreen? { NSScreen.screens.first { $0.displayName == name } }

    /// The display that shows most of it.
    private static func display(of frame: NSRect) -> NSScreen? {
        func part(_ screen: NSScreen) -> CGFloat { let shared = screen.frame.intersection(frame); return shared.width * shared.height }
        return NSScreen.screens.max { part($0) < part($1) }.flatMap { part($0) > 0 ? $0 : nil }
    }
}

/// In every window's background (View.themed): tells WindowPlaces that it opens.
struct WindowPlaceTag: NSViewRepresentable {
    func makeNSView(context: Context) -> TagView { TagView() }
    func updateNSView(_ view: TagView, context: Context) {}

    final class TagView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { WindowPlaces.opened(window) }
        }
    }
}
