import AppKit
import SwiftUI

/// Light and dark colours for the chosen theme (Settings > Appearance). Every colour is a dynamic NSColor that reads
/// the theme and the window's appearance when drawn; windows are rebuilt when the theme changes (`themed()`).
enum Theme {
    static let ember = accent { $0.accent }
    static let emberDeep = accent { $0.accentDeep }
    static let background = accent { $0.background }
    static let surface = accent { $0.surface }
    static let surfaceRaised = accent { $0.surfaceRaised }
    static let stroke = dynamic(light: NSColor(white: 0, alpha: 0.1), dark: NSColor(white: 1, alpha: 0.08))
    static let text = dynamic(light: NSColor(white: 0.1, alpha: 1), dark: NSColor(white: 1, alpha: 0.95))
    static let textSecondary = dynamic(light: NSColor(white: 0, alpha: 0.55), dark: NSColor(white: 1, alpha: 0.6))
    static let fill = dynamic(light: NSColor(white: 0, alpha: 0.05), dark: NSColor(white: 1, alpha: 0.08))
    static let fillStrong = dynamic(light: NSColor(white: 0, alpha: 0.1), dark: NSColor(white: 1, alpha: 0.16))
    /// Input boxes: a soft lift from the window in dark mode (the system's box drew near-black there), white in light.
    static let fieldFill = dynamic(light: NSColor(white: 1, alpha: 1), dark: NSColor(white: 1, alpha: 0.07))
    static let fieldStroke = dynamic(light: NSColor(white: 0, alpha: 0.16), dark: NSColor(white: 1, alpha: 0.18))
    static let logBackground = dynamic(light: NSColor(white: 0.98, alpha: 1), dark: NSColor(white: 0, alpha: 0.35))
    static let warning = dynamic(light: NSColor(red: 0.78, green: 0.47, blue: 0.0, alpha: 1), dark: NSColor(red: 1.0, green: 0.74, blue: 0.2, alpha: 1))
    static let error = dynamic(light: NSColor(red: 0.8, green: 0.13, blue: 0.1, alpha: 1), dark: NSColor(red: 1.0, green: 0.42, blue: 0.38, alpha: 1))
    static let ready = dynamic(light: NSColor(red: 0.1, green: 0.6, blue: 0.3, alpha: 1), dark: NSColor(red: 0.36, green: 0.84, blue: 0.5, alpha: 1))

    static let coverAspect: CGFloat = 2.0 / 3.0

    /// A colour of the current theme, light or dark as the window is drawn.
    private static func accent(_ pick: @escaping (AppTheme.Colors) -> NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            pick(AppTheme.current.colors(dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua))
        })
    }

    static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    static func nsColor(_ kind: LogLineKind) -> NSColor {
        switch kind {
        case .error: return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(red: 1, green: 0.45, blue: 0.4, alpha: 1) : NSColor(red: 0.78, green: 0.12, blue: 0.1, alpha: 1) }
        case .warning: return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(red: 1, green: 0.75, blue: 0.25, alpha: 1) : NSColor(red: 0.7, green: 0.42, blue: 0, alpha: 1) }
        case .info: return .labelColor
        }
    }
}

/// Colour themes: an accent plus a slight background tint, each with a light and a dark version. Ocean is the default.
enum AppTheme: String, CaseIterable, Identifiable {
    case ember, ocean, forest, violet, graphite, midnight

    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    struct Colors {
        var accent: NSColor
        var accentDeep: NSColor
        var background: NSColor
        var surface: NSColor
        var surfaceRaised: NSColor
    }

    /// Read when colours are drawn; set by `apply`.
    nonisolated(unsafe) static var current: AppTheme = AppTheme(rawValue: UserDefaults.standard.string(forKey: "theme") ?? "") ?? .ocean

    /// The swatch in Settings.
    var swatch: Color { Color(nsColor: colors(dark: true).accent) }

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor { NSColor(red: r, green: g, blue: b, alpha: 1) }

