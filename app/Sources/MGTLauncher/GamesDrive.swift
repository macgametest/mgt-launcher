import Foundation

/// The letter of a store launcher's games drive. It is chosen when the launcher is installed and kept in the launcher's
/// Wine setup, in a small file that goes along when the setup is moved or exported. launch.py writes the same file
/// (set_games_drive). A setup without it was made before letters could be chosen: it has the profile's old letter, which
/// its installed games have in their saved paths.
enum GamesDrive {
    static let fileName = ".mgt-games-drive"
    /// Where the letter's link leads while no games folder is chosen (launch.py HELD_DRIVE): to nothing. The link keeps
    /// Wine from giving the letter to a mounted disk image; everywhere here the letter counts as free.
    static let held = "../.mgt-games-drive-not-chosen"
    /// The letters launch.py accepts: C: is Windows' own drive, Z: the whole Mac.
    static let all = "DEFGHIJKLMNOPQRSTUVWXY".map(String.init)

    static func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let letter = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1).uppercased()
        return all.contains(letter) ? letter : nil
    }

    static func saved(in setup: URL) -> String? {
        clean(try? String(contentsOf: setup.appendingPathComponent(fileName), encoding: .utf8))
    }

    static func save(_ letter: String, in setup: URL) throws {
        try Data((letter + "\n").utf8).write(to: setup.appendingPathComponent(fileName), options: .atomic)
    }

    /// The letter of `setup`, or the one a new setup starts with (`standard`). Nil: the launcher has no games drive.
    static func letter(standard: String?, old: String?, in setup: URL?) -> String? {
        guard let standard = clean(standard) else { return nil }
        guard let setup else { return standard }
        return saved(in: setup) ?? clean(old) ?? standard
    }

    private static func isThere(_ name: String, in setup: URL) -> Bool {
        // The link itself: what it leads to may be on a disk that is away.
        (try? FileManager.default.attributesOfItem(atPath: setup.appendingPathComponent("dosdevices/\(name)").path)) != nil
    }

    /// The folder that is drive `letter`; nil when there is none. A letter Wine gave a disk has a second link ("g::", to
    /// the disk's device) and is no games drive.
    static func folder(_ letter: String, in setup: URL) -> URL? {
        let name = letter.lowercased() + ":"
        guard !isThere(name + ":", in: setup), let target = try? FileManager.default.destinationOfSymbolicLink(
            atPath: setup.appendingPathComponent("dosdevices/\(name)").path), target != held else { return nil }
        return URL(fileURLWithPath: target, isDirectory: true)
    }

    static func isTaken(_ letter: String, in setup: URL) -> Bool {
        let name = letter.lowercased() + ":"
        if isThere(name + ":", in: setup) { return true }
        let target = try? FileManager.default.destinationOfSymbolicLink(
            atPath: setup.appendingPathComponent("dosdevices/\(name)").path)
        return target != held && isThere(name, in: setup)
    }

    /// The letters to choose from: `standard` first, then the rest by the alphabet; only free ones, and the one in use.
    static func choices(standard: String?, current: String?, in setup: URL?) -> [String] {
        let first = clean(standard).map { [$0] } ?? []
        return (first + all.filter { !first.contains($0) }).filter { letter in
            guard let setup else { return true }
            return letter == current && folder(letter, in: setup) != nil || !isTaken(letter, in: setup)
        }
    }
}
