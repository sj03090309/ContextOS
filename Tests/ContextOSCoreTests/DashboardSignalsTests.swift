import Foundation
import Testing
import SQLite3
@testable import ContextOSCore

/// The read-only signals the dashboard shows: index state and hook registration.
@Suite("Dashboard signals")
struct DashboardSignalsTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-signals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("A project without an index reads as missing and gains no .contextos folder")
    func missingIndex() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let status = ProjectIndexStatus.read(projectRoot: root)
        #expect(status.state == .missing)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".contextos").path))
    }

    @Test("An index reports its file count, and a recent recovery folder is noticed")
    func readyAndRecovered() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent(".contextos")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(directory.appendingPathComponent("index.sqlite").path, &db) == SQLITE_OK)
        sqlite3_exec(db, "CREATE TABLE files (path TEXT); INSERT INTO files VALUES ('a'),('b'),('c');", nil, nil, nil)
        sqlite3_close(db)

        var status = ProjectIndexStatus.read(projectRoot: root)
        #expect(status.state == .ready(files: 3))
        #expect(status.updatedAt != nil && status.recoveredAt == nil)

        try FileManager.default.createDirectory(at: directory.appendingPathComponent("index-recovery-1"),
                                                withIntermediateDirectories: true)
        status = ProjectIndexStatus.read(projectRoot: root)
        #expect(status.recoveredAt != nil)
        // A week later the recovery is old news.
        status = ProjectIndexStatus.read(projectRoot: root, now: Date().addingTimeInterval(8 * 86_400))
        #expect(status.recoveredAt == nil)
    }

    @Test("An index file that is not a database reads as unreadable")
    func unreadableIndex() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent(".contextos")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not sqlite".utf8).write(to: directory.appendingPathComponent("index.sqlite"))
        #expect(ProjectIndexStatus.read(projectRoot: root).state == .unreadable)
    }

    @Test("The prompt hook counts only when its ContextOS program still exists")
    func promptHookDetection() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("contextos")
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        func settings(_ command: String) -> Data {
            let object: [String: Any] = ["hooks": ["UserPromptSubmit": [["hooks": [["type": "command", "command": command]]]]]]
            return try! JSONSerialization.data(withJSONObject: object)
        }
        #expect(ConnectionManager.registersPromptHook(settings: settings(binary.path + " hook")))
        #expect(!ConnectionManager.registersPromptHook(settings: settings(directory.appendingPathComponent("gone/contextos").path + " hook")))
        #expect(!ConnectionManager.registersPromptHook(settings: settings("/usr/bin/true")))
        #expect(!ConnectionManager.registersPromptHook(settings: Data("{".utf8)))
        #expect(!ConnectionManager.registersPromptHook(settings: Data("{}".utf8)))
    }
}