    func colors(dark: Bool) -> Colors {
        // Neutral backgrounds (Ember's), tinted a little toward each theme's hue.
        func base(_ tint: (CGFloat, CGFloat, CGFloat)) -> (NSColor, NSColor, NSColor) {
            if dark {
                return (Self.rgb(0.075 + tint.0, 0.075 + tint.1, 0.085 + tint.2),
                        Self.rgb(0.115 + tint.0, 0.115 + tint.1, 0.13 + tint.2),
                        Self.rgb(0.16 + tint.0, 0.16 + tint.1, 0.18 + tint.2))
            }
            return (Self.rgb(0.955 + tint.0 / 2, 0.955 + tint.1 / 2, 0.955 + tint.2 / 2), NSColor(white: 1, alpha: 1),
                    Self.rgb(0.93 + tint.0 / 2, 0.93 + tint.1 / 2, 0.93 + tint.2 / 2))
        }
        let accent: NSColor, deep: NSColor, tint: (CGFloat, CGFloat, CGFloat)
        switch self {
        case .ember:
            (accent, deep, tint) = (Self.rgb(1.0, 0.37, 0.13), Self.rgb(0.78, 0.20, 0.05), (0, 0, 0))
        case .ocean:
            (accent, deep, tint) = (Self.rgb(0.18, 0.55, 1.0), Self.rgb(0.07, 0.36, 0.78), (-0.01, 0.0, 0.025))
        case .forest:
            (accent, deep, tint) = (Self.rgb(0.20, 0.72, 0.42), Self.rgb(0.08, 0.50, 0.26), (-0.01, 0.012, -0.005))
        case .violet:
            (accent, deep, tint) = (Self.rgb(0.58, 0.40, 1.0), Self.rgb(0.40, 0.22, 0.82), (0.008, -0.005, 0.025))
        case .graphite:
            // Follows the macOS accent colour (System Settings > Appearance).
            (accent, deep, tint) = (.controlAccentColor, NSColor.controlAccentColor.blended(withFraction: 0.3, of: .black) ?? .controlAccentColor, (0, 0, 0))
        case .midnight:
            (accent, deep, tint) = (Self.rgb(0.92, 0.33, 0.45), Self.rgb(0.70, 0.17, 0.30), (0, 0, 0))
        }
        var (background, surface, raised) = base(tint)
        if self == .midnight && dark {
            (background, surface, raised) = (Self.rgb(0.02, 0.02, 0.025), Self.rgb(0.055, 0.055, 0.065), Self.rgb(0.10, 0.10, 0.115))
        }
        return Colors(accent: accent, accentDeep: deep, background: background, surface: surface, surfaceRaised: raised)
    }

    @MainActor static func apply(_ value: AppTheme) {
        UserDefaults.standard.set(value.rawValue, forKey: "theme")
        current = value
        AppIcon.apply()
    }
}

/// The app icon in the theme's colours (AppIconArt). The Dock shows it while the app runs; Finder and Launchpad keep the
/// bundle's Ocean icon. Welcome and About show the same image as the Dock.
@MainActor
enum AppIcon {
    /// Settings > Appearance > Match the Dock icon to the theme.
    static let settingKey = "themedIcon"
    static var themed: Bool { UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true }

    private static var cache: [String: NSImage] = [:]

    /// The theme's icon, cached per theme and accent colour (Graphite follows the macOS accent colour).
    static func image(for theme: AppTheme) -> NSImage {
        let colors = theme.colors(dark: true)
        let accent = colors.accent.usingColorSpace(.sRGB) ?? colors.accent
        let key = "\(theme.rawValue) \(accent.redComponent) \(accent.greenComponent) \(accent.blueComponent)"
        if let image = cache[key] { return image }
        // Drawn once into a bitmap (1024 px for a 512 pt image): SwiftUI draws a drawing-handler image over a pale
        // square in light appearance, and the Dock wants pixels anyway.
        let pixels = 1024
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: 512, height: 512)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        AppIconArt.image(accent: colors.accent, deep: colors.accentDeep, size: 1024).draw(in: NSRect(x: 0, y: 0, width: 512, height: 512))
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        cache[key] = image
        return image
    }

    /// What the Dock shows now: the current theme's icon, or Ocean (the bundle's) with the setting off.
    static var current: NSImage { image(for: themed ? AppTheme.current : .ocean) }

    static func apply() {
        NSApp.applicationIconImage = themed ? image(for: AppTheme.current) : nil
    }

    /// At launch: set the icon and follow changes of the macOS accent colour (Graphite).
    static func start() {
        apply()
        NotificationCenter.default.addObserver(forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { apply() }
        }
    }
}

