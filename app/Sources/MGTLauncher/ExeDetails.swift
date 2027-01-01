import Foundation

/// Ends a look at files: its time is over, or the caller no longer wants the answer. Asked between small reads.
final class LookLimit: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let end: Date

    init(seconds: Double) { end = Date().addingTimeInterval(seconds) }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isOver: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled || Date() >= end
    }
}

/// More about a Windows program or DLL than ExeInfo, for GameAnalyzer only (Automatic keeps reading ExeInfo). Only
/// small parts of the file are read, every size in it is checked, and nothing in the file can make a read go on.
struct ExeDetails: Equatable, Sendable {
    enum Machine: Equatable, Sendable { case x86, x64, other }

    var machine: Machine
    var isDLL: Bool
    /// The subsystem is the Windows console.
    var isConsole: Bool
    var largeAddressAware: Bool
    /// Regular and delay-loaded imports, lowercased.
    var imports: Set<String>
    /// It exports D3D12SDKVersion: Direct3D 12 is built in (its Agility SDK), also when no import names it.
    var exportsD3D12SDK: Bool
    /// The size of its largest code section that can be run and also written (0: none). Copy protection looks like this.
    var writableCodeBytes: Int
    /// Section names that start with ".vmp" (VMProtect).
    var hasVMPSection: Bool

    var is64Bit: Bool { machine == .x64 }

    static let protectedCodeBytes = 16 << 20

    static func read(_ url: URL, limit: LookLimit) -> ExeDetails? {
        guard let file = BoundedFile(url, limit: limit) else { return nil }
        return file.details()
    }

    /// Which of these texts (lowercase ASCII) are in the file's data, as ASCII or UTF-16. At most `bytes` are read, in
    /// pieces. Nil: not finished.
    static func texts(_ wanted: [String], in url: URL, wholeFile: Bool, bytes: Int, limit: LookLimit) -> Set<String>? {
        guard !wanted.isEmpty, let file = BoundedFile(url, limit: limit) else { return nil }
        return file.texts(wanted, ranges: wholeFile ? nil : file.dataRanges(), bytes: bytes)
    }
}

/// Small checked reads from one file.
private final class BoundedFile {
    private let handle: FileHandle
    private let limit: LookLimit
    private let length: UInt64

    struct Section {
        var name: String
        var virtualSize, address, rawSize, rawOffset, flags: Int
    }

    init?(_ url: URL, limit: LookLimit) {
        guard !limit.isOver, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        self.handle = handle
        self.limit = limit
        guard let end = try? handle.seekToEnd() else { try? handle.close(); return nil }
        length = end
    }

    deinit { try? handle.close() }

    /// Up to `count` bytes; nil when there are none or the time is over.
    private func read(_ offset: Int, upTo count: Int) -> [UInt8]? {
        guard !limit.isOver, offset >= 0, count > 0, count <= 4 << 20, UInt64(offset) < length,
              (try? handle.seek(toOffset: UInt64(offset))) != nil,
              let data = try? handle.read(upToCount: count), !data.isEmpty else { return nil }
        return [UInt8](data)
    }

    private func exactly(_ offset: Int, _ count: Int) -> [UInt8]? {
        guard let bytes = read(offset, upTo: count), bytes.count == count else { return nil }
        return bytes
    }

    private static func u16(_ b: [UInt8], _ o: Int) -> Int { o + 1 < b.count ? Int(b[o]) | Int(b[o + 1]) << 8 : 0 }
    private static func u32(_ b: [UInt8], _ o: Int) -> Int { u16(b, o) | u16(b, o + 2) << 16 }

    private struct Headers {
        var machine, characteristics, subsystem, directories: Int
        var optional: [UInt8]
        var sections: [Section]
    }

    private func headers() -> Headers? {
        guard let dos = exactly(0, 64), dos[0] == 0x4D, dos[1] == 0x5A else { return nil }
        let pe = Self.u32(dos, 60)
        guard let head = exactly(pe, 24), Array(head[0..<4]) == [0x50, 0x45, 0, 0] else { return nil }
        let count = Self.u16(head, 6), size = Self.u16(head, 20)
        guard count <= 96, size >= 96, size <= 4096, let optional = exactly(pe + 24, size) else { return nil }
        let magic = Self.u16(optional, 0)
        guard magic == 0x10B || magic == 0x20B else { return nil }
        var sections: [Section] = []
        if count > 0 {
            guard let table = exactly(pe + 24 + size, count * 40) else { return nil }
            for index in 0..<count {
                let at = index * 40
                let name = String(decoding: table[at..<at + 8].prefix { $0 != 0 }, as: UTF8.self)
                sections.append(Section(name: name, virtualSize: Self.u32(table, at + 8), address: Self.u32(table, at + 12),
                                        rawSize: Self.u32(table, at + 16), rawOffset: Self.u32(table, at + 20),
                                        flags: Self.u32(table, at + 36)))
            }
        }
        return Headers(machine: Self.u16(head, 4), characteristics: Self.u16(head, 22), subsystem: Self.u16(optional, 68),
                       directories: magic == 0x20B ? 112 : 96, optional: optional, sections: sections)
    }

