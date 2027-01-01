import Foundation

/// What the starter's report says about the games of one open store launcher: which run, and how one ended. The launcher
/// starts its games itself, so they belong to the starter above the launcher (mgt-starter.c). A game MGT Launcher hands to
/// a launcher that is already open starts beside it; when the launcher does not start it again itself, only the app's
/// looks at the running programs see it.
struct LauncherReport: Equatable, Sendable {
    /// One of a launcher's games that has ended: every program of it, or its last one.
    struct End: Equatable, Sendable {
        var game: String
        /// The first of its programs since it last ran.
        var began: Date
        var hadWindow: Bool
        var code: UInt32
        /// Its programs, lowercased.
        var names: Set<String>
        var crashed: Bool { code >= 0xC0000000 }
    }

    private(set) var report = StarterReport("")
    /// Each program's owner by its place in `report.programs`: the game's or launcher's library id.
    private(set) var owners: [Int: ProgramPlace] = [:]
    /// Games that run now, by library id: when they were first seen, and the first of their programs.
    private(set) var running: [String: (began: Date, first: Int)] = [:]
    /// When each of a game's programs ended, by game and file name: macOS can show it a moment longer.
    private var gone: [String: [String: Date]] = [:]
    /// How long a program that has ended is not taken for running because macOS still lists it.
    static let goneFor: TimeInterval = 15

    static func == (a: LauncherReport, b: LauncherReport) -> Bool { a.report == b.report && a.owners == b.owners }

    /// Takes in a newer reading of the file; returns the games that have ended since the last one. `owner`: whose program
    /// a file is.
    mutating func take(_ newer: StarterReport, owner: (String) -> ProgramPlace?, now: Date = Date()) -> [End] {
        let before = report
        report = newer
        var ends: [End] = []
        for (index, program) in newer.programs.enumerated() {
            if owners[index] == nil, !program.isWines, let file = program.file, let place = owner(file) { owners[index] = place }
            guard let place = owners[index], place.kind == .game else { continue }
            if program.code == nil {
                if running[place.id] == nil { running[place.id] = (now, index) }
            } else if index >= before.programs.count || before.programs[index].code == nil {
                // It ran and ended, perhaps wholly between two looks.
                if running[place.id] == nil { running[place.id] = (now, index) }
                gone[place.id, default: [:]][program.name.lowercased()] = now
            }
        }
        for (game, run) in running where !alive(game) {
            let its = newer.programs.enumerated().filter { $0.offset >= run.first && owners[$0.offset]?.id == game }.map(\.element)
            ends.append(End(game: game, began: run.began, hadWindow: its.contains(where: \.hadWindow), code: StarterReport.ending(of: its) ?? 0,
                            names: Set(its.map { $0.name.lowercased() })))
            running.removeValue(forKey: game)
        }
        return ends
    }

    private func alive(_ game: String) -> Bool {
        report.programs.indices.contains { owners[$0]?.id == game && owners[$0]?.kind == .game && report.programs[$0].code == nil }
    }

    /// The names of the game's programs that run, lowercased.
    func names(of game: String) -> Set<String> {
        Set(report.programs.indices.filter { owners[$0]?.id == game && report.programs[$0].code == nil }.map { report.programs[$0].name.lowercased() })
    }

    /// Every program that runs, as "<its folder>\\<file>.exe", lowercased (LauncherSessions.programs).
    var allRunning: Set<String> {
        Set(report.programs.filter { !$0.isWines && $0.code == nil }.compactMap(\.file).map {
            $0.lowercased().split(separator: "/").suffix(2).joined(separator: "\\")
        })
    }

    /// What the app's own look found running of a game, without a program that the starter knows has just ended.
    func corrected(_ found: Set<String>, of game: String, now: Date = Date()) -> Set<String> {
        let names = names(of: game)
        return names.union(found.filter { name in
            names.contains(name) || (gone[game]?[name]).map { now.timeIntervalSince($0) > Self.goneFor } ?? true
        })
    }

    /// Whether the game began from place `index` on: one of its programs, or one with a window that belongs to no game or
    /// launcher the app knows (a game whose folder is not on record).
    func started(_ game: String, since index: Int) -> Bool {
        report.programs.indices.contains {
            $0 >= index && !report.programs[$0].isWines && (owners[$0].map { $0.kind == .game && $0.id == game } ?? report.programs[$0].hadWindow)
        }
    }
}
