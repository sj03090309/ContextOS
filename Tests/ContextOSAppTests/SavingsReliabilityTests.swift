import Foundation
import Testing
import SQLite3
import ContextOSCore
@testable import ContextOSApp

@Suite("Savings failure and recovery", .serialized)
@MainActor
struct SavingsReliabilityTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-savings-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    @Test("Corruption retains known values and timestamp; a later successful retry clears the error")
    func corruptAndRetry() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("usage.sqlite")
        do {
            let store = try UsageStore(path: file.path)
            try store.record(.init(project: "/fixture", query: "private fixture request", selectedTokens: 100,
                                   fullTokens: 900, contextScore: 80, fileCount: 1))
        }
        let original = try Data(contentsOf: file)
        let model = DashboardModel(startServices: false)
        let checkedAt = Date(timeIntervalSince1970: 100)
        let first = await DashboardModel.loadSavings(storePath: file.path)
        model.applySavings(first, force: true, now: checkedAt)
        #expect(model.totalSaved == 800 && model.queryCount == 1)
        let recent = model.recent
        model.tokensByDay = ["2026-11-01": 123]

        let damaged = Data("CORRUPT-PRIVATE-USAGE".utf8)
        try damaged.write(to: file)
        let failure = await DashboardModel.loadSavings(includeHistory: true, storePath: file.path)
        #expect(failure.unavailable)
        model.applySavings(failure, restoreHistory: true, force: true, now: checkedAt.addingTimeInterval(60))
        #expect(model.savingsUnavailable && model.savingsStatus == "통계 읽기 실패 · 이전 값 유지")
        #expect(model.savingsDisplayAvailable)
        #expect(model.totalSaved == 800 && model.queryCount == 1 && model.recent == recent)
        #expect(model.lastUpdated == checkedAt && model.tokensByDay == ["2026-11-01": 123])
        #expect(try Data(contentsOf: file) == damaged)

        try original.write(to: file)
        let recovered = await DashboardModel.loadSavings(storePath: file.path)
        #expect(!recovered.unavailable)
        model.applySavings(recovered, force: true, now: checkedAt.addingTimeInterval(120))
        #expect(!model.savingsUnavailable && model.savingsStatus == nil)
        #expect(model.totalSaved == 800 && model.lastUpdated == checkedAt.addingTimeInterval(120))
    }

    @Test("Cold failure is unavailable, while a successfully read empty database is a real zero")
    func coldFailureVersusZero() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = DashboardModel(startServices: false)
        let failed = await DashboardModel.loadSavings(storePath: root.path) // directory, not a database
        model.applySavings(failed)
        #expect(failed.unavailable && model.lastUpdated == nil)
        #expect(!model.savingsDisplayAvailable)
        #expect(model.savingsStatus == "통계 확인 불가 · 새로고침 필요")
        let empty = await DashboardModel.loadSavings(storePath: root.appendingPathComponent("empty.sqlite").path)
        #expect(!empty.unavailable && empty.queryCount == 0 && empty.totalSaved == 0)
        model.applySavings(empty)
        #expect(model.savingsStatus == nil && model.lastUpdated != nil)
        #expect(model.savingsDisplayAvailable)
    }

    @Test("A statement failure after database open is not reported as an empty successful read")
    func statementFailure() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("usage.sqlite")
        do { _ = try UsageStore(path: file.path) }
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "DROP TABLE usage; CREATE TABLE usage(ts REAL);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let result = await DashboardModel.loadSavings(storePath: file.path)
        #expect(result.unavailable)
        let store = try UsageStore(path: file.path)
        #expect(throws: (any Error).self) { try store.checkedSavingsTotals(since: 0) }
        #expect(throws: (any Error).self) { try store.checkedRecentEvents() }
    }
}
