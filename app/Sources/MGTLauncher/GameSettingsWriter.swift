import AppKit
import Foundation

/// Writes the chosen window mode into a game's own settings file (profile `settingsFile`), for games that read it
/// only from there. Only the mode attribute changes; the rest of the file stays as the game saved it. With no file
/// yet (a first start), a one-line file with the mode and a size that fits the screen is written; the game adds
/// its other settings itself.
enum GameSettingsWriter {
    @MainActor static func apply(_ file: GameSettingsFile, mode: DisplayMode, game: Game) {
        guard let value = file.modes[mode.rawValue] else { return }
        let url = Saves.userFolder(game).appendingPathComponent(file.path)
        let name = game.name.isEmpty ? "The game" : game.name
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            guard let data = fm.contents(atPath: url.path) else { return }
            let utf8 = String(data: data, encoding: .utf8)
            guard let text = utf8 ?? String(data: data, encoding: .isoLatin1) else { return }
            let updated = setAttribute(file.modeAttribute, to: value, inElement: file.element, of: text)
            guard updated != text else { return }
            do {
                try updated.data(using: utf8 != nil ? .utf8 : .isoLatin1)?.write(to: url, options: .atomic)
                Engine.shared.report("log \(name): window mode \(mode.title) set in the game's settings file")
            } catch {
                Engine.shared.report("log \(name): could not set the window mode in \(url.path): \(error.localizedDescription)")
            }
            return
        }
        var attributes = ["\(file.modeAttribute)=\"\(value)\""]
        if let width = file.widthAttribute, let height = file.heightAttribute {
            let size = firstStartSize(mode: mode, hiRes: game.hiResDisplay, on: GameDisplay.screen(for: game))
            attributes += ["\(width)=\"\(size.width)\"", "\(height)=\"\(size.height)\""]
        }
        let line = "<\(file.element) \(attributes.joined(separator: " ")) />\n"
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(line.utf8).write(to: url, options: .atomic)
            Engine.shared.report("log \(name): first start, wrote \(mode.title) \(attributes.dropFirst().joined(separator: " ")) to the game's settings file")
        } catch {
            Engine.shared.report("log \(name): could not write \(url.path): \(error.localizedDescription)")
        }
    }

    /// Sets `attribute` in the first `<element ...>` tag, adding the attribute or the element when missing.
    static func setAttribute(_ attribute: String, to value: String, inElement element: String, of text: String) -> String {
        let tagPattern = "<\(NSRegularExpression.escapedPattern(for: element))\\b[^>]*>"
        guard let tagRegex = try? NSRegularExpression(pattern: tagPattern),
              let tagMatch = tagRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let tagRange = Range(tagMatch.range, in: text) else {
            let separator = text.isEmpty || text.hasSuffix("\n") ? "" : "\n"
            return text + separator + "<\(element) \(attribute)=\"\(value)\" />\n"
        }
        let tag = String(text[tagRange])
        let attributePattern = "(\\s\(NSRegularExpression.escapedPattern(for: attribute))\\s*=\\s*\")[^\"]*(\")"
        let newTag: String
        if let attributeRegex = try? NSRegularExpression(pattern: attributePattern),
           attributeRegex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) != nil {
            newTag = attributeRegex.stringByReplacingMatches(in: tag, range: NSRange(tag.startIndex..., in: tag),
                                                             withTemplate: "$1\(NSRegularExpression.escapedTemplate(for: value))$2")
        } else {
            let insertAt = tag.index(tag.startIndex, offsetBy: element.count + 1)
            newTag = String(tag[..<insertAt]) + " \(attribute)=\"\(value)\"" + String(tag[insertAt...])
        }
        return text.replacingCharacters(in: tagRange, with: newTag)
    }

    /// The size of the screen the game opens on, as it sees it (points with Standard, pixels with Hi Res). A window gets the
    /// largest common 16:9 size that leaves room for the title bar and Dock.
    @MainActor static func firstStartSize(mode: DisplayMode, hiRes: Bool, on screen: NSScreen?) -> (width: Int, height: Int) {
        let scale = hiRes ? (screen?.backingScaleFactor ?? 1) : 1
        let width = Int((screen?.frame.width ?? 1920) * scale)
        let height = Int((screen?.frame.height ?? 1080) * scale)
        guard mode == .windowed else { return (width, height) }
        let sizes = [(3840, 2160), (2560, 1440), (1920, 1080), (1600, 900), (1280, 720)]
        return sizes.first { Double($0.0) <= Double(width) * 0.85 && Double($0.1) <= Double(height) * 0.85 } ?? (1280, 720)
    }
}