extension View {
    /// Rebuilds a window's content when the theme changes, so every colour is drawn again. Also hides the focus ring
    /// (`quietFocus`), and opens the window on the launcher's display (WindowPlaces).
    func themed() -> some View { modifier(ThemedWindow()).quietFocus() }

    /// No blue focus rectangle on a clicked button or menu. With keyboard navigation on (System Settings > Keyboard)
    /// the ring shows once Tab is pressed and hides at the next click, as browsers do (focus-visible): a window that
    /// just opened shows none. Tab and Return work either way.
    func quietFocus() -> some View { modifier(QuietFocus()) }
}

private struct QuietFocus: ViewModifier {
    @ObservedObject private var keyboard = KeyboardFocus.shared
    func body(content: Content) -> some View {
        content.focusEffectDisabled(!(keyboard.visible && NSApp.isFullKeyboardAccessEnabled))
    }
}

/// Whether the user is moving around with the keyboard: set by Tab (and Shift-Tab), cleared by a click.
final class KeyboardFocus: ObservableObject {
    static let shared = KeyboardFocus()
    @Published private(set) var visible = false
    private var monitor: Any?

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            let tab = event.type == .keyDown && event.keyCode == 48
            if tab && !self.visible { self.visible = true }
            if event.type != .keyDown && self.visible { self.visible = false }
            return event
        }
    }
}

private struct ThemedWindow: ViewModifier {
    @ObservedObject private var state = AppState.shared
    func body(content: Content) -> some View { content.id(state.theme).background(WindowPlaceTag()) }
}

/// System / Light / Dark. System follows macOS.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .system: return "desktopcomputer"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    static var current: AppAppearance {
        AppAppearance(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "") ?? .system
    }

    @MainActor static func apply(_ value: AppAppearance) {
        UserDefaults.standard.set(value.rawValue, forKey: "appearance")
        let appearance: NSAppearance? = switch value {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
        NSApp.appearance = appearance
        for window in NSApp.windows { window.appearance = appearance }
    }
}

/// The ember Play button.
struct EmberButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var prominent = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                Capsule().fill(
                    LinearGradient(colors: configuration.isPressed ? [Theme.emberDeep, Theme.emberDeep] : [Theme.ember, Theme.emberDeep],
                                   startPoint: .top, endPoint: .bottom)
                )
            )
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.15)))
            .shadow(color: Theme.ember.opacity(prominent && isEnabled ? 0.45 : 0), radius: 10, y: 2)
            .opacity(isEnabled ? 1 : 0.45)
    }
}

/// Quiet secondary button.
struct QuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var destructive = false
    /// A smaller button for a secondary line of a row (the store rows' install folder line).
    var small = false
    /// Fills the width it is given, its name centred (the game window's cover buttons share one column).
    var fullWidth = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: small ? 11 : 12, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .foregroundStyle(destructive ? Theme.error : small ? Theme.textSecondary : Theme.text)
            .opacity(isEnabled ? 1 : 0.4)
            .padding(.horizontal, fullWidth ? 4 : small ? 7 : 10)
            .padding(.vertical, small ? 2 : 5)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(configuration.isPressed ? Theme.fillStrong : Theme.fill))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Theme.stroke))
    }
}

/// Every input box in the app (to-do: boxes too dark in dark mode; 43: no blue focus ring): a soft fill, a thin
/// outline, the theme colour while typing.
struct FieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        FieldChrome { configuration.textFieldStyle(.plain) }
    }
}

extension TextFieldStyle where Self == FieldStyle {
    static var mgt: FieldStyle { FieldStyle() }
}

private struct FieldChrome<Content: View>: View {
    @ViewBuilder var content: Content
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        content
            .focused($focused)
            .focusEffectDisabled()
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.fieldFill))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(focused ? Theme.ember : Theme.fieldStroke, lineWidth: focused ? 1.5 : 1))
            .opacity(isEnabled ? 1 : 0.5)
            .animation(.easeOut(duration: 0.12), value: focused)
    }
}

