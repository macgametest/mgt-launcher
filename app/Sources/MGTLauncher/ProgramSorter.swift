import Darwin
import Foundation

/// A folder whose programs belong to a game or a store launcher. `folder` is a real path, lowercased, without a slash
/// at its end (ProgramSorter.real).
struct ProgramPlace: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case game
        /// A store launcher's own programs.
        case launcher
        /// Where a launcher puts games inside its own folder, or a game's installer inside the game's: its programs
        /// are neither.
        case gamesFolder
    }
    var folder: String
    var kind: Kind
    /// The game's or launcher's library id.
    var id: String
}

/// A running process on one of the app's Wines, told from a later one with the same number by its start time.
struct ProgramKey: Hashable, Sendable {
    var pid: Int32
    /// Microseconds since 1970.
    var started: UInt64
}

/// What runs on the app's Wines, sorted into games, store launchers, other Windows programs and Wine's own.
struct SortedPrograms: Equatable, Sendable {
    struct Program: Hashable, Sendable {
        var key: ProgramKey
        /// The program's file name, lowercased.
        var file: String
    }
    /// By library id.
    var games: [String: Set<Program>] = [:]
    var launchers: [String: Set<Program>] = [:]
    var others: Set<Program> = []
    /// Programs with several .exe files open and none that is clearly their own. Never a game, never stopped with one.
    var unclear: Set<ProgramKey> = []
    /// Wine's own programs and wineserver.
    var helpers = 0

    /// Every process that is not Wine's own.
    var programCount: Int {
        games.values.reduce(0) { $0 + $1.count } + launchers.values.reduce(0) { $0 + $1.count } + others.count + unclear.count
    }
}

/// Tells which program a Wine process is by the .exe file it has mapped, as macOS reports it, not by its command line:
/// Wine shows a program's Windows command line there, which can be a file name only, arguments only, or name another
/// program. No permission is needed, the process is not stopped, and none of its memory is read.
final class ProgramSorter: @unchecked Sendable {
    static let shared = ProgramSorter()

    private let lock = NSLock()
    /// Each process's own file, kept from the first look that was clear: a launcher can open a game's .exe later.
    private var known: [ProgramKey: String] = [:]

    // MARK: Sorting (no system calls but `real`)

    /// A path as places and files are compared: links followed, lowercased.
    static func real(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        var text = path
        if let resolved = realpath(path, nil) {
            text = String(cString: resolved)
            free(resolved)
        }
        text = text.lowercased()
        while text.count > 1, text.hasSuffix("/") { text.removeLast() }
        return text
    }

    static func inside(_ file: String, _ folder: String) -> Bool {
        !folder.isEmpty && folder != "/" && (file == folder || file.hasPrefix(folder + "/"))
    }

    /// The place a file belongs to: the deepest folder that holds it; for the same folder the launcher, so a wrong
    /// record of a game never takes in the launcher's own programs. Nil: none, or a launcher's folder for games.
    static func place(of file: String, in places: [ProgramPlace]) -> ProgramPlace? {
        var best: ProgramPlace?
        for place in places where inside(file, place.folder) {
            guard let current = best else { best = place; continue }
            if place.folder.count > current.folder.count
                || (place.folder.count == current.folder.count && place.kind == .launcher && current.kind != .launcher) {
                best = place
            }
        }
        return best?.kind == .gamesFolder ? nil : best
    }

    /// Wine's own program: a setup's Windows folder, or a file of the Wine itself. `roots` are real paths, lowercased.
    static func isWines(_ file: String, roots: [String]) -> Bool {
        file.contains("/drive_c/windows/") || file.hasSuffix("/" + StarterReport.program) || roots.contains { inside(file, $0) }
    }

