import Foundation

/// Free space on the drive of a folder, on every file system the app supports (APFS, exFAT, HFS+).
enum DiskSpace {
    /// Bytes free on the drive that holds `url` (or the nearest folder above it that exists). macOS works out "free for
    /// important use" only on APFS; on exFAT and HFS+ it reports 0, so the plain free space is used then. Nil when
    /// neither can be read.
    static func free(at url: URL) -> Int64? {
        var folder = url
        while !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" { folder.deleteLastPathComponent() }
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }
}
