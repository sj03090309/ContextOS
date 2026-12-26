import Foundation
import SQLite3
import Darwin

/// Errors thrown by the SQLite index store.
public enum IndexStoreError: Error, CustomStringConvertible {
    case open(String)
    case prepare(String)
    case step(String)
    case database(code: Int32, operation: String, message: String)
    /// Another process kept the index lock for longer than a request waits.
    case busy

    var isCorruption: Bool {
        guard case .database(let code, _, _) = self else { return false }
        return code & 0xff == SQLITE_CORRUPT || code & 0xff == SQLITE_NOTADB
    }

    public var description: String {
        switch self {
        case .open(let m): return "Failed to open index database: \(m)"
        case .prepare(let m): return "Failed to prepare statement: \(m)"
        case .step(let m): return "Failed to execute statement: \(m)"
        case .busy: return "다른 작업이 이 프로젝트의 색인을 만들고 있습니다. 잠시 뒤 다시 요청하세요."
        case .database(let code, let operation, let message): return "Index \(operation) failed (SQLite \(code)): \(message)"
        }
    }
}

/// The on-disk index. Thin, hand-rolled wrapper over the system SQLite3.
///
/// Not thread-safe: use one instance per thread/task. M1 drives it synchronously
/// from the CLI, so this is fine; the MCP server (M3) will own its own instance.
public final class IndexStore {

    private var db: OpaquePointer?
    /// Nil for ":memory:".
    private let file: String?

    // SQLite wants the string bytes to outlive the bind call; TRANSIENT makes it copy.
    private static let SQLITE_TRANSIENT = unsafeBitCast(
        -1, to: sqlite3_destructor_type.self
    )

    /// Open (or create) a database at `path`. Pass ":memory:" for tests.
    public init(path: String) throws {
        let databasePath = path == ":memory:" ? path : Self.resolvingParent(of: path)
        file = path == ":memory:" ? nil : databasePath
        if sqlite3_open_v2(databasePath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil) != SQLITE_OK {
            let error = failure("open")
            sqlite3_close(db)
            db = nil
            throw error
        }
        // The prompt hook (every prompt) and the MCP server (every tool call)
        // can re-index the same project concurrently — separate processes, so
        // WAL alone isn't enough for two writers. Wait for the lock instead of
        // failing instantly with SQLITE_BUSY.
        do {
            try exec("PRAGMA busy_timeout=5000;")
            try exec("PRAGMA journal_mode=WAL;")
            try exec("PRAGMA foreign_keys=ON;")
            try createSchema()
        } catch {
            sqlite3_close(db); db = nil
            throw error
        }
    }

    deinit {
        sqlite3_close(db)
    }

    /// Resolve only the parent; resolving the final component would defeat
    /// NOFOLLOW by accepting a linked database.
    private static func resolvingParent(of path: String) -> String {
        let url = URL(fileURLWithPath: path)
        guard let parent = Darwin.realpath(url.deletingLastPathComponent().path, nil) else { return path }
        defer { free(parent) }
        return String(cString: parent) + "/" + url.lastPathComponent
    }