/// Segmented control in the ember accent (the system one follows the blue system accent).
struct EmberSegmented<Value: Hashable>: View {
    @Binding var selection: Value
    var options: [(Value, String)]
    var symbols: [String]? = nil
    var compact = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { index in
                let (value, title) = options[index]
                let selected = value == selection
                Button { selection = value } label: {
                    Group {
                        if let symbols {
                            Image(systemName: symbols[index]).font(.system(size: 11, weight: .semibold))
                        } else {
                            Text(title).font(.system(size: 12, weight: selected ? .semibold : .regular))
                        }
                    }
                    .foregroundStyle(selected ? Color.white : Theme.textSecondary)
                    .padding(.horizontal, compact ? 8 : 14)
                    .padding(.vertical, compact ? 3 : 5)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selected ? Theme.ember.opacity(0.9) : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                // Icon-only segments name themselves on hover.
                .help(symbols != nil ? title : "")
                .accessibilityLabel(title)
                .help(title)
                .accessibilityLabel(title)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.stroke))
    }
}

/// A small label used on tiles (driver, store).
struct DriverBadge: View {
    var text: String
    var warning: Bool

    var body: some View {
        HStack(spacing: 4) {
            if warning {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9, weight: .bold))
            }
            Text(text).lineLimit(1)
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(warning ? Theme.warning : Theme.textSecondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(warning ? Theme.warning.opacity(0.14) : Theme.fill))
        .overlay(Capsule().strokeBorder(warning ? Theme.warning.opacity(0.5) : Theme.stroke))
        .help("Graphics")
    }
}

struct StoreBadge: View {
    var store: Store

    var body: some View {
        Text(store.badge)
            .font(.system(size: 9, weight: .heavy))
            .kerning(0.4)
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Capsule().fill(fill))
            .help(store.title)
    }

    private var fill: Color {
        switch store {
        case .gog: return Color(red: 0.52, green: 0.2, blue: 0.75)
        case .epic: return Color(white: 0.2)
        case .amazon: return Color(red: 0.0, green: 0.45, blue: 0.62)
        case .xbox: return Color(red: 0.06, green: 0.49, blue: 0.06)
        }
    }
}

/// A store's square icon, for places where the store's name stands beside it (Settings › Accounts, sign-in, install
/// window). The store's own mark, unchanged, in white on the store's colour (Resources/StoreIcons, from Simple Icons;
/// licenses/StoreIcons.txt); Xbox's mark is a PNG made from Wikipedia's logo; a store without a mark gets its first letter. Lists without the name keep
/// StoreBadge.
struct StoreIcon: View {
    var store: Store
    var size: CGFloat = 22

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(fill)
            .frame(width: size, height: size)
            .overlay {
                if let mark = Self.mark(store) {
                    Image(nsImage: mark).renderingMode(.template).resizable().scaledToFit()
                        .foregroundStyle(.white).padding(size * 0.12)
                } else {
                    Text(String(store.title.prefix(1))).font(.system(size: size * 0.6, weight: .heavy)).foregroundStyle(.white)
                }
            }
            .help(store.title)
            .accessibilityLabel(store.title)
    }

    /// The colours Simple Icons records for the marks; Xbox keeps its badge green.
    private var fill: Color {
        switch store {
        case .gog: return Color(red: 0x86 / 255, green: 0x32 / 255, blue: 0x8A / 255)
        case .epic: return Color(red: 0x31 / 255, green: 0x31 / 255, blue: 0x31 / 255)
        case .amazon: return Color(red: 0xFF / 255, green: 0x99 / 255, blue: 0x00 / 255)
        case .xbox: return Color(red: 0.06, green: 0.49, blue: 0.06)
        }
    }

    private static var cache: [Store: NSImage] = [:]
    @MainActor static func mark(_ store: Store) -> NSImage? {
        if let known = cache[store] { return known }
        // SVG marks from Simple Icons; Xbox is a PNG (white mark with transparency).
        let folder = Paths.resources.appendingPathComponent("StoreIcons")
        guard let image = ["svg", "png"].lazy
            .compactMap({ NSImage(contentsOf: folder.appendingPathComponent("\(store.rawValue).\($0)")) }).first
        else { return nil }
        image.isTemplate = true
        cache[store] = image
        return image
    }
}

struct StatusLabel: View {
    var status: ProfileStatus
    /// For "Works": the driver it works with, shown as "Works (MGT Detroit)".
    var driver: DriverChoice? = nil

