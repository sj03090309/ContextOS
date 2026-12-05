import Foundation
import SQLite3

/// What the dashboard can say about one project's index without building or
/// changing it: whether it exists, how many files it holds, when it was last
/// written, and whether a damaged index was set aside recently.
public struct ProjectIndexStatus: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        /// Readable, with this many indexed files.
        case ready(files: Int)
        /// No index yet: the next query for this project builds it.
        case missing
        /// The index exists but could not be read (busy, permissions, damage).
        case unreadable
    }

    public var root: String
    public var state: State
    /// Last write to the index database or its write-ahead log.
    public var updatedAt: Date?
    /// The newest `index-recovery-*` folder, when one was made in the last week.
    public var recoveredAt: Date?
    public var id: String { root }

    public init(root: String, state: State, updatedAt: Date? = nil, recoveredAt: Date? = nil) {
        self.root = root
        self.state = state
        self.updatedAt = updatedAt
        self.recoveredAt = recoveredAt
    }

    /// Reads the index read-only. Never creates `.contextos/`, never follows a
    /// symbolic link and never touches project source files.
    public static func read(projectRoot: URL, now: Date = Date()) -> ProjectIndexStatus {
        let root = projectRoot.standardizedFileURL
        // SQLite's no-follow open refuses a link anywhere in the path, so the
        // project root's own links (such as /var → /private/var) are resolved
        // first; `.contextos` and the database themselves must not be links.
        // (Foundation's own resolver turns /private/var back into /var.)
        let resolved = realpath(root.path, nil).map { pointer in
            defer { free(pointer) }
            return URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
        } ?? root
        let directory = resolved.appendingPathComponent(".contextos", isDirectory: true)
        let database = directory.appendingPathComponent("index.sqlite")
        let manager = FileManager.default
        func regularFileDate(_ url: URL) -> Date? {
            guard let attributes = try? manager.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
            return attributes[.modificationDate] as? Date
        }
        guard let directoryAttributes = try? manager.attributesOfItem(atPath: directory.path),
              directoryAttributes[.type] as? FileAttributeType == .typeDirectory else {
            return ProjectIndexStatus(root: root.path, state: .missing)
        }
        var recovered: Date?
        if let names = try? manager.contentsOfDirectory(atPath: directory.path) {
            for name in names where name.hasPrefix("index-recovery-") {
                let url = directory.appendingPathComponent(name)
                guard let attributes = try? manager.attributesOfItem(atPath: url.path),
                      attributes[.type] as? FileAttributeType == .typeDirectory,
                      let date = attributes[.modificationDate] as? Date,
                      now.timeIntervalSince(date) < 7 * 86_400 else { continue }
                recovered = max(recovered ?? date, date)
            }
        }
        guard let databaseDate = regularFileDate(database) else {
            return ProjectIndexStatus(root: root.path, state: .missing, recoveredAt: recovered)
        }
        let updated = [databaseDate, regularFileDate(directory.appendingPathComponent("index.sqlite-wal"))]
            .compactMap { $0 }.max()
        guard let files = fileCount(database) else {
            return ProjectIndexStatus(root: root.path, state: .unreadable, updatedAt: updated, recoveredAt: recovered)
        }
        return ProjectIndexStatus(root: root.path, state: .ready(files: files), updatedAt: updated, recoveredAt: recovered)
    }

    private static func fileCount(_ database: URL) -> Int? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            return nil
        }
        // A writer holding the lock only delays this read briefly.
        sqlite3_busy_timeout(db, 200)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM files;", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }
}