    /// Whether the index at `path` was completed by a parser of `revision`.
    /// The database file exists from the first moment of a first build, so
    /// only the revision its last step commits says the build ended. Creates
    /// and waits for nothing; nil when the database is busy.
    static func isComplete(path: String, revision: String) -> Bool? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(resolvingParent(of: path), &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { return false }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        var status = sqlite3_prepare_v2(db, "SELECT value FROM index_metadata WHERE key = 'parser_revision';", -1, &stmt, nil)
        if status == SQLITE_OK { status = sqlite3_step(stmt) }
        if status & 0xff == SQLITE_BUSY || status & 0xff == SQLITE_LOCKED { return nil }
        guard status == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0) else { return false }
        return String(cString: value) == revision
    }

    // MARK: - Schema

    private func createSchema() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS files (
            id           INTEGER PRIMARY KEY,
            path         TEXT NOT NULL UNIQUE,
            language     TEXT NOT NULL,
            byte_size    INTEGER NOT NULL,
            line_count   INTEGER NOT NULL,
            content_hash TEXT NOT NULL,
            modified_at  REAL NOT NULL
        );
        """)
        try exec("""
        CREATE TABLE IF NOT EXISTS symbols (
            id      INTEGER PRIMARY KEY,
            file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
            name    TEXT NOT NULL,
            kind    TEXT NOT NULL,
            line    INTEGER NOT NULL
        );
        """)
        try exec("""
        CREATE TABLE IF NOT EXISTS imports (
            id      INTEGER PRIMARY KEY,
            file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
            module  TEXT NOT NULL,
            line    INTEGER NOT NULL
        );
        """)
        try exec("CREATE INDEX IF NOT EXISTS idx_symbols_name ON symbols(name);")
        try exec("CREATE INDEX IF NOT EXISTS idx_symbols_file ON symbols(file_id);")
        try exec("CREATE INDEX IF NOT EXISTS idx_imports_module ON imports(module);")
        try exec("CREATE TABLE IF NOT EXISTS index_metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL);")
        // Separate metadata avoids changing the portable snapshot/IndexedFile contract.
        try exec("CREATE TABLE IF NOT EXISTS file_change_stamps (file_id INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE, stamp TEXT NOT NULL);")
    }

    /// What only the indexer needs, added by it inside its own transaction:
    /// opening an index to read never waits for another process to create it.
    /// Versions that do not know these objects are unaffected by them.
    func prepareForIndexing() throws {
        // Without it, deleting one file row scans every import of the project.
        try exec("CREATE INDEX IF NOT EXISTS idx_imports_file ON imports(file_id);")
        // Rows a parser refresh has already done. An older version replaces a
        // changed file's row, which takes the mark with it.
        try exec("CREATE TABLE IF NOT EXISTS file_parser_revisions (file_id INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE, revision TEXT NOT NULL);")
    }

    func files(parsedBy revision: String) throws -> Set<Int64> {
        let stmt = try prepare("SELECT file_id FROM file_parser_revisions WHERE revision = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, revision)
        var result = Set<Int64>()
        while try nextRow(stmt) { result.insert(sqlite3_column_int64(stmt, 0)) }
        return result
    }

    func markParsed(fileID: Int64, by revision: String) throws {
        let stmt = try prepare("INSERT OR REPLACE INTO file_parser_revisions(file_id, revision) VALUES(?, ?);")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, fileID)
        bindText(stmt, 2, revision)
        try step(stmt)
    }

    /// The refresh is complete: `parser_revision` speaks for every row again.
    func clearParsedMarks() throws { try exec("DELETE FROM file_parser_revisions;") }

    /// Everything the ranking reads, from one state of the database: another
    /// process may commit between two separate reads.
    public func snapshot() throws -> IndexSnapshot {
        let isOuter = sqlite3_get_autocommit(db) != 0
        if isOuter { try beginTransaction() }
        defer { if isOuter { try? commit() } }
        return IndexSnapshot(files: try allFiles(), symbolsByFile: try symbolsByFile(), importsByFile: try importsByFile())
    }

    /// True when SQLite finds the database's own structure damaged.
    func isDamaged() -> Bool {
        do {
            let stmt = try prepare("PRAGMA integrity_check(1);")
            defer { sqlite3_finalize(stmt) }
            return try !nextRow(stmt) || columnText(stmt, 0) != "ok"
        } catch { return (error as? IndexStoreError)?.isCorruption == true }
    }

    func changeStamps() throws -> [Int64: String] {
        let stmt = try prepare("SELECT file_id, stamp FROM file_change_stamps;")
        defer { sqlite3_finalize(stmt) }
        var stamps: [Int64: String] = [:]
        while try nextRow(stmt) { stamps[sqlite3_column_int64(stmt, 0)] = columnText(stmt, 1) }
        return stamps
    }

    func setChangeStamp(_ stamp: String?, fileID: Int64) throws {
        guard let stamp else { return }
        let stmt = try prepare("INSERT INTO file_change_stamps(file_id, stamp) VALUES(?, ?) ON CONFLICT(file_id) DO UPDATE SET stamp = excluded.stamp;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, fileID)
        bindText(stmt, 2, stamp)
        try step(stmt)
    }

    func parserRevision() throws -> String? {
        let stmt = try prepare("SELECT value FROM index_metadata WHERE key = 'parser_revision';")
        defer { sqlite3_finalize(stmt) }
        guard try nextRow(stmt), let value = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: value)
    }

    func setParserRevision(_ value: String) throws {
        let stmt = try prepare("INSERT INTO index_metadata(key, value) VALUES('parser_revision', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, value)
        try step(stmt)
    }

    /// Resolve only names actually referenced by the selected implementation.
    /// Avoid retaining a second project-wide symbol map during bundle assembly.
    func definitions(named names: Set<String>) throws -> [(path: String, name: String, kind: SymbolKind)] {
        guard !names.isEmpty else { return [] }
        let ordered = names.sorted()
        var result: [(path: String, name: String, kind: SymbolKind)] = []
        for start in stride(from: 0, to: ordered.count, by: 400) {
            let chunk = Array(ordered[start..<min(start + 400, ordered.count)])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let stmt = try prepare("SELECT f.path, s.name, s.kind FROM symbols s JOIN files f ON f.id = s.file_id WHERE s.name IN (\(placeholders)) ORDER BY f.path, s.line;")
            defer { sqlite3_finalize(stmt) }
            for (index, name) in chunk.enumerated() { bindText(stmt, Int32(index + 1), name) }
            var status = sqlite3_step(stmt)
            while status == SQLITE_ROW {
                result.append((columnText(stmt, 0), columnText(stmt, 1),
                               SymbolKind(rawValue: columnText(stmt, 2)) ?? .function))
                status = sqlite3_step(stmt)
            }
            guard status == SQLITE_DONE else { throw failure("read") }
        }
        return result
    }

    /// Where each of a few names is declared, spelled exactly (SQLite's
    /// default comparison is case-sensitive), by path and line.
    func definitionSites(named names: Set<String>) throws -> [(path: String, name: String, kind: SymbolKind, line: Int)] {
        guard !names.isEmpty, names.count <= 400 else { return [] }
        let ordered = names.sorted()
        let placeholders = Array(repeating: "?", count: ordered.count).joined(separator: ",")
        let stmt = try prepare("SELECT f.path, s.name, s.kind, s.line FROM symbols s JOIN files f ON f.id = s.file_id WHERE s.name IN (\(placeholders)) ORDER BY f.path, s.line;")
        defer { sqlite3_finalize(stmt) }
        for (index, name) in ordered.enumerated() { bindText(stmt, Int32(index + 1), name) }
        var result: [(path: String, name: String, kind: SymbolKind, line: Int)] = []
        while try nextRow(stmt) {
            result.append((columnText(stmt, 0), columnText(stmt, 1),
                           SymbolKind(rawValue: columnText(stmt, 2)) ?? .variable, columnCount(stmt, 3)))
        }
        return result
    }

    /// Wipe all indexed data (used before a full re-index).
    public func reset() throws {
        try exec("DELETE FROM imports;")
        try exec("DELETE FROM symbols;")
        try exec("DELETE FROM files;")
    }

    // MARK: - Writes

    public func beginTransaction() throws { try exec("BEGIN;") }
    public func beginImmediateTransaction() throws { try exec("BEGIN IMMEDIATE;") }
    public func commit() throws { try exec("COMMIT;") }
    public func rollback() throws { try exec("ROLLBACK;") }

    /// Insert a file row and return its rowid.
    @discardableResult
    public func insertFile(_ file: IndexedFile) throws -> Int64 {
        let sql = """
        INSERT INTO files (path, language, byte_size, line_count, content_hash, modified_at)
        VALUES (?, ?, ?, ?, ?, ?);
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, file.relativePath)
        bindText(stmt, 2, file.language.rawValue)
        sqlite3_bind_int64(stmt, 3, Int64(file.byteSize))
        sqlite3_bind_int64(stmt, 4, Int64(file.lineCount))
        bindText(stmt, 5, file.contentHash)
        sqlite3_bind_double(stmt, 6, file.modifiedAt)
        try step(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    public func insertSymbol(_ symbol: Symbol, fileID: Int64) throws {
        let stmt = try prepare("INSERT INTO symbols (file_id, name, kind, line) VALUES (?, ?, ?, ?);")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, fileID)
        bindText(stmt, 2, symbol.name)
        bindText(stmt, 3, symbol.kind.rawValue)
        sqlite3_bind_int64(stmt, 4, Int64(symbol.line))
        try step(stmt)
    }

    public func insertImport(_ edge: ImportEdge, fileID: Int64) throws {
        let stmt = try prepare("INSERT INTO imports (file_id, module, line) VALUES (?, ?, ?);")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, fileID)
        bindText(stmt, 2, edge.module)
        sqlite3_bind_int64(stmt, 3, Int64(edge.line))
        try step(stmt)
    }

    /// Delete a file and its symbols/imports (via ON DELETE CASCADE).
    public func deleteFile(id: Int64) throws {
        let stmt = try prepare("DELETE FROM files WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        try step(stmt)
    }

    /// Update a file's metadata without touching its symbols (used when content
    /// is unchanged but the file was touched).
    public func updateFileMeta(id: Int64, byteSize: Int, modifiedAt: Double) throws {
        let stmt = try prepare("UPDATE files SET byte_size = ?, modified_at = ? WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(byteSize))
        sqlite3_bind_double(stmt, 2, modifiedAt)
        sqlite3_bind_int64(stmt, 3, id)
        try step(stmt)
    }

    // MARK: - Reads

    public func fileCount() throws -> Int { try scalarCount("SELECT COUNT(*) FROM files;") }
    public func symbolCount() throws -> Int { try scalarCount("SELECT COUNT(*) FROM symbols;") }
    public func importCount() throws -> Int { try scalarCount("SELECT COUNT(*) FROM imports;") }

    /// File counts grouped by language, for stats display.
    public func fileCountByLanguage() throws -> [Language: Int] {
        let stmt = try prepare("SELECT language, COUNT(*) FROM files GROUP BY language;")
        defer { sqlite3_finalize(stmt) }
        var result: [Language: Int] = [:]
        while try nextRow(stmt) {
            let raw = columnText(stmt, 0)
            let count = Int(sqlite3_column_int64(stmt, 1))
            result[Language(rawValue: raw) ?? .unknown] = count
        }
        return result
    }

    /// Load every indexed file (with rowid populated). Small projects only —
    /// the optimizer pulls the whole index into memory to rank it.
    public func allFiles() throws -> [IndexedFile] {
        let stmt = try prepare("""
        SELECT id, path, language, byte_size, line_count, content_hash, modified_at FROM files;
        """)
        defer { sqlite3_finalize(stmt) }
        var out: [IndexedFile] = []
        while try nextRow(stmt) {
            out.append(
                IndexedFile(
                    id: sqlite3_column_int64(stmt, 0),
                    relativePath: columnText(stmt, 1),
                    language: Language(rawValue: columnText(stmt, 2)) ?? .unknown,
                    byteSize: columnCount(stmt, 3),
                    lineCount: columnCount(stmt, 4),
                    contentHash: columnText(stmt, 5),
                    modifiedAt: sqlite3_column_double(stmt, 6)
                )
            )
        }
        return out
    }

    /// All symbols, grouped by their owning file's rowid.
    public func symbolsByFile() throws -> [Int64: [Symbol]] {
        let stmt = try prepare("SELECT file_id, name, kind, line FROM symbols;")
        defer { sqlite3_finalize(stmt) }
        var out: [Int64: [Symbol]] = [:]
        while try nextRow(stmt) {
            let fileID = sqlite3_column_int64(stmt, 0)
            let symbol = Symbol(
                name: columnText(stmt, 1),
                kind: SymbolKind(rawValue: columnText(stmt, 2)) ?? .variable,
                line: columnCount(stmt, 3)
            )
            out[fileID, default: []].append(symbol)
        }
        return out
    }

    /// Symbols for a specific set of files (by project-relative path), ordered
    /// by line. Targeted alternative to `symbolsByFile()` for when only a few
    /// files are needed — avoids loading the entire symbol table.
    public func symbols(forPaths paths: [String]) throws -> [String: [Symbol]] {
        guard !paths.isEmpty else { return [:] }
        let placeholders = paths.map { _ in "?" }.joined(separator: ",")
        let stmt = try prepare("""
        SELECT f.path, s.name, s.kind, s.line
        FROM symbols s JOIN files f ON f.id = s.file_id
        WHERE f.path IN (\(placeholders))
        ORDER BY s.line;
        """)
        defer { sqlite3_finalize(stmt) }
        for (i, p) in paths.enumerated() { bindText(stmt, Int32(i + 1), p) }
        var out: [String: [Symbol]] = [:]
        while try nextRow(stmt) {
            let symbol = Symbol(
                name: columnText(stmt, 1),
                kind: SymbolKind(rawValue: columnText(stmt, 2)) ?? .variable,
                line: columnCount(stmt, 3)
            )
            out[columnText(stmt, 0), default: []].append(symbol)
        }
        return out
    }

    /// All import edges, grouped by their owning file's rowid.
    public func importsByFile() throws -> [Int64: [ImportEdge]] {
        let stmt = try prepare("SELECT file_id, module, line FROM imports;")
        defer { sqlite3_finalize(stmt) }
        var out: [Int64: [ImportEdge]] = [:]
        while try nextRow(stmt) {
            let fileID = sqlite3_column_int64(stmt, 0)
            let edge = ImportEdge(
                module: columnText(stmt, 1),
                line: columnCount(stmt, 2)
            )
            out[fileID, default: []].append(edge)
        }
        return out
    }

    /// Distinct symbol names, most-referenced-looking first (by frequency), for
    /// query autocomplete.
    public func symbolNames(limit: Int = 2000) throws -> [String] {
        let stmt = try prepare("""
        SELECT name, COUNT(*) AS n FROM symbols
        GROUP BY name ORDER BY n DESC, name LIMIT \(limit);
        """)
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while try nextRow(stmt) {
            out.append(columnText(stmt, 0))
        }
        return out
    }

    // MARK: - Low-level helpers

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cString)
    }

    /// A size or line number. A repository can bring its own index file, so a
    /// value no source file has is cut to a range that is safe to add up.
    private func columnCount(_ stmt: OpaquePointer?, _ index: Int32) -> Int {
        Int(min(max(sqlite3_column_int64(stmt, index), 0), Int64(Int32.max)))
    }

    private func exec(_ sql: String) throws {
        var errmsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errmsg) != SQLITE_OK {
            let message = errmsg.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(errmsg)
            let error = IndexStoreError.database(code: sqlite3_extended_errcode(db), operation: "statement", message: message)
            noteDamage(error)
            throw error
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
            throw failure("prepare")
        }
        return stmt
    }

    private func step(_ stmt: OpaquePointer?) throws {
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw failure("write")
        }
    }

    private func scalarCount(_ sql: String) throws -> Int {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        guard try nextRow(stmt) else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, Self.SQLITE_TRANSIENT)
    }

    private func failure(_ operation: String) -> IndexStoreError {
        let error = IndexStoreError.database(code: sqlite3_extended_errcode(db), operation: operation, message: String(cString: sqlite3_errmsg(db)))
        noteDamage(error)
        return error
    }

    /// The indexer reads only the file list, so damage that a query meets in
    /// the symbols is left as a note for it: the next request rebuilds.
    private func noteDamage(_ error: IndexStoreError) {
        guard error.isCorruption, let file else { return }
        let note = Darwin.open((file as NSString).deletingLastPathComponent + "/" + IndexMaintenance.damageNote,
                               O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        if note >= 0 { Darwin.close(note) }
    }

    private func nextRow(_ stmt: OpaquePointer?) throws -> Bool {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw failure("read")
        }
    }
}