    var body: some View {
        Text(status == .works && driver != nil ? "Works (\(DriverStore.shared.title(for: driver!)))" : status.label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(status == .tested || status == .works ? Theme.ready : (status == .testedKnownIssues ? Theme.warning : Theme.textSecondary))
    }
}

/// Download progress ring drawn over a cover.
struct ProgressRing: View {
    var fraction: Double
    var paused: Bool

    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.2), lineWidth: 5)
            Circle()
                .trim(from: 0, to: max(0.02, min(1, fraction)))
                .stroke(paused ? Color.white.opacity(0.6) : Theme.ember, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(paused ? "Paused" : "\(Int(fraction * 100))%")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: 64, height: 64)
        .padding(10)
        .background(Circle().fill(Color.black.opacity(0.55)))
    }
}

struct CoverImage: View {
    var image: NSImage?
    var title: String
    /// List thumbnails: the generated cover shows initials only.
    var compact = false

    var body: some View {
        // A fixed 2:3 frame; the image fills it and is cropped, whatever its own shape.
        Color.black
            .aspectRatio(Theme.coverAspect, contentMode: .fit)
            .overlay {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    GeneratedCover(title: title, compact: compact)
                }
            }
            .clipped()
    }
}

/// The cover of a game without one: a gradient whose colour comes from the name (the same game always gets the same
/// colour, whatever the theme), the name, and a faint controller with "MGT". Drawn, never saved.
struct GeneratedCover: View {
    var title: String
    var compact: Bool
    /// The program's own icon in place of the controller (Covers.makeCover).
    var icon: NSImage?

    private var name: String { title.isEmpty ? "New game" : title }

    /// FNV-1a over the folded name, so the colour stays put between launches.
    private var hue: Double {
        var hash: UInt32 = 2_166_136_261
        for byte in name.lowercased().utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return Double(hash % 360) / 360
    }

