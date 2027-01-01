import AppKit

/// The MGT Launcher icon, drawn in code on a 1024 grid (y up). Reference look: the v6 icon set (2026-11-18).
/// The colours come from the theme, so every theme (and Graphite, which follows the macOS
/// accent colour) gets an exact match. Lettering is left out below 64 px.
enum AppIconArt {
    static func image(accent: NSColor, deep: NSColor, size: CGFloat = 1024) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: rect.width / 1024, y: rect.height / 1024)
            draw(ctx, accent: accent, deep: deep, letters: rect.width >= 64, scale: rect.width / 1024)
            return true
        }
    }

    private static func cg(_ c: NSColor, _ alpha: CGFloat = 1) -> CGColor {
        let s = c.usingColorSpace(.sRGB) ?? c
        return CGColor(srgbRed: s.redComponent, green: s.greenComponent, blue: s.blueComponent, alpha: alpha)
    }

    private static func gradient(_ colors: [CGColor], _ locations: [CGFloat]) -> CGGradient {
        CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: locations)!
    }

    /// Apple-like rounded square (superellipse, exponent 5), 824 pt wide on the 1024 grid.
    private static func plate() -> CGPath {
        let p = CGMutablePath()
        for i in 0...240 {
            let t = Double(i) / 240 * 2 * .pi, c = cos(t), s = sin(t)
            let x = 512 + 412 * (c < 0 ? -1 : 1) * pow(abs(c), 2.0 / 5), y = 512 + 412 * (s < 0 ? -1 : 1) * pow(abs(s), 2.0 / 5)
            if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
        }
        p.closeSubpath()
        return p
    }

    /// The controller (v6, 2026-11-18), traced from the v6 icon set. Points are the left half on a top-down grid
    /// (as image pixels), mirrored about x = 512 and turned to y-up here.
    private static func body() -> CGPath {
        // (end, control 1, control 2) per segment, left half, from the top centre round to the bottom centre.
        let left: [(CGPoint, CGPoint, CGPoint)] = [
            (CGPoint(x: 320, y: 321), CGPoint(x: 475, y: 442), CGPoint(x: 400, y: 321)),  // top edge up to the left hump
            (CGPoint(x: 182, y: 640), CGPoint(x: 250, y: 321), CGPoint(x: 185, y: 500)),  // down the outer side
            (CGPoint(x: 255, y: 734), CGPoint(x: 180, y: 700), CGPoint(x: 215, y: 734)),  // bottom of the grip
            (CGPoint(x: 438, y: 606), CGPoint(x: 310, y: 736), CGPoint(x: 375, y: 632)),  // inner side of the grip
            (CGPoint(x: 512, y: 600), CGPoint(x: 465, y: 601), CGPoint(x: 490, y: 600)),  // top of the notch
        ]
        func up(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: 1024 - p.y) }
        func mirror(_ p: CGPoint) -> CGPoint { CGPoint(x: 1024 - p.x, y: 1024 - p.y) }
        let p = CGMutablePath()
        p.move(to: up(CGPoint(x: 512, y: 442)))
        for (end, c1, c2) in left { p.addCurve(to: up(end), control1: up(c1), control2: up(c2)) }
        // The right half: the same segments backwards, mirrored.
        var start = CGPoint(x: 512, y: 442)
        var segments: [(CGPoint, CGPoint, CGPoint, CGPoint)] = []
        for (end, c1, c2) in left { segments.append((start, c1, c2, end)); start = end }
        for (from, c1, c2, _) in segments.reversed() { p.addCurve(to: mirror(from), control1: mirror(c2), control2: mirror(c1)) }
        p.closeSubpath()
        return p
    }

    /// The d-pad (one cross) and the four buttons, on the same grid as `body()`.
    private static func dpadPath() -> CGPath {
        CGPath(roundedRect: CGRect(x: 300, y: 480, width: 47, height: 140), cornerWidth: 9, cornerHeight: 9, transform: nil)
            .union(CGPath(roundedRect: CGRect(x: 253, y: 527, width: 140, height: 46), cornerWidth: 9, cornerHeight: 9, transform: nil))
    }
    private static let buttonCentres: [(CGFloat, CGFloat)] = [(702, 600), (657, 552), (747, 552), (702, 504)]
    private static func buttonsPath() -> CGPath {
        let p = CGMutablePath()
        for (x, y) in buttonCentres { p.addEllipse(in: CGRect(x: x - 24, y: y - 24, width: 48, height: 48)) }
        return p
    }

    /// The controller with its d-pad and buttons cut out, for the "MGT" mark in the status bar.
    /// On the icon's 1024 grid, y up.
    static let controllerCutout: CGPath = body().subtracting(dpadPath().union(buttonsPath()))

    /// `scale`: pixels per grid unit. Shadows are set in pixels (Core Graphics does not scale them with the drawing).
    private static func draw(_ ctx: CGContext, accent: NSColor, deep: NSColor, letters: Bool, scale: CGFloat) {
        let white = NSColor.white, black = NSColor.black
        let top = accent.blended(withFraction: 0.06, of: white) ?? accent
        let bottom = accent.blended(withFraction: 0.05, of: black) ?? accent
        let buttons = accent.blended(withFraction: 0.28, of: black) ?? deep
        let dpad = NSColor(srgbRed: 0.115, green: 0.115, blue: 0.12, alpha: 1).blended(withFraction: 0.18, of: accent) ?? black

        // Plate: near-black with a soft shadow under it and a warm light from the top centre (the same in every theme).
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 30 * scale, color: cg(black, 0.55))
        ctx.addPath(plate()); ctx.setFillColor(cg(NSColor(srgbRed: 0.135, green: 0.135, blue: 0.145, alpha: 1))); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(plate()); ctx.clip()
        ctx.drawLinearGradient(gradient([cg(NSColor(srgbRed: 0.15, green: 0.15, blue: 0.16, alpha: 1)), cg(NSColor(srgbRed: 0.13, green: 0.13, blue: 0.14, alpha: 1))], [0, 1]),
                               start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])
        ctx.saveGState()
        ctx.translateBy(x: 512, y: 924); ctx.scaleBy(x: 0.72, y: 1)
        let warm = NSColor(srgbRed: 0.66, green: 0.58, blue: 0.54, alpha: 1)
        ctx.drawRadialGradient(gradient([cg(warm, 0.85), cg(warm, 0.36), cg(warm, 0.08), cg(warm, 0)], [0, 0.3, 0.65, 1]),
                               startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 420, options: [])
        ctx.restoreGState()
        ctx.restoreGState()
        ctx.addPath(plate()); ctx.setStrokeColor(cg(white, 0.06)); ctx.setLineWidth(3); ctx.strokePath()

        // Controller: a soft shadow, then an almost flat fill.
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -14 * scale), blur: 30 * scale, color: cg(black, 0.45))
        ctx.addPath(body()); ctx.setFillColor(cg(bottom)); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(body()); ctx.clip()
        ctx.drawLinearGradient(gradient([cg(top), cg(bottom)], [0, 1]), start: CGPoint(x: 0, y: 703), end: CGPoint(x: 0, y: 290), options: [])
        // A faint light rim along the top edge.
        ctx.addPath(body()); ctx.setLineWidth(8); ctx.replacePathWithStrokedPath(); ctx.clip()
        ctx.drawLinearGradient(gradient([cg(white, 0.30), cg(white, 0)], [0, 1]), start: CGPoint(x: 0, y: 703), end: CGPoint(x: 0, y: 560), options: [])
        ctx.restoreGState()

        // D-pad (centre 323, 550).
        ctx.setFillColor(cg(dpad))
        ctx.addPath(dpadPath()); ctx.fillPath()

        // Four flat buttons.
        ctx.setFillColor(cg(buttons))
        ctx.addPath(buttonsPath()); ctx.fillPath()

        if letters {
            let font = NSFont.systemFont(ofSize: 78, weight: .heavy)
            let kern: CGFloat = 22
            let text = NSAttributedString(string: "MGT", attributes: [.font: font, .foregroundColor: white, .kern: kern])
            let width = text.size().width - kern
            text.draw(at: CGPoint(x: 512 - width / 2, y: 1024 - 714 + font.descender))
        }
    }
}
