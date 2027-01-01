import AppKit

/// The virtual monitor of a Test Run: the game sees one small screen (Wine's virtual desktop), so its full screen is a window on
/// the Mac. The engine and the starter open the game there (launch.py, set_virtual_monitor; mgt-starter.c).
enum VirtualMonitor {
    enum Shape: String, CaseIterable {
        case wide = "Widescreen (16:9)"
        case macBook = "MacBook shape (16:10)"
        case older = "Older games (4:3)"
    }

    struct Size: Hashable, Identifiable {
        var shape: Shape
        var width: Int
        var height: Int
        /// As saved and as the engine takes it.
        var id: String { "\(width)x\(height)" }
        var title: String { "\(width) x \(height)" }
    }

    /// The only list of sizes: another size or shape is a line here. Smallest first in each shape; the first is the usual choice.
    /// Only sizes of Wine's own list (win32u/sysparams.c, get_screen_sizes): with any other the game silently gets the
    /// whole screen. 1280x800 is there since Wine patch 0158.
    static let sizes = [
        Size(shape: .wide, width: 1280, height: 720), Size(shape: .wide, width: 1600, height: 900), Size(shape: .wide, width: 1920, height: 1080),
        Size(shape: .macBook, width: 1280, height: 800), Size(shape: .macBook, width: 1440, height: 900), Size(shape: .macBook, width: 1680, height: 1050),
        Size(shape: .older, width: 1024, height: 768), Size(shape: .older, width: 1280, height: 960),
    ]

    /// What the screen the game opens on has room for, under the menu bar and a title bar.
    @MainActor static func room(for game: Game) -> CGSize {
        guard let screen = GameDisplay.screen(for: game) else { return CGSize(width: 1280, height: 720) }
        let titleBar = NSWindow.frameRect(forContentRect: .zero, styleMask: .titled).height
        return CGSize(width: screen.frame.width, height: screen.visibleFrame.maxY - screen.frame.minY - titleBar)
    }

    static func fitting(_ room: CGSize) -> [Size] {
        let fits = sizes.filter { CGFloat($0.width) <= room.width && CGFloat($0.height) <= room.height }
        return fits.isEmpty ? [sizes[0]] : fits
    }

    /// The saved size, or, when it does not fit (another screen), the largest of its shape that does. Nothing saved: the usual one.
    static func size(for saved: String?, room: CGSize) -> Size {
        let fits = fitting(room)
        guard let wanted = sizes.first(where: { $0.id == saved }) else { return fits[0] }
        return fits.contains(wanted) ? wanted : fits.last { $0.shape == wanted.shape } ?? fits[0]
    }
}
