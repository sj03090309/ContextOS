import Foundation
import Testing
import Darwin
import SQLite3
@testable import ContextOSCore

@Suite("Index recovery and freshness")
struct IndexRecoveryTests {
    private func project() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("def oldsymbol():\n    return 12\n".utf8).write(to: root.appendingPathComponent("entry.py"))
        return root
    }

    @Test("A corrupted derived index is preserved and rebuilt, including concurrent requests")
    func corruptIndex() async throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        try Indexer().index(projectRoot: root)
        let db = Indexer.databaseURL(forProjectRoot: root)
        let damaged = Data("CORRUPT-DERIVED-INDEX".utf8)
        try damaged.write(to: db)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { try Indexer().index(projectRoot: root, force: true) } }
            try await group.waitForAll()
        }
        let store = try Indexer.openStore(forProjectRoot: root)
        #expect(try store.symbolNames().contains("oldsymbol"))
        let backups = try FileManager.default.contentsOfDirectory(at: db.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("index-recovery-") }
        #expect(backups.count == 1)
        #expect(try Data(contentsOf: #require(backups.first).appendingPathComponent("index.sqlite")) == damaged)
    }

    @Test("Same-size in-place and atomic replacements retaining mtime refresh symbols")
    func preservedMetadata() throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("entry.py")
        let original = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        try Indexer().index(projectRoot: root)
        for (symbol, atomic) in [("newsymbol", false), ("lastvalue", true)] {
            try Data("def \(symbol)():\n    return 34\n".utf8).write(to: file, options: atomic ? .atomic : [])
            try FileManager.default.setAttributes([.modificationDate: original], ofItemAtPath: file.path)
            try Indexer().index(projectRoot: root)
            #expect(try Indexer.openStore(forProjectRoot: root).symbolNames() == [symbol])
            #expect(try Indexer().index(projectRoot: root).symbolsIndexed == 0)
        }
    }

    @Test("A linked database is rejected without touching its destination")
    func linkedIndex() throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent(".contextos")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("keep.bin")
        let bytes = Data("KEEP_THIS_FILE".utf8)
        try bytes.write(to: target)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("index.sqlite"), withDestinationURL: target)
        #expect(throws: (any Error).self) { try Indexer().index(projectRoot: root, force: true) }
        #expect(try Data(contentsOf: target) == bytes)
    }

    @Test("Schema errors are not mistaken for corruption and never quarantine a database")
    func otherErrorsPreserved() throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        try Indexer().index(projectRoot: root)
        let file = Indexer.databaseURL(forProjectRoot: root)
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "DROP TABLE files; CREATE TABLE files(unexpected TEXT);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        #expect(throws: (any Error).self) { try Indexer().index(projectRoot: root, force: true) }
        let names = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        #expect(!names.contains { $0.hasPrefix("index-recovery-") })
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("An existing index without change stamps gains metadata without reparsing unchanged source")
    func legacyMetadata() throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        try Indexer().index(projectRoot: root)
        let before = try Indexer.openStore(forProjectRoot: root).allFiles()
        var db: OpaquePointer?
        #expect(sqlite3_open(Indexer.databaseURL(forProjectRoot: root).path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "DROP TABLE file_change_stamps;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        #expect(try Indexer().index(projectRoot: root).symbolsIndexed == 0)
        let store = try Indexer.openStore(forProjectRoot: root)
        #expect(try store.allFiles() == before)
        #expect(try store.changeStamps().count == 1)
    }

    @Test("A linked maintenance lock is refused without changing the destination")
    func linkedLock() throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent(".contextos")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("preserve.bin")
        let bytes = Data("PRESERVE_LOCK_TARGET".utf8)
        try bytes.write(to: destination)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("index.lock"), withDestinationURL: destination)
        #expect(throws: (any Error).self) { try Indexer().index(projectRoot: root) }
        #expect(try Data(contentsOf: destination) == bytes)
        #expect(!FileManager.default.fileExists(atPath: Indexer.databaseURL(forProjectRoot: root).path))
    }
}
