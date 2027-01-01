import Foundation

/// What mgt-starter.exe, our own small program above every started game and store launcher, has written about the run:
/// which programs started, which opened a window, and how they ended (its source, engine/mgt-starter.c, lists the lines). It is told by
/// Windows itself, so nothing here is worked out from process lists. A program that leaves the starter's group is not seen.
struct StarterReport: Equatable, Sendable {
    static let program = "mgt-starter.exe"

    struct Program: Equatable, Sendable {
        var number: UInt32
        var startedBy: UInt32
        /// From Windows' own folder: never the game.
        var isWines: Bool
        var name: String
        /// Its file as a Mac path, as the setup's drives give it (links not followed).
        var file: String?
        var hasWindow = false
        var hadWindow = false
        var code: UInt32?
    }

    /// In the order they started. A number can be given again after its program has ended.
    private(set) var programs: [Program] = []
    private(set) var failed = false
    /// No program of the game is left.
    private(set) var done = false
    private(set) var mainCode: UInt32?
    private(set) var news: [String] = []

    /// It started the game, so its word counts.
    var follows: Bool { !failed && !programs.isEmpty }
    var game: [Program] { programs.filter { !$0.isWines } }
    var everWindow: Bool { game.contains(where: \.hadWindow) }
    /// How the game ended: the code of its last program that had a window (a small launcher often ends with 0 before
    /// its game does), else of the program that was started. A crash of one of them counts before that: a crash reporter
    /// that opens afterwards ends with 0.
    var exitCode: UInt32? {
        let shown = game.filter(\.hadWindow).compactMap(\.code)
        return shown.last { $0 >= 0xC0000000 } ?? shown.last ?? mainCode
    }
    /// The same for some programs of a launcher's session, which has no one program that was started.
    static func ending(of programs: [Program]) -> UInt32? {
        let shown = programs.filter(\.hadWindow).compactMap(\.code)
        return shown.last { $0 >= 0xC0000000 } ?? shown.last ?? programs.compactMap(\.code).last
    }

    init(_ text: String) {
        // The last line can be half written.
        for line in text.components(separatedBy: "\n").dropLast() {
            let words = line.trimmingCharacters(in: .whitespaces).split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let what = words.first else { continue }
            let number = words.count > 1 ? UInt32(words[1]) : nil
            let index = number.flatMap { wanted in programs.lastIndex { $0.number == wanted && $0.code == nil } }
            switch what {
            case "failed": failed = true
            case "done": done = true
            case "main-ended": mainCode = words.count > 1 ? Self.code(words[1]) : nil
            case "started":
                guard let number, words.count > 4, let parent = UInt32(words[2]) else { continue }
                let program = Program(number: number, startedBy: parent, isWines: words[3] == "wine", name: words[4...].joined(separator: " "))
                programs.append(program)
                if !program.isWines { news.append("\(program.name) started") }
            case "file":
                if let index, words.count > 2 { programs[index].file = line.split(separator: " ", maxSplits: 2).last.map { $0.trimmingCharacters(in: .newlines) } }
            case "window":
                guard let index else { continue }
                if !programs[index].hadWindow { news.append("\(programs[index].name) opened a window (\(words.count > 2 ? words[2] : ""))") }
                programs[index].hasWindow = true
                programs[index].hadWindow = true
            case "no-window":
                if let index { programs[index].hasWindow = false }
            case "ended":
                guard let index, words.count > 2 else { continue }
                programs[index].code = Self.code(words[2]) ?? 0
                programs[index].hasWindow = false
                if !programs[index].isWines { news.append("\(programs[index].name) ended, exit \(Self.text(programs[index].code ?? 0))") }
            default: break
            }
        }
    }

    func news(since earlier: StarterReport?) -> [String] { Array(news.dropFirst(earlier?.news.count ?? 0)) }

    /// Whether the game is open, and whether it still runs. `seen`, `inFolder`, `named`: what the app's own looks say (a
    /// window of the run; one from the game's folder; a program with one of the game's names). They only add to the
    /// starter's word, for a program that left its group. Nil: the starter said nothing, those looks decide alone.
    func state(seen: Bool, inFolder: Bool, named: Bool) -> (visible: Bool, alive: Bool)? {
        guard follows else { return nil }
        if done { return (inFolder && seen, inFolder || named) }
        return (game.contains(where: \.hasWindow) || (seen && inFolder), true)
    }

    private static func code(_ text: String) -> UInt32? { UInt32(text.dropFirst(text.hasPrefix("0x") ? 2 : 0), radix: 16) }
    /// Windows' error codes are known by their hexadecimal form (0xC0000005), a program's own small ones by their number.
    static func text(_ code: UInt32) -> String { code < 0x10000 ? "\(code)" : String(format: "0x%08X", code) }

    static func read(_ file: URL) -> StarterReport? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return StarterReport(text)
    }

    /// The file for a new run, in the Logs folder. The newest 100 stay.
    static func newFile(title: String) -> URL {
        prune()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return folder.appendingPathComponent(LogFolder.safeName("\(formatter.string(from: Date())) \(title)") + ".txt")
    }

    private static var folder: URL { Paths.logs.appendingPathComponent("Starter", isDirectory: true) }

    private static func prune() {
        let folder = folder
        DispatchQueue.global(qos: .utility).async {
            let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "txt" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
            for file in files.dropFirst(100) { try? FileManager.default.removeItem(at: file) }
        }
    }
}