    private var initials: String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        return String(words.prefix(2).compactMap(\.first)).uppercased()
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [Color(hue: hue, saturation: 0.45, brightness: 0.36),
                                        Color(hue: (hue + 0.11).truncatingRemainder(dividingBy: 1), saturation: 0.5, brightness: 0.15)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                if compact {
                    Text(initials)
                        .font(.system(size: width * 0.38, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    if let icon {
                        Image(nsImage: icon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: width * 0.42, height: width * 0.42)
                            .position(x: width / 2, y: geometry.size.height * 0.36)
                    } else {
                        VStack(spacing: width * 0.01) {
                            Image(systemName: "gamecontroller")
                                .font(.system(size: width * 0.24))
                                .foregroundStyle(.white.opacity(0.12))
                            Text("MGT")
                                .font(.system(size: max(7, width * 0.045), weight: .semibold))
                                .kerning(width * 0.014)
                                .foregroundStyle(.white.opacity(0.22))
                        }
                        .frame(maxWidth: .infinity)
                        .position(x: width / 2, y: geometry.size.height * 0.3)
                    }
                    VStack(alignment: .leading, spacing: width * 0.03) {
                        Text(name)
                            .font(.system(size: max(10, width * 0.085), weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                        Capsule()
                            .fill(.white.opacity(0.55))
                            .frame(width: width * 0.14, height: max(2, width * 0.012))
                    }
                    .padding(width * 0.08)
                }
            }
        }
        .accessibilityLabel(name)
    }
}

/// A launcher tab's colour (right-click the tab › Tab Color): a fixed set that reads well in light and dark mode. It
/// tints the tab, the bar under it and the launcher's own cover when that is MGT's launcher cover. None: the default look.
enum TabColor: String, CaseIterable, Identifiable {
    case red, orange, yellow, green, teal, blue, purple, pink, graphite

    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    /// The system's colour, with its own light and dark versions: tab and bar fills.
    var color: Color { Color(nsColor: nsColor) }

    private var nsColor: NSColor {
        switch self {
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .teal: .systemTeal
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .pink: .systemPink
        case .graphite: .systemGray
        }
    }

    /// The launcher cover's colours: always dark, so its white name reads in either mode.
    var cover: (top: Color, bottom: Color, glow: Color) {
        let hue: Double, saturation: Double
        switch self {
        case .red: (hue, saturation) = (0.99, 0.70)
        case .orange: (hue, saturation) = (0.07, 0.75)
        case .yellow: (hue, saturation) = (0.13, 0.80)
        case .green: (hue, saturation) = (0.37, 0.65)
        case .teal: (hue, saturation) = (0.50, 0.70)
        case .blue: (hue, saturation) = (0.60, 0.70)
        case .purple: (hue, saturation) = (0.77, 0.60)
        case .pink: (hue, saturation) = (0.92, 0.60)
        case .graphite: (hue, saturation) = (0.60, 0.06)
        }
        return (Color(hue: hue, saturation: saturation, brightness: 0.34),
                Color(hue: hue, saturation: min(1, saturation + 0.1), brightness: 0.15),
                Color(hue: hue, saturation: saturation * 0.7, brightness: 0.95))
    }

    /// A small round swatch for menus (not a template image, so the menu keeps its colour).
    var swatch: NSImage {
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            self.nsColor.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// The cover of a store launcher (EA app, Rockstar, Ubisoft Connect, Battle.net) without one: the same navy with a
/// soft blue glow for all of them, the launcher's icon in the glow, and its name. Drawn into Covers/made by Covers;
/// with a tab colour it is drawn in the library in that colour instead. Compact (list rows): the icon only.
struct LauncherCover: View {
    var title: String
    var icon: NSImage?
    var tint: TabColor? = nil
    var compact = false

    private static let top = Color(red: 0x1C / 255, green: 0x2B / 255, blue: 0x4A / 255)
    private static let bottom = Color(red: 0x0E / 255, green: 0x18 / 255, blue: 0x30 / 255)
    private static let glow = Color(red: 90 / 255, green: 140 / 255, blue: 230 / 255)

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let colors: (top: Color, bottom: Color, glow: Color) = tint?.cover ?? (Self.top, Self.bottom, Self.glow)
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [colors.top, colors.bottom], startPoint: UnitPoint(x: 0.4, y: 0), endPoint: UnitPoint(x: 0.6, y: 1))
                RadialGradient(colors: [colors.glow.opacity(0.35), colors.glow.opacity(0)], center: UnitPoint(x: 0.5, y: compact ? 0.5 : 0.34),
                               startRadius: 0, endRadius: width * 0.62)
                Group {
                    if let icon {
                        Image(nsImage: icon).resizable().scaledToFit()
                    } else {
                        Image(systemName: "gamecontroller").resizable().scaledToFit().foregroundStyle(.white.opacity(0.25))
                            .padding(width * 0.06)
                    }
                }
                .frame(width: width * (compact ? 0.7 : 0.42), height: width * (compact ? 0.7 : 0.42))
                .position(x: width / 2, y: height * (compact ? 0.5 : 0.36))
                if !compact {
                    VStack(alignment: .leading, spacing: width * 0.03) {
                        Text(title)
                            .font(.system(size: max(10, width * 0.085), weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                        Capsule()
                            .fill(.white.opacity(0.55))
                            .frame(width: width * 0.14, height: max(2, width * 0.012))
                    }
                    .padding(width * 0.08)
                }
            }
        }
        .accessibilityLabel(title)
    }
}

/// A rounded card with a small caps title (Options panel, game window).
struct Card<Content: View>: View {
    var title: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .bold))
                .kerning(0.6)
                .foregroundStyle(Theme.textSecondary)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.stroke))
    }
}

/// NSAlert wrapper. In a debug self test (MGT_AUTORUN) the answer comes from the environment.
@MainActor
enum Alerts {
    /// An alert that needs no answer, opened from the run loop instead of from the current main-queue job: `runModal`
    /// inside a main-queue job (a game's end, a store's completion) holds every other main-queue job (log lines,
    /// status, background results) until the user closes it; seen as a 46 s stall after Hogwarts Legacy quit.
    static func notify(_ title: String, _ message: String, style: NSAlert.Style = .warning) {
        RunLoop.main.perform(inModes: [.default]) { _ = show(title, message, style: style) }
    }

    /// A question asked from the run loop, for the same reason as `notify`: the answer comes back to `then`. Use it
    /// in completions of store tools and other helpers (they run as main-queue jobs).
    static func ask(_ title: String, _ message: String, buttons: [String] = ["OK"], style: NSAlert.Style = .warning,
                    then: @escaping (Int) -> Void = { _ in }) {
        RunLoop.main.perform(inModes: [.default]) { then(show(title, message, buttons: buttons, style: style)) }
    }

