// Draws MGT Launcher's app icon for the build: the Ocean icon (the default theme) in every iconset size, from the same
// code the app uses for its themed Dock icon (Sources/MGTLauncher/AppIconArt.swift, compiled together with this file).
// Each size is drawn directly, so 32 px and smaller leave out the lettering. Games without a cover get one drawn in the
// app (GeneratedCover). Usage: make_art <output folder>
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let iconset = output.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

// Ocean's accent and deep colours, as AppTheme.ocean in Theme.swift.
let accent = NSColor(srgbRed: 0.18, green: 0.55, blue: 1.0, alpha: 1)
let deep = NSColor(srgbRed: 0.07, green: 0.36, blue: 0.78, alpha: 1)

func png(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    AppIconArt.image(accent: accent, deep: deep, size: CGFloat(pixels)).draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try! png(size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try! png(size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
try! png(1024).write(to: output.appendingPathComponent("icon-1024.png"))
