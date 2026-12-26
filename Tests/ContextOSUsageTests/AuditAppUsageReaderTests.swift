import Foundation
import Testing
@testable import ContextOSCore
import ContextOSUsage

/// Expected totals below are worked out by hand from the records written.
/// `claude(output:)` costs 180 + output tokens.
@Suite("Audit: usage readers", .serialized) struct AuditAppUsageReaderTests {
    private let f = ConcurrentUsageTests()
    private let day = 86_400.0

    private func withHome(_ body: (URL) throws -> Void) throws {
        let home = try f.home(); defer { try? FileManager.default.removeItem(at: home) }
        try body(home)
    }
    private func reader(entries: Int = 100_000, metrics: Int = 20_000) -> ConcurrentUsageReader {
        ConcurrentUsageReader(maximumMetrics: metrics, maximumEntries: entries)
    }
    private func append(_ lines: [[String: Any]], to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
        try handle.seekToEnd()
        for line in lines { try handle.write(contentsOf: JSONSerialization.data(withJSONObject: line) + Data([10])) }
    }
    private func allTime(_ files: [(URL, String)], cache: TranscriptCache) -> AgentUsageSnapshot {
        cache.snapshot(of: files.map { (url: $0.0, agent: $0.1) })
    }
    private func database(_ home: URL) -> String { home.appendingPathComponent("usage.sqlite").path }
    private func inZone(_ name: String, _ body: () throws -> Void) rethrows {
        let old = ProcessInfo.processInfo.environment["TZ"]
        setenv("TZ", name, 1); NSTimeZone.resetSystemTimeZone()
        defer {
            if let old { setenv("TZ", old, 1) } else { unsetenv("TZ") }
            NSTimeZone.resetSystemTimeZone()
        }
        try body()
    }

    @Test("Records older than the week never use up the limit of today's")
    func oldRecordsLeaveRoom() throws {
        try withHome { home in
            // 30 days ago: 5,000 messages of 180. Today: 10 of 200.
            let old = (0..<5_000).map { f.claude("old-\($0)", output: 0, seconds: -30 * day + Double($0)) }
            let today = (0..<10).map { f.claude("new-\($0)", output: 20, seconds: Double(-60 + $0)) }
            _ = try f.write(old + today, ".claude/projects/p/a.jsonl", home: home)
            let value = reader().snapshot(home: home, now: f.now, timeZone: .gmt)
            #expect(value.widget.today == 2_000)
            #expect(value.widget.weekTotal == 2_000)
            #expect(value.sessions.first?.totalTokens == 902_000) // 5,000 * 180 + 2,000
            #expect(value.widget.providers[1].issues?.contains(.recordLimit) != true)
            #expect(value.widget.providers[1].state == .ready)
        }
    }

    @Test("Over the limit the oldest records are the ones left out, across files")
    func limitDropsOldest() throws {
        try withHome { home in
            _ = try f.write((0..<6).map { f.claude("a-\($0)", output: 20, seconds: -3 * day + Double($0)) },
                            ".claude/projects/p/a.jsonl", home: home)
            var second = (0..<4).map { f.claude("b-\($0)", output: 20, seconds: Double(-60 + $0)) }
            for index in second.indices { second[index]["sessionId"] = "claude-2" }
            let url = try f.write(second, ".claude/projects/p/b.jsonl", home: home)
            let limited = reader(metrics: 5)
            var value = limited.snapshot(home: home, now: f.now, timeZone: .gmt)
            // 4 of today and the newest one of three days ago.
            #expect(value.widget.today == 800)
            #expect(value.widget.weekTotal == 1_000)
            #expect(value.widget.providers[1].issues?.contains(.recordLimit) == true)
            // New work keeps arriving in the figure once the limit is reached.
            var more = f.claude("b-new", output: 120, seconds: -1); more["sessionId"] = "claude-2"
            try append([more], to: url)
            value = limited.snapshot(home: home, now: f.now, timeZone: .gmt)
            #expect(value.widget.today == 1_100)
            #expect(value.widget.weekTotal == 1_100)
            // Summed outside the macro: Swift 6.1 gives up type-checking it inside.
            var sessionTotal = 0
            for session in value.sessions { sessionTotal += Int(session.totalTokens ?? 0) }
            #expect(sessionTotal == 2_300) // 10 * 200 + 300
        }
    }

