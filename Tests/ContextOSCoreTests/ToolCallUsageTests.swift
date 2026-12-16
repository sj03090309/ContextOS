import Foundation
import Testing
import SQLite3
@testable import ContextOSCore

/// Every store here is in memory or under a temporary directory: these tests
/// must never open the real analytics database.
@Suite("Tool call counters")
struct ToolCallUsageTests {

    private func temporaryDatabase() throws -> (directory: URL, path: String) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-toolcalls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appendingPathComponent("usage.sqlite").path)
    }

    @Test("Calls add up per tool across projects, with the receipt figures")
    func totals() throws {
        let store = try UsageStore(path: ":memory:")
        try store.recordToolCall(ToolCallCount(tool: "read_optimized", project: "/a"))
        try store.recordToolCall(ToolCallCount(tool: "read_optimized", project: "/a", receiptSent: true, receiptMatched: true, bodiesElided: 3))
        try store.recordToolCall(ToolCallCount(tool: "read_optimized", project: "/b", receiptSent: true))
        try store.recordToolCall(ToolCallCount(tool: "read_optimized", project: "/b", receiptSent: true, receiptMatched: true, bodiesElided: -5))
        try store.recordToolCall(ToolCallCount(tool: "get_project_rules", project: "/a"))
        try store.recordToolCall(ToolCallCount(tool: ToolCallCount.promptHook, project: "/a"))

        let totals = try store.toolCallTotals(since: "0000-00-00")
        #expect(totals["read_optimized"] == ToolCallTotals(calls: 4, receiptSent: 3, receiptMatched: 2, bodiesElided: 3))
        #expect(totals["get_project_rules"] == ToolCallTotals(calls: 1))
        #expect(totals[ToolCallCount.promptHook] == ToolCallTotals(calls: 1))
        #expect(totals["index_project"] == nil)
    }

    @Test("Many calls stay one row per day, project and tool, and hold only counters")
    func boundedRows() throws {
        let database = try temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: database.directory) }
        let store = try UsageStore(path: database.path)
        for index in 0..<200 {
            try store.recordToolCall(ToolCallCount(tool: "read_optimized", project: "/a", receiptSent: index.isMultiple(of: 2)))
        }
        try store.recordToolCall(ToolCallCount(tool: "restore_session", project: "/a"))
        #expect(try store.toolCallTotals(since: "0000-00-00")["read_optimized"]
                == ToolCallTotals(calls: 200, receiptSent: 100))

        let raw = try RawDatabase(database.path)
        #expect(raw.integer("SELECT COUNT(*) FROM tool_calls_daily;") == 2)
        #expect(raw.strings("SELECT name FROM pragma_table_info('tool_calls_daily') ORDER BY cid;")
                == ["day", "project", "tool", "calls", "receipt_sent", "receipt_matched", "bodies_elided", "incomplete"])
        // The query history table is untouched by counting.
        #expect(raw.integer("SELECT COUNT(*) FROM usage;") == 0)
    }

    @Test("Totals cover only the requested days, and days past the retention are dropped on write")
    func daysAndRetention() throws {
        let store = try UsageStore(path: ":memory:")
        // Half past the hour: not a local midnight in any real time zone.
        let now = 1_800_001_800.0, day = 86_400.0
        let call = ToolCallCount(tool: "read_optimized", project: "/a")
        try store.recordToolCall(call, at: now - Double(UsageStore.toolCallRetentionDays + 5) * day)
        // Still inside the retention as seen from this write's own day.
        try store.recordToolCall(call, at: now - 10 * day)
        #expect(try store.toolCallTotals(since: "0000-00-00")["read_optimized"]?.calls == 2)

        try store.recordToolCall(call, at: now)   // drops the oldest day
        #expect(try store.toolCallTotals(since: "0000-00-00")["read_optimized"]?.calls == 2)
        try store.recordToolCall(call, at: now - 2 * day)
        #expect(try store.toolCallTotals(since: "0000-00-00")["read_optimized"]?.calls == 3)
        #expect(try store.toolCallTotals(since: TimeKeys.localDay(now - 2 * day))["read_optimized"]?.calls == 2)
        #expect(try store.toolCallTotals(since: TimeKeys.localDay(now))["read_optimized"]?.calls == 1)
        #expect(try store.toolCallTotals(since: TimeKeys.localDay(now + day)).isEmpty)
    }

    @Test("The best-effort writer swallows failures and gives up quickly on a busy database")
    func bestEffort() throws {
        let database = try temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: database.directory) }
        let call = ToolCallCount(tool: "read_optimized", project: "/a", receiptSent: true)

        // An unusable location: nothing is thrown and nothing is created.
        let blocker = database.directory.appendingPathComponent("file")
        try Data("x".utf8).write(to: blocker)
        UsageStore.recordToolCall(call, storePath: blocker.appendingPathComponent("usage.sqlite").path)
        #expect(try Data(contentsOf: blocker) == Data("x".utf8))

        UsageStore.recordToolCall(call, storePath: database.path)
        let store = try UsageStore(path: database.path)
        #expect(try store.toolCallTotals(since: "0000-00-00")["read_optimized"]?.calls == 1)

        // Another process holding the write lock costs this call its count,
        // not the five-second wait other writers accept. That also holds on the
        // first run after an upgrade, when the table is still to be created.
        let writer = try RawDatabase(database.path)
        for upgrading in [false, true] {
            if upgrading {
                #expect(try store.toolCallTotals(since: "0000-00-00")["read_optimized"]?.calls == 1)
                #expect(sqlite3_exec(writer.db, "DROP TABLE tool_calls_daily;", nil, nil, nil) == SQLITE_OK)
            }
            #expect(sqlite3_exec(writer.db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK)
            let started = Date()
            UsageStore.recordToolCall(call, maxWaitMilliseconds: 50, storePath: database.path)
            #expect(Date().timeIntervalSince(started) < 2)
            #expect(sqlite3_exec(writer.db, "COMMIT;", nil, nil, nil) == SQLITE_OK)
        }

        UsageStore.recordToolCall(call, storePath: database.path)
        #expect(try store.toolCallTotals(since: "0000-00-00")["read_optimized"]
                == ToolCallTotals(calls: 1, receiptSent: 1))
    }

    @Test("The period ends today and counts whole local days")
    func period() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Seoul"))
        // 2026-12-03 00:30 in Seoul is still 2026-12-02 in UTC.
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 0, minute: 30)))
        #expect(ToolCallReport.period(days: 7, now: now, calendar: calendar) == ("2026-11-27", "2026-12-03"))
        #expect(ToolCallReport.period(days: 1, now: now, calendar: calendar) == ("2026-12-03", "2026-12-03"))
        #expect(ToolCallReport.period(days: 0, now: now, calendar: calendar) == ("2026-12-03", "2026-12-03"))
    }

    @Test("The summary lists every tool and says what the receipt figures mean")
    func report() {
        func text(_ totals: [String: ToolCallTotals], days: Int = 7) -> String {
            ToolCallReport.text(totals: totals, days: days, firstDay: "2026-11-27", lastDay: "2026-12-03")
        }
        let empty = text([:])
        #expect(empty.contains("최근 7일 (2026-11-27 ~ 2026-12-03)"))
        for tool in MCPToolContract.all.compactMap({ $0["name"] as? String }) { #expect(empty.contains("  \(tool): 0회")) }
        #expect(empty.contains("프롬프트 힌트 주입(prompt_hook): 0회"))
        #expect(empty.contains("기록된 호출이 없습니다"))
        #expect(!empty.contains("반환율"))
        #expect(text([:], days: 1).contains("오늘 (2026-12-03)"))

        #expect(empty.contains("기억 자동 전달(memory_note): 0회"))
        // Notes handed over on their own are not tool calls.
        let notesOnly = text([ToolCallCount.memoryNote: ToolCallTotals(calls: 4)])
        #expect(notesOnly.contains("기억 자동 전달(memory_note): 4회"))
        #expect(notesOnly.contains("기록된 호출이 없습니다"))
        #expect(!notesOnly.contains("  memory_note: 4회"))
        // A definition added after a search is the hook's, not a tool call.
        let followUps = text([ToolCallCount.searchFollowUp: ToolCallTotals(calls: 5)])
        #expect(followUps.contains("검색 뒤 정의 안내(search_followup): 5회"))
        #expect(!followUps.contains("  search_followup: 5회") && followUps.contains("기록된 호출이 없습니다"))

        let hintsOnly = text([ToolCallCount.promptHook: ToolCallTotals(calls: 9), "restore_session": ToolCallTotals(calls: 2)])
        #expect(hintsOnly.contains("힌트는 9번 넣었지만 read_optimized 호출은 없었습니다"))
        // The hint no longer asks for a tool call, so its absence is not a refusal.
        #expect(hintsOnly.contains("도구 호출을 권하지 않으므로") && !hintsOnly.contains("부르지 않았다는 뜻"))
        #expect(text(["restore_session": ToolCallTotals(calls: 2)]).contains("read_optimized 호출이 없어서"))

        let neverReturned = text(["read_optimized": ToolCallTotals(calls: 8)])
        #expect(neverReturned.contains("  read_optimized: 8회"))
        #expect(neverReturned.contains("반환율: 0% (8회 중 0회)"))
        #expect(neverReturned.contains("일치율: 해당 없음"))
        #expect(neverReturned.contains("receipt를 돌려준 호출이 한 번도 없어서 중복 생략 효과가 없었습니다"))

        let neverMatched = text(["read_optimized": ToolCallTotals(calls: 8, receiptSent: 3)])
        #expect(neverMatched.contains("반환율: 38% (8회 중 3회)"))
        #expect(neverMatched.contains("일치율: 0% (돌려준 3회 중 0회)"))
        #expect(neverMatched.contains("receipt는 3번 돌아왔지만"))

        let nothingRepeated = text(["read_optimized": ToolCallTotals(calls: 8, receiptSent: 3, receiptMatched: 2)])
        #expect(nothingRepeated.contains("receipt는 2번 맞았지만"))

        let working = text(["read_optimized": ToolCallTotals(calls: 12, receiptSent: 5, receiptMatched: 4, bodiesElided: 9),
                            "retired_tool": ToolCallTotals(calls: 1)])
        #expect(working.contains("반환율: 42% (12회 중 5회)"))
        #expect(working.contains("일치율: 80% (돌려준 5회 중 4회)"))
        #expect(working.contains("생략된 본문: 9개"))
        #expect(working.contains("receipt가 맞은 호출 4번에서 이미 보낸 본문 9개를 다시 보내지 않았습니다"))
        #expect(working.contains("  retired_tool: 1회"))
    }
    @Test("Incomplete answers and agent calls are counted, with the hint left out of agent calls")
    func incompleteAndClients() throws {
        let store = try UsageStore(path: ":memory:")
        let now = 1_800_001_800.0
        try store.recordToolCall(ToolCallCount(tool: "read_optimized", project: "/a", incomplete: true, client: "Codex"), at: now)
        try store.recordToolCall(ToolCallCount(tool: "read_optimized", project: "/a", client: "Codex"), at: now + 60)
        try store.recordToolCall(ToolCallCount(tool: "get_project_rules", project: "/b", client: "Claude Code"), at: now + 30)
        try store.recordToolCall(ToolCallCount(tool: ToolCallCount.promptHook, project: "/b", client: "Claude Code"), at: now + 90)
        try store.recordToolCall(ToolCallCount(tool: "restore_session", project: "/b"), at: now + 120)

        #expect(try store.toolCallTotals(since: "0000-00-00")["read_optimized"] == ToolCallTotals(calls: 2, incomplete: 1))
        let clients = try store.clientCallRows(since: "0000-00-00").sorted { $0.client < $1.client }
        #expect(clients.map(\.client) == ["Claude Code", "Codex"])
        #expect(clients.map(\.calls) == [1, 2])
        #expect(clients[0].lastCall == now + 30)
        #expect(clients[1].lastCall == now + 60)
        let rows = try store.toolCallRows(since: "0000-00-00")
        #expect(rows.count == 4)
        #expect(rows.first { $0.tool == "read_optimized" }?.totals.incomplete == 1)
    }

    @Test("An older database gains the new columns, keeps its rows, and old deliveries stay of unknown completeness")
    func migratesOlderDatabase() throws {
        let database = try temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: database.directory) }
        do {
            let store = try UsageStore(path: database.path)
            try store.recordToolCall(ToolCallCount(tool: "read_optimized", project: "/a"))
            try store.record(UsageEvent(project: "/a", query: "q", selectedTokens: 10, fullTokens: 50,
                                        contextScore: 80, fileCount: 2))
        }
        do {
            let raw = try RawDatabase(database.path)
            raw.execute("ALTER TABLE tool_calls_daily DROP COLUMN incomplete;")
            raw.execute("ALTER TABLE usage DROP COLUMN omitted;")
            raw.execute("DROP TABLE client_calls_daily;")
        }
        let store = try UsageStore(path: database.path)
        // A second open finds the columns already there.
        _ = try UsageStore(path: database.path)
        try store.recordToolCall(ToolCallCount(tool: "read_optimized", project: "/a", incomplete: true, client: "Codex"))
        try store.record(UsageEvent(project: "/a", query: "q2", selectedTokens: 10, fullTokens: 50,
                                    contextScore: 80, fileCount: 2, omitted: 2))
        #expect(try store.toolCallTotals(since: "0000-00-00")["read_optimized"] == ToolCallTotals(calls: 2, incomplete: 1))
        #expect(try store.clientCallRows(since: "0000-00-00").map(\.calls) == [1])
        let events = try store.checkedRecentEvents(limit: 5)
        #expect(events.first { $0.query == "q" }?.omitted == nil)
        #expect(events.first { $0.query == "q2" }?.omitted == 2)
    }

    @Test("MCP client names map to the agents the dashboard shows")
    func agentLabels() {
        #expect(ToolCallCount.agentLabel(forClient: "claude-code") == "Claude Code")
        #expect(ToolCallCount.agentLabel(forClient: "Claude Desktop") == "Claude Code")
        #expect(ToolCallCount.agentLabel(forClient: "codex-mcp-client") == "Codex")
        #expect(ToolCallCount.agentLabel(forClient: "cursor") == "기타")
        #expect(ToolCallCount.agentLabel(forClient: nil) == "기타")
    }

}

private final class RawDatabase {
    let db: OpaquePointer
    init(_ path: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(path, &handle) == SQLITE_OK, let handle else { throw CocoaError(.fileReadUnknown) }
        db = handle
    }
    deinit { sqlite3_close(db) }

    func strings(_ sql: String) -> [String] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(String(cString: sqlite3_column_text(stmt, 0))) }
        return out
    }

    func integer(_ sql: String) -> Int? { strings(sql).first.flatMap(Int.init) }

    func execute(_ sql: String) {
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        precondition(result == SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }
}