    /// `red`: the index of a button that ends something (drawn red); with it, put "Cancel" first, as the default.
    @discardableResult
    static func show(_ title: String, _ message: String, buttons: [String] = ["OK"], style: NSAlert.Style = .warning,
                     red: Int? = nil) -> Int {
        if let index = AutoRun.answer(alertTitle: title, message: message, buttons: buttons) {
            return index
        }
        let alert = NSAlert.themed()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        for button in buttons { alert.addButton(withTitle: button) }
        // A button that stops something ("Stop All", a launcher's own "Stop …") ends running programs.
        if buttons.count > 1, buttons[0].hasPrefix("Stop ")
            || ["Close and Quit", "Close, Pause Downloads and Quit", "Cancel Download", "Remove", "Delete Profile",
                "Uninstall", "Sign Out"].contains(buttons[0]) {
            alert.buttons.first?.hasDestructiveAction = true
        }
        if let red, alert.buttons.indices.contains(red) { alert.buttons[red].hasDestructiveAction = true }
        let response = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return Int(response)
    }
}

/// Selectable, monospaced, colour-coded log. Follows new lines when `follow` is on.
struct LogText: NSViewRepresentable {
    var lines: [String]
    var follow: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 6)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        let key = lines.count.hashValue ^ (lines.last?.hashValue ?? 0) ^ (lines.first?.hashValue ?? 0)
        guard context.coordinator.key != key else { return }
        context.coordinator.key = key
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let text = NSMutableAttributedString()
        for line in lines {
            let color = Theme.nsColor(Engine.kind(of: line))
            text.append(NSAttributedString(string: line + "\n", attributes: [.font: font, .foregroundColor: color]))
        }
        textView.textStorage?.setAttributedString(text)
        if follow { textView.scrollToEndOfDocument(nil) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var key = 0 }
}

/// A collapsible section whose whole title row (title, detail, arrow) is one click target, with a hover highlight and
/// the arrow on the right turning down when open. It replaces SwiftUI's DisclosureGroup, which opens only
/// on its small arrow. Keyboard: the row is a button (Space or Return when focused).
/// An optional accessory (a control in the title row, e.g. Display's Standard / Hi Res switch) sits between the label
/// and the arrow, outside the click target: using it never opens or closes the section.
struct CollapsibleSection<Content: View, Label: View, Accessory: View>: View {
    @Binding var isExpanded: Bool
    private let content: () -> Content
    private let label: () -> Label
    private let accessory: () -> Accessory
    /// The open content is inset on both sides, as the title row is (the game window's grid); else on the left only.
    private let insetBothSides: Bool
    @State private var hovering = false

    init(isExpanded: Binding<Bool>, insetBothSides: Bool = false, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder label: @escaping () -> Label, @ViewBuilder accessory: @escaping () -> Accessory) {
        _isExpanded = isExpanded
        self.insetBothSides = insetBothSides
        self.content = content
        self.label = label
        self.accessory = accessory
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(action: toggle) { label().contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                accessory()
                Button(action: toggle) {
                    HStack(spacing: 0) {
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
                .help(isExpanded ? "Hide" : "Show")
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hovering ? Theme.surfaceRaised : Color.clear))
            .onHover { hovering = $0 }
            if isExpanded {
                content().padding(.top, 4).padding(insetBothSides ? Edge.Set.horizontal : .leading, 6)
            }
        }
    }

    private func toggle() {
        withAnimation(.easeOut(duration: 0.15)) { isExpanded.toggle() }
    }
}

extension CollapsibleSection where Accessory == EmptyView {
    init(isExpanded: Binding<Bool>, insetBothSides: Bool = false, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder label: @escaping () -> Label) {
        self.init(isExpanded: isExpanded, insetBothSides: insetBothSides, content: content, label: label, accessory: { EmptyView() })
    }
}

@MainActor extension NSAlert {
    /// An alert with the app's current icon (the theme's, as the Dock shows it), not the bundle's Ocean icon.
    static func themed() -> NSAlert {
        let alert = NSAlert()
        alert.icon = AppIcon.current
        return alert
    }
}