    @Test("A legacy cumulative counter keeps its days when the start is out of range")
    func counterBaseline() throws {
        try withHome { home in
            // 1,000 by day -20, 1,500 by day -2, 1,700 today; a repeated old
            // message id must not come back as new usage either.
            _ = try f.write(f.meta("a") + [f.counter(400, -21 * day), f.counter(1_000, -20 * day),
                                           f.counter(1_500, -2 * day), f.counter(1_700, -30)],
                            ".codex/sessions/2025/10/12/rollout-a.jsonl", home: home)
            let source = f.claude("m", output: 20, seconds: -20 * day)
            let url = try f.write([source], ".claude/projects/p/a.jsonl", home: home)
            let shared = reader()
            var value = shared.snapshot(home: home, now: f.now, timeZone: .gmt)
            #expect(value.widget.today == 200)
            #expect(value.widget.weekTotal == 700)
            #expect(value.sessions.first { $0.agent == "Codex" }?.totalTokens == 1_700)
            try append([f.claude("m", output: 20, seconds: -5)], to: url)
            value = shared.snapshot(home: home, now: f.now, timeZone: .gmt)
            #expect(value.widget.today == 200)
            #expect(value.sessions.first { $0.agent == "Claude Code" }?.totalTokens == 200)
        }
    }

    @Test("Unrelated and old files do not keep today's session from being found")
    func discoveryScope() throws {
        try withHome { home in
            let old = home.appendingPathComponent(".codex/sessions/2025/08/01")
            try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
            for index in 0..<60 {
                let file = old.appendingPathComponent("rollout-\(index).jsonl")
                try Data("{}\n".utf8).write(to: file)
                try FileManager.default.setAttributes([.modificationDate: f.now.addingTimeInterval(-60 * day)], ofItemAtPath: file.path)
            }
            _ = try f.write(f.meta("a") + [f.counter(777)], ".codex/sessions/2025/10/12/rollout-a.jsonl", home: home)
            // A Claude session's own folder is never listed.
            for index in 0..<60 {
                _ = try f.write([f.claude("sub-\(index)")], ".claude/projects/p/a/subagents/\(index).jsonl", home: home)
            }
            _ = try f.write([f.claude("top")], ".claude/projects/p/a.jsonl", home: home)
            var value = reader().snapshot(home: home, now: f.now, timeZone: .gmt)
            #expect(value.widget.today == 977) // 777 + 200
            #expect(value.widget.providers.prefix(2).allSatisfy { $0.state == .ready && $0.issues == nil })
            // Even a tree over the safety limit gives up its oldest folders first.
            value = reader(entries: 20).snapshot(home: home, now: f.now, timeZone: .gmt)
            #expect(value.widget.today == 977) // 777 + 200
            #expect(value.widget.providers[0].issues == [.scanLimit])
        }
    }

    @Test("A long request copy is not a missing usage record, an unknown long line may be")
    func oversizedLines() throws {
        try withHome { home in
            func raw(_ type: String) -> Data { Data("{\"type\":\"\(type)\",\"a\":\"\(String(repeating: "x", count: 5_000))\"}\n".utf8) }
            let first = try JSONSerialization.data(withJSONObject: f.claude("m")) + Data([10])
            let url = home.appendingPathComponent(".claude/projects/p/a.jsonl")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            for (type, missing) in [("api-request-blob", false), ("something-new", true)] {
                try (first + raw(type)).write(to: url)
                let value = ConcurrentUsageReader(maximumLineBytes: 1_024).snapshot(home: home, now: f.now, timeZone: .gmt)
                #expect(value.widget.today == 200)
                #expect((value.widget.providers[1].issues?.contains(.oversizedRecord) == true) == missing)
                #expect((value.sessions.first?.state == .unknown) == missing)
                #expect(raw(type).withUnsafeBytes { UsageRecordRules.mayCarryUsage(oversized: $0, claude: true) } == missing)
            }
        }
    }

