import Foundation
import Darwin

/// A stable lock coordinates index writers even when a damaged database must
/// be renamed. SQLite's own lock belongs to the inode that is being replaced.
final class IndexMaintenance {
    private let directory: Int32
    private let lock: Int32
    /// Left by a query that met a damaged page (`IndexStore.noteDamage`).
    static let damageNote = "index.damaged"

    init(directory url: URL) throws {
        let directory = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let lock = openat(directory, "index.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
        var info = stat()
        guard lock >= 0, fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == getuid() else {
            if lock >= 0 { Darwin.close(lock) }
            Darwin.close(directory)
            throw CocoaError(.fileReadNoPermission)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            let isHeld = errno == EWOULDBLOCK || errno == EINTR
            guard isHeld, ProcessInfo.processInfo.systemUptime < deadline else {
                Darwin.close(lock); Darwin.close(directory)
                throw isHeld ? IndexStoreError.busy : IndexStoreError.open("Cannot lock the index")
            }
            usleep(10_000)
        }
        self.directory = directory; self.lock = lock
    }

    deinit {
        flock(lock, LOCK_UN)
        Darwin.close(lock); Darwin.close(directory)
    }

    var hasDamageNote: Bool {
        var info = stat()
        return fstatat(directory, Self.damageNote, &info, AT_SYMLINK_NOFOLLOW) == 0
    }

    func clearDamageNote() { _ = unlinkat(directory, Self.damageNote, 0) }

    /// Preserve only the derived database and its sidecars. Rules, user files
    /// and previous backups are never removed. Called only for SQLite's explicit
    /// CORRUPT/NOTADB codes, after the failed connection has been closed.
    func quarantine() throws {
        let names = ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm", "index.sqlite-journal"]
        var present: [String] = []
        for name in names {
            var info = stat()
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                throw CocoaError(.fileReadNoPermission)
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid() else {
                throw CocoaError(.fileReadNoPermission)
            }
            present.append(name)
        }
        guard present.contains("index.sqlite") else { throw CocoaError(.fileReadNoSuchFile) }
        let name = "index-recovery-" + UUID().uuidString
        guard mkdirat(directory, name, mode_t(0o700)) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let backup = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard backup >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(backup) }
        var moved: [String] = []
        do {
            // Move the main file last so an interrupted operation still exposes
            // the original corruption and can be retried without accepting it.
            for file in present.reversed() {
                guard renameat(directory, file, backup, file) == 0 else { throw CocoaError(.fileWriteUnknown) }
                moved.append(file)
            }
        } catch {
            for file in moved.reversed() { _ = renameat(backup, file, directory, file) }
            throw error
        }
        clearDamageNote()
    }
}