    /// With several files open, the command line decides only when it begins with a plain program path or name
    /// ("C:\Folder\App.exe -x", "App.exe -x") and exactly one of the files has that name.
    static func own(of files: [String], command: String) -> String? {
        if files.count < 2 { return files.first }
        guard let end = command.range(of: #"\.exe(?=\s|"|$)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let text = command[..<end.upperBound].drop { $0 == " " || $0 == "\"" }
        let isPath = text.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        // A second drive ("helper C:\Game.exe") or a space in a bare name: the first .exe named may be an argument.
        guard !text.dropFirst(isPath ? 2 : 0).contains(":"), isPath || !text.contains(" ") else { return nil }
        guard let name = text.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last?.lowercased() else { return nil }
        let fits = files.filter { ($0 as NSString).lastPathComponent == name }
        return fits.count == 1 ? fits[0] : nil
    }

    /// Sorts one look. `processes`: each process and its open .exe files (real paths, lowercased), empty for one whose
    /// file is known from an earlier look or that has none. `command` is only asked for a process with several files.
    func sort(_ processes: [(key: ProgramKey, files: [String])], places: [ProgramPlace], roots: [String],
              command: (Int32) -> String) -> SortedPrograms {
        lock.lock()
        defer { lock.unlock() }
        var result = SortedPrograms()
        let running = Set(processes.map(\.key))
        known = known.filter { running.contains($0.key) }
        for (key, files) in processes {
            var seen = Set<String>()
            let files = files.filter { seen.insert($0).inserted }
            if known[key] == nil, !files.isEmpty {
                // Several files that are all Wine's own (its driver host): one answer for all.
                if files.allSatisfy({ Self.isWines($0, roots: roots) }) {
                    known[key] = files[0]
                } else if let own = Self.own(of: files, command: files.count > 1 ? command(key.pid) : "") {
                    known[key] = own
                }
            }
            if let file = known[key] {
                let program = SortedPrograms.Program(key: key, file: (file as NSString).lastPathComponent)
                if Self.isWines(file, roots: roots) {
                    result.helpers += 1
                } else {
                    Self.add(program, to: Self.place(of: file, in: places), in: &result)
                }
            } else if files.isEmpty {
                result.helpers += 1
            } else {
                // Clear enough when all files belong to the same game or launcher.
                let owners = files.map { Self.place(of: $0, in: places) }
                if let first = owners[0], owners.allSatisfy({ $0?.kind == first.kind && $0?.id == first.id }) {
                    Self.add(SortedPrograms.Program(key: key, file: (files[0] as NSString).lastPathComponent), to: first, in: &result)
                } else {
                    result.unclear.insert(key)
                }
            }
        }
        return result
    }

    private static func add(_ program: SortedPrograms.Program, to place: ProgramPlace?, in result: inout SortedPrograms) {
        switch place?.kind {
        case .game: result.games[place!.id, default: []].insert(program)
        case .launcher: result.launchers[place!.id, default: []].insert(program)
        default: result.others.insert(program)
        }
    }

    // MARK: Looking (off the main thread: some milliseconds for each new process)

    /// One look at every process whose file is inside one of `roots` (the app's Wines). `places` is only asked while
    /// one of them runs.
    func look(places: () -> [ProgramPlace], roots: [String], command: (Int32) -> String) -> SortedPrograms {
        lock.lock()
        let known = Set(self.known.keys)
        lock.unlock()
        let roots = Array(Set(roots.map(Self.real)))
        var processes: [(key: ProgramKey, files: [String])] = []
        for pid in Self.allProcesses() {
            let file = Self.executable(pid).lowercased()
            guard roots.contains(where: { Self.inside(file, $0) }), !file.contains("/python/bin/"),
                  let key = Self.key(of: pid) else { continue }
            processes.append((key, known.contains(key) ? [] : Self.openPrograms(pid)))
        }
        return sort(processes, places: processes.isEmpty ? [] : places(), roots: roots, command: command)
    }

    /// Every process whose file is inside `root` (one Wine's folder), wineserver too.
    static func processes(inside root: String) -> [ProgramKey] {
        let root = real(root)
        return allProcesses().compactMap { inside(executable($0).lowercased(), root) ? key(of: $0) : nil }
    }

    /// The process still is the one a look found (its number was not given to another since).
    static func isSame(_ key: ProgramKey) -> Bool { self.key(of: key.pid) == key }

    static func key(of pid: Int32) -> ProgramKey? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != UInt32(SZOMB) else { return nil }
        return ProgramKey(pid: pid, started: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
    }

    private static func allProcesses() -> [Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        return filled > 0 ? pids.prefix(Int(filled)).filter { $0 > 0 } : []
    }

    private static func executable(_ pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
    }

    /// The .exe files the process has mapped, as real paths, lowercased.
    static func openPrograms(_ pid: Int32) -> [String] {
        var files: [String] = []
        var address: UInt64 = 0
        var last = ""
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        while true {
            var region = proc_regionwithpathinfo()
            guard proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, size) == size else { break }
            let path = withUnsafePointer(to: &region.prp_vip.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if path != last, path.count > 4, path.suffix(4).lowercased() == ".exe" {
                let file = real(path)
                if !files.contains(file) { files.append(file) }
            }
            last = path
            let next = region.prp_prinfo.pri_address &+ region.prp_prinfo.pri_size
            guard next > address else { break }
            address = next
        }
        return files
    }
}