    @Test("A log emptied and rewritten longer in place is read again from its start")
    func rewrittenInPlace() throws {
        try withHome { home in
            let url = try f.write([f.claude("a", output: 320), f.claude("b", output: 320)], ".claude/projects/p/a.jsonl", home: home)
            let week = reader(), cache = TranscriptCache(storePath: database(home))
            #expect(week.snapshot(home: home, now: f.now, timeZone: .gmt).widget.today == 1_000)
            #expect(allTime([(url, "Claude Code")], cache: cache).totalTokens == 1_000)
            // Same inode: 20 messages of 200, longer than before.
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 0); try handle.close()
            try append((0..<20).map { f.claude("c-\($0)", output: 20) }, to: url)
            #expect(week.snapshot(home: home, now: f.now, timeZone: .gmt).widget.today == 4_000)
            #expect(allTime([(url, "Claude Code")], cache: cache).totalTokens == 4_000)
            // An ordinary append still continues, here and after a restart.
            try append([f.claude("d", output: 20)], to: url)
            #expect(week.snapshot(home: home, now: f.now, timeZone: .gmt).widget.today == 4_200)
            #expect(allTime([(url, "Claude Code")], cache: TranscriptCache(storePath: database(home))).totalTokens == 4_200)
        }
    }

    @Test("All-time days follow a changed time zone, also after a restart")
    func timeZoneChange() throws {
        try withHome { home in
            // 2025-10-12 00:29 UTC: the 12th in Seoul, still the 11th in Los Angeles.
            let claude = try f.write([f.claude("m", seconds: -60)], ".claude/projects/p/a.jsonl", home: home)
            let codex = try f.write(f.meta("a") + [f.counter(300, -60)], ".codex/sessions/rollout-a.jsonl", home: home)
            let files = [(claude, "Claude Code"), (codex, "Codex")]
            let cache = TranscriptCache(storePath: database(home))
            inZone("Asia/Seoul") { #expect(allTime(files, cache: cache).byDay == ["2025-10-12": 500]) }
            inZone("America/Los_Angeles") {
                #expect(allTime(files, cache: cache).byDay == ["2025-10-11": 500])
                #expect(allTime(files, cache: TranscriptCache(storePath: database(home))).byDay == ["2025-10-11": 500])
            }
        }
    }

    @Test("A Codex session continued with a counter from zero counts both parts, a copy only once")
    func restartedCounter() throws {
        try withHome { home in
            let first = try f.write(f.meta("a") + [f.counter(100, -900), f.counter(300, -800)], ".codex/sessions/rollout-1.jsonl", home: home)
            let second = try f.write(f.meta("a") + [f.counter(120, -700)], ".codex/sessions/rollout-2.jsonl", home: home)
            let copy = try f.write(f.meta("a") + [f.counter(100, -900)], ".codex/sessions/rollout-3.jsonl", home: home)
            let all = allTime([(first, "Codex"), (second, "Codex"), (copy, "Codex")], cache: TranscriptCache(storePath: database(home)))
            #expect(all.totalTokens == 420)
            #expect(reader().snapshot(home: home, now: f.now, timeZone: .gmt).widget.today == 420)
        }
    }

    @Test("Yesterday and the start of a week follow the calendar across a clock change")
    func calendarDays() throws {
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        // Clocks went forward on 2026-03-08 and back on 2026-11-01.
        let spring = try #require(ISO8601DateFormatter().date(from: "2026-03-09T00:30:00-07:00")).timeIntervalSince1970
        #expect(CalendarGrid.heading("2026-03-08", now: spring, timeZone: zone) == "어제")
        #expect(CalendarGrid.heading("2026-03-07", now: spring, timeZone: zone) == "3월 7일")
        #expect(TimeKeys.localDay(TimeKeys.localStartOfDay(spring, daysBefore: 6, timeZone: zone), timeZone: zone) == "2026-03-03")
        let autumn = try #require(ISO8601DateFormatter().date(from: "2026-11-01T23:30:00-08:00")).timeIntervalSince1970
        #expect(CalendarGrid.heading("2026-10-31", now: autumn, timeZone: zone) == "어제")
    }

    @Test("A damaged reset time is not a time")
    func absurdReset() throws {
        try withHome { home in
            func limits(_ window: [String: Any]) -> [String: Any] {
                ["type": "event_msg", "timestamp": f.stamp(-10),
                 "payload": ["type": "token_count", "rate_limits": ["primary": window.merging(["used_percent": 10, "window_minutes": 300]) { a, _ in a }]]]
            }
            for (index, window) in [["resets_at": 1e22], ["resets_in_seconds": 1e21], ["resets_in_seconds": 600.0]].enumerated() {
                _ = try f.write(f.meta("a") + [limits(window)], ".codex/sessions/rollout-a.jsonl", home: home)
                let read = reader().snapshot(home: home, now: f.now, timeZone: .gmt).codexRateLimits
                #expect(read?.windows.count == 1)
                #expect((read?.windows.first?.resetsAt == nil) == (index < 2))
            }
        }
    }
}
