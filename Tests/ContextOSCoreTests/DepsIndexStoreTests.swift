import Darwin
import Foundation
import SQLite3
import Testing
@testable import ContextOSCore

/// The index on disk: work done by a build that was cut off is kept, only a
/// finished index counts as ready, and a damaged or planted file cannot stop
/// or crash a request.
@Suite("Index: progress, readiness and damaged files")
struct DepsIndexStoreTests {
    private func project(_ count: Int = 3) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-index-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for i in 0..<count {
            try "import os\n\ndef symbol_\(i)():\n    return \(i)\n".write(to: root.appendingPathComponent("file\(i).py"), atomically: true, encoding: .utf8)
        }
        return root
    }
    private func sql(_ root: URL, _ statements: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        #expect(sqlite3_open(Indexer.databaseURL(forProjectRoot: root).path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, statements, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
    }
    private func count(_ root: URL, _ query: String) throws -> Int {
        var db: OpaquePointer?, stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        #expect(sqlite3_open(Indexer.databaseURL(forProjectRoot: root).path, &db) == SQLITE_OK)
        #expect(sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK)
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        return Int(sqlite3_column_int64(stmt, 0))
    }

    @Test("an index without the imports(file_id) index gains it and keeps its rows")
    func importsIndex() throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        try Indexer().index(projectRoot: root)
        try sql(root, "DROP INDEX idx_imports_file; DROP TABLE file_parser_revisions;")
        let stats = try Indexer().index(projectRoot: root)
        #expect(stats.symbolsIndexed == 0)
        #expect(try count(root, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'idx_imports_file'") == 1)
        #expect(try Indexer.openStore(forProjectRoot: root).importCount() == 3)
    }

    @Test("a refresh that was cut off continues where it stopped; a changed file is read again")
    func refreshContinues() throws {
        let root = try project(4)
        defer { try? FileManager.default.removeItem(at: root) }
        try Indexer().index(projectRoot: root)
        // As left by a run that ended after three of four files.
        try sql(root, """
            UPDATE index_metadata SET value = 'older' WHERE key = 'parser_revision';
            INSERT INTO file_parser_revisions SELECT id, '\(HeuristicParser.cacheRevision)' FROM files WHERE path != 'file3.py';
            """)
        try "def changed():\n    return 1\n".write(to: root.appendingPathComponent("file0.py"), atomically: true, encoding: .utf8)
        #expect(IndexWarmup.state(projectRoot: root) == .missing)
        #expect(try Indexer().index(projectRoot: root).symbolsIndexed == 2)
        #expect(IndexWarmup.state(projectRoot: root) == .ready)
        #expect(try count(root, "SELECT COUNT(*) FROM file_parser_revisions") == 0)
        #expect(try Set(Indexer.openStore(forProjectRoot: root).symbolNames()) == ["changed", "symbol_1", "symbol_2", "symbol_3"])
        // Marks of some other revision count for nothing.
        try sql(root, "UPDATE index_metadata SET value = 'older'; INSERT INTO file_parser_revisions SELECT id, 'older' FROM files;")
        #expect(try Indexer().index(projectRoot: root).symbolsIndexed == 4)
    }

    @Test("finished work is committed while a long build runs")
    func buildCommitsAsItGoes() throws {
        struct SlowParser: LanguageParser {
            let database: String
            func supports(_ language: Language) -> Bool { true }
            func parse(source: String, language: Language) -> ParsedFile {
                Thread.sleep(forTimeInterval: Indexer.commitInterval * 0.6)
                var db: OpaquePointer?, stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt); sqlite3_close(db) }
                var seen = 0
                if sqlite3_open(database, &db) == SQLITE_OK, sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM files", -1, &stmt, nil) == SQLITE_OK,
                   sqlite3_step(stmt) == SQLITE_ROW { seen = Int(sqlite3_column_int64(stmt, 0)) }
                return ParsedFile(symbols: [Symbol(name: "seen\(seen)", kind: .function, line: 1)], imports: [])
            }
        }
        let root = try project(4)
        defer { try? FileManager.default.removeItem(at: root) }
        try Indexer(parser: SlowParser(database: Indexer.databaseURL(forProjectRoot: root).path)).index(projectRoot: root)
        // Another connection saw earlier files before the build ended.
        #expect(try Indexer.openStore(forProjectRoot: root).symbolNames().contains { $0 != "seen0" })
    }

    @Test("a database file is not an index until its build has ended")
    func firstBuildIsNotReady() throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(IndexWarmup.prepareFolder(projectRoot: root))
        let lock = open(root.appendingPathComponent(".contextos/index.lock").path, O_RDWR | O_CREAT, 0o600)
        #expect(flock(lock, LOCK_EX | LOCK_NB) == 0)
        // What a running first build shows: an open transaction over an empty file.
        let building = try IndexStore(path: Indexer.databaseURL(forProjectRoot: root).path)
        try building.beginImmediateTransaction()
        #expect(IndexWarmup.state(projectRoot: root) == .building)
        let started = Date()
        #expect(!IndexWarmup.ensureForPrompt(projectRoot: root, executable: nil, wantsIndex: true, waitSeconds: 0.2))
        #expect(Date().timeIntervalSince(started) < 2)
        try building.rollback()
        close(lock)
        // Ended without finishing: the next prompt starts a build again.
        #expect(IndexWarmup.state(projectRoot: root) == .missing)
        try Indexer().index(projectRoot: root)
        #expect(IndexWarmup.state(projectRoot: root) == .ready)
    }

    @Test("damage met by a query is repaired by the next request, and a note about a sound index is dropped")
    func damagedPages() throws {
        let root = try project(400)
        defer { try? FileManager.default.removeItem(at: root) }
        try Indexer().index(projectRoot: root)
        try sql(root, "PRAGMA wal_checkpoint(TRUNCATE);")
        let database = Indexer.databaseURL(forProjectRoot: root)
        let page = try count(root, "SELECT rootpage FROM sqlite_master WHERE name = 'symbols'")
        let handle = try FileHandle(forWritingTo: database)
        try handle.seek(toOffset: UInt64((page - 1) * 4096))
        try handle.write(contentsOf: Data(repeating: 0xFF, count: 4096))
        try handle.close()
        // The scan reads only the file list, so it succeeds; the query does not.
        try Indexer().index(projectRoot: root)
        #expect(throws: (any Error).self) { try Indexer.openStore(forProjectRoot: root).symbolsByFile() }
        try Indexer().index(projectRoot: root)
        #expect(try Indexer.openStore(forProjectRoot: root).symbolsByFile().count == 400)
        let folder = database.deletingLastPathComponent()
        func backups() throws -> Int { try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("index-recovery-") }.count }
        #expect(try backups() == 1)
        let note = folder.appendingPathComponent(IndexMaintenance.damageNote)
        #expect(!FileManager.default.fileExists(atPath: note.path))
        try Data().write(to: note)
        #expect(try Indexer().index(projectRoot: root).symbolsIndexed == 0)
        #expect(try backups() == 1 && !FileManager.default.fileExists(atPath: note.path))
    }

    @Test("an index file that came with the repository cannot crash a request")
    func plantedIndex() throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "caf\u{E9}.py"
        try "def brew_coffee():\n    return 1\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        try Indexer().index(projectRoot: root)
        // Its own table definition (no UNIQUE), one path in two spellings and
        // twice, and numbers no file has.
        try sql(root, """
            PRAGMA foreign_keys=OFF;
            CREATE TABLE copy AS SELECT * FROM files;
            DROP TABLE files;
            CREATE TABLE files (id INTEGER PRIMARY KEY, path TEXT NOT NULL, language TEXT NOT NULL, byte_size INTEGER NOT NULL,
                                line_count INTEGER NOT NULL, content_hash TEXT NOT NULL, modified_at REAL NOT NULL);
            INSERT INTO files SELECT * FROM copy;
            INSERT INTO files SELECT id + 100, 'cafe' || char(769) || '.py', language, 9223372036854775807, -5, content_hash, modified_at FROM copy;
            INSERT INTO files SELECT id + 200, path, language, 9223372036854775807, 9223372036854775807, content_hash, modified_at FROM copy;
            INSERT INTO symbols (file_id, name, kind, line) SELECT id, 'brew_coffee', 'function', 9223372036854775807 FROM files;
            INSERT INTO symbols (file_id, name, kind, line) SELECT id, 'brew_coffee', 'function', -9223372036854775807 - 1 FROM files;
            """)
        let store = try Indexer.openStore(forProjectRoot: root)
        let files = try store.allFiles()
        #expect(files.allSatisfy { (0...Int(Int32.max)).contains($0.byteSize) && (0...Int(Int32.max)).contains($0.lineCount) })
        #expect(try store.symbolsByFile().values.joined().allSatisfy { (0...Int(Int32.max)).contains($0.line) })
        // Ranked as it is, before any repair.
        _ = try ContextOptimizer().selectContext(query: "brew_coffee", from: store, tokenBudget: 1000)
        let result = try ContextService(useGitSignals: false).optimizedBundle(query: "brew_coffee", projectRoot: root, tokenBudget: 1000)
        #expect(result.bundle.contains("def brew_coffee"))
        let paths = try Indexer.openStore(forProjectRoot: root).allFiles().map(\.relativePath)
        #expect(paths.count == 4 && Set(paths).count == 4)
    }

    @Test("a snapshot is one state of the database even when another writer commits in between")
    func snapshot() throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        try Indexer().index(projectRoot: root)
        let store = try Indexer.openStore(forProjectRoot: root)
        let snapshot = try store.snapshot()
        #expect(snapshot.files.count == 3 && snapshot.symbolsByFile.count == 3 && snapshot.importsByFile.count == 3)
        // The transaction has ended: other writers are not held up, inner use nests.
        try store.beginTransaction()
        #expect(try store.snapshot().files.count == 3)
        try store.commit()
        try Indexer().index(projectRoot: root, force: true)
    }

    @Test("a lock held elsewhere is reported as busy, and skipped files are not counted as indexed languages")
    func busyAndCounts() throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([0x64, 0x65, 0x66, 0xFF, 0xFE, 0x0A]).write(to: root.appendingPathComponent("latin.py"))
        let stats = try Indexer().index(projectRoot: root)
        #expect(stats.filesSkipped == 1 && stats.byLanguage == [.python: stats.filesIndexed])
        let lock = open(root.appendingPathComponent(".contextos/index.lock").path, O_RDWR)
        #expect(flock(lock, LOCK_EX | LOCK_NB) == 0)
        defer { close(lock) }
        do {
            try Indexer().index(projectRoot: root)
            Issue.record("indexed without the lock")
        } catch IndexStoreError.busy {
            #expect(IndexStoreError.busy.description.contains("잠시 뒤"))
        }
    }
}
