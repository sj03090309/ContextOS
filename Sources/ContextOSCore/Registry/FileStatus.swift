import Foundation
import Darwin

/// What the usage readers need to know about a transcript, from one `lstat`.
///
/// `FileManager.attributesOfItem` answers the same questions but also reads
/// every extended attribute and catalog field, and both readers ask it about
/// each of hundreds of transcripts on every refresh while an agent works.
struct FileStatus: Equatable {
    var isRegular: Bool
    var isDirectory: Bool
    var size: Int
    var inode: UInt64
    var permissions: Int
    /// Bit for bit the `Date` `attributesOfItem` reports as
    /// `.modificationDate`; parse caches saved by earlier builds compare to it.
    var modified: Date

    /// Never follows a final symbolic link, like `attributesOfItem`.
    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        isRegular = info.st_mode & S_IFMT == S_IFREG
        isDirectory = info.st_mode & S_IFMT == S_IFDIR
        size = Int(info.st_size)
        inode = UInt64(info.st_ino)
        permissions = Int(info.st_mode & 0o7777)
        modified = Self.date(info.st_mtimespec)
    }

    /// Foundation converts through the reference date. Adding the nanoseconds
    /// to seconds since 1970 directly differs in the last bit for about a
    /// quarter of timestamps, which would make every saved parse look stale.
    static func date(_ time: timespec) -> Date {
        Date(timeIntervalSinceReferenceDate: (TimeInterval(time.tv_sec) - Date.timeIntervalBetween1970AndReferenceDate)
             + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }
}