    private static func offset(_ address: Int, _ sections: [Section]) -> Int? {
        for section in sections where address >= section.address
            && address - section.address < max(section.virtualSize, section.rawSize) {
            // Beyond what is in the file: nothing to read there.
            guard address - section.address < section.rawSize else { return nil }
            return address - section.address + section.rawOffset
        }
        return nil
    }

    private func name(at address: Int, _ sections: [Section]) -> String? {
        guard let at = Self.offset(address, sections), let bytes = read(at, upTo: 128) else { return nil }
        let text = bytes.prefix { $0 != 0 }
        guard !text.isEmpty, text.count < 128 else { return nil }
        return String(decoding: text, as: UTF8.self)
    }

    func details() -> ExeDetails? {
        guard let headers = headers() else { return nil }
        let sections = headers.sections
        func directory(_ index: Int) -> Int {
            let at = headers.directories + index * 8
            return at + 8 <= headers.optional.count ? Self.u32(headers.optional, at) : 0
        }

        var imports = Set<String>()
        for (index, size, field) in [(1, 20, 12), (13, 32, 4)] {
            let start = directory(index)
            guard start != 0, let offset = Self.offset(start, sections), let table = read(offset, upTo: size * 512) else { continue }
            var at = 0
            while at + size <= table.count, !limit.isOver {
                let address = Self.u32(table, at + field)
                if address == 0 { break }
                if let name = name(at: address, sections) { imports.insert(name.lowercased()) }
                at += size
            }
        }

        var exportsSDK = false
        let exports = directory(0)
        if exports != 0, let offset = Self.offset(exports, sections), let table = exactly(offset, 40) {
            let count = Self.u32(table, 24)
            if count > 0, count <= 4096, let names = Self.offset(Self.u32(table, 32), sections),
               let list = exactly(names, count * 4) {
                for index in 0..<count where !limit.isOver {
                    if name(at: Self.u32(list, index * 4), sections) == "D3D12SDKVersion" {
                        exportsSDK = true
                        break
                    }
                }
            }
        }

        let runnable = 0x2000_0000, writable = 0x8000_0000
        let writableCode = sections.filter { $0.flags & runnable != 0 && $0.flags & writable != 0 }
            .map { max($0.virtualSize, $0.rawSize) }.max() ?? 0
        guard !limit.isOver else { return nil }
        return ExeDetails(machine: headers.machine == 0x8664 ? .x64 : headers.machine == 0x14C ? .x86 : .other,
                          isDLL: headers.characteristics & 0x2000 != 0, isConsole: headers.subsystem == 3,
                          largeAddressAware: headers.characteristics & 0x20 != 0, imports: imports,
                          exportsD3D12SDK: exportsSDK, writableCodeBytes: writableCode,
                          hasVMPSection: sections.contains { $0.name.lowercased().hasPrefix(".vmp") })
    }

    /// The parts that hold constant texts.
    func dataRanges() -> [(offset: Int, count: Int)] {
        (headers()?.sections ?? []).filter { [".rdata", ".data"].contains($0.name.lowercased()) && $0.rawSize > 0 }
            .map { ($0.rawOffset, $0.rawSize) }
    }

    func texts(_ wanted: [String], ranges: [(offset: Int, count: Int)]?, bytes: Int) -> Set<String>? {
        let parts = ranges ?? [(0, Int(min(length, UInt64(bytes))))]
        // Each text as ASCII and as UTF-16, both lowercase like the data they are compared with.
        let patterns = wanted.flatMap { text -> [(String, Data)] in
            let ascii = Array(text.utf8)
            return [(text, Data(ascii)), (text, Data(ascii.flatMap { [$0, 0] }))]
        }
        let overlap = (patterns.map(\.1.count).max() ?? 1) - 1
        var found = Set<String>()
        var left = bytes
        for part in parts {
            var at = part.offset
            let end = part.offset + part.count
            var tail: [UInt8] = []
            while at < end, left > 0, found.count < wanted.count {
                guard !limit.isOver else { return nil }
                guard let piece = read(at, upTo: min(1 << 20, end - at, left)) else { break }
                at += piece.count
                left -= piece.count
                var lower = tail
                lower.reserveCapacity(tail.count + piece.count)
                for byte in piece { lower.append(byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte) }
                let data = Data(lower)
                for (text, pattern) in patterns where !found.contains(text) && data.range(of: pattern) != nil { found.insert(text) }
                tail = Array(lower.suffix(overlap))
            }
        }
        return limit.isOver ? nil : found
    }
}
