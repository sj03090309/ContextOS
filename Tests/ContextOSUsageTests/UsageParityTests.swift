import Foundation
import Testing
@testable import ContextOSCore
import ContextOSUsage

/// The all-time totals (`AgentSessionReader` via `TranscriptCache`) and the
/// seven-day view (`ConcurrentUsageReader`) must read the same records the
/// same way: same tokens, same de-duplication, same failed-line counts.
@Suite struct UsageParityTests {
    private let fixture = ConcurrentUsageTests()

    private func both(_ home: URL) throws -> (all: AgentUsageSnapshot, week: ConcurrentUsageSnapshot, db: String) {
        var files: [(url: URL, agent: String)] = []
        let fm = FileManager.default
        let claude = home.appendingPathComponent(".claude/projects")
        for dir in (try? fm.contentsOfDirectory(at: claude, includingPropertiesForKeys: nil)) ?? [] {
            for file in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            where file.pathExtension == "jsonl" { files.append((file, "Claude Code")) }
        }
        let codex = home.appendingPathComponent(".codex/sessions")
        if let walker = fm.enumerator(at: codex, includingPropertiesForKeys: nil) {
            for case let file as URL in walker where file.lastPathComponent.hasPrefix("rollout-") {
                files.append((file, "Codex"))
            }
        }
        let db = home.appendingPathComponent("usage.sqlite").path
        let all = TranscriptCache(storePath: db).snapshot(of: files)
        let week = ConcurrentUsageReader().snapshot(home: home, now: fixture.now, timeZone: .gmt)
        return (all, week, db)
    }

    private func weekTotal(_ week: ConcurrentUsageSnapshot, _ agent: String) -> Int {
        Int(week.week.agentDays.values.compactMap { $0[agent] }.reduce(0, UsageNumbers.add))
    }

    private func line(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: .sortedKeys), as: UTF8.self)
    }

    private func writeRaw(_ lines: [String], _ relative: String, home: URL) throws {
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func claude(_ id: String?, session: String = "claude-1", usage: [String: Any],
                        seconds: Double = -5, stamp: Bool = true, extra: [String: Any] = [:]) -> [String: Any] {
        var message: [String: Any] = ["model": "claude-test", "usage": usage]
        if let id { message["id"] = id }
        var object: [String: Any] = ["type": "assistant", "sessionId": session, "cwd": "/private/project",
                                     "uuid": UUID().uuidString, "message": message]
        if stamp { object["timestamp"] = fixture.stamp(seconds) }
        return object.merging(extra) { $1 }
    }

    private let full: [String: Any] = ["input_tokens": 100, "output_tokens": 20,
                                       "cache_read_input_tokens": 50, "cache_creation_input_tokens": 30]

    // MARK: - Claude Code

    @Test func claudeReadersAgreeOnOddLinesAndResumedCopies() throws {
        let h = try fixture.home(); defer { try? FileManager.default.removeItem(at: h) }
        var streamed = full; streamed["output_tokens"] = 5
        var final = full; final["output_tokens"] = 25
        let original = [
            try line(claude("m1", usage: full)),                                        // 200
            try line(claude("m2", usage: streamed, seconds: -4)),                       // streamed copy...
            try line(claude("m2", usage: final, seconds: -4)),                          // ...largest wins: 205
            try line(claude("m3", usage: ["input_tokens": 7, "output_tokens": 3], seconds: -3)), // no cache fields: 10
            try line(claude(nil, usage: full)),                                         // no message id: failed
            try line(claude("m4", usage: ["input_tokens": 9], seconds: -3)),            // no output_tokens: failed
            try line(claude("m5", usage: ["input_tokens": -1, "output_tokens": 2])),    // negative: failed
            try line(claude("m6", usage: full, stamp: false)),                          // no timestamp: failed
            try line(claude("side", usage: full, extra: ["isSidechain": true])),        // subagent: not counted
            "{\"type\":\"assistant\",\"message\":{\"usage\":{\"input_tokens\":1",       // broken JSON: failed
            try line(["type": "user", "sessionId": "claude-1", "timestamp": fixture.stamp(-6),
                      "message": ["content": "{\"usage\": 1}"]])                         // text mentioning usage: ignored
        ]
        try writeRaw(original, ".claude/projects/p/original.jsonl", home: h)
        // A resumed session repeats the parent's messages under its own sessionId.
        try writeRaw([
            try line(claude("m1", session: "claude-2", usage: full)),
            try line(claude("m2", session: "claude-2", usage: streamed, seconds: -4)),
            try line(claude("m7", session: "claude-2", usage: ["input_tokens": 1, "output_tokens": 1], seconds: -1))
        ], ".claude/projects/p/resumed.jsonl", home: h)
        // A byte-for-byte copy of the original in another folder.
        try writeRaw(original, ".claude/projects/q/copy.jsonl", home: h)

        let (all, week, db) = try both(h)
        let expected = 200 + 205 + 10 + 2
        #expect(all.byAgent["Claude Code"] == expected)
        #expect(weekTotal(week, "Claude Code") == expected)
        #expect(week.widget.today == Int64(expected))
        let allHealth = try #require(all.formatHealth["Claude Code"])
        let weekHealth = try #require(week.formatHealth["Claude Code"])
        #expect(allHealth.recognizedLines == weekHealth.recognizedLines)
        #expect(allHealth.failedLines == weekHealth.failedLines)
        #expect(allHealth.failedLines == 2 * 5)              // five failed lines in each of two copies
        #expect(allHealth.recognizedLines == 2 * 4 + 3)
        // Ten failures against eleven readable records: both call it a format change.
        #expect(allHealth.formatWarning && weekHealth.formatWarning)
        // Saved counts carry the same health after a restart.
        #expect(AgentSessionReader.savedSnapshot(from: try UsageStore(path: db)).formatHealth == all.formatHealth)
        // A resumed copy is credited once, to the session active earliest.
        let sessions = week.sessions.filter { $0.agent == "Claude Code" }
        #expect(sessions.compactMap(\.todayTokens).reduce(0, +) == Int64(expected))
    }

    // MARK: - Codex

    private func request(_ id: String?, thread: String = "a", usage: [String: Any]? = nil, tokens: Int = 20,
                         seconds: Double = -5) -> [String: Any] {
        var payload: [String: Any] = ["thread_id": thread,
                                      "usage": usage ?? ["total_tokens": tokens, "input_tokens": tokens, "output_tokens": 0]]
        if let id { payload["response_id"] = id }
        return ["type": "token_usage_record", "timestamp": fixture.stamp(seconds), "payload": payload]
    }

    @Test func codexReadersAgreeOnRequestsLegacyCopiesForksAndOddLines() throws {
        let h = try fixture.home(); defer { try? FileManager.default.removeItem(at: h) }
        let modern = [
            try line(fixture.meta("a")[0]), try line(fixture.meta("a")[1]),
            try line(fixture.counter(900_000, -20)),                         // echo, replaced by requests
            try line(request("r1")), try line(request("r2", tokens: 30, seconds: -3)),
            try line(request("r1")),                                         // repeated record
            try line(request("r3", usage: ["input_tokens": 5])),             // no total_tokens: failed
            try line(request(nil)),                                          // no response id: failed
            "{\"type\":\"token_usage_record\",\"payload\":{\"usage\":{",     // broken JSON: failed
        ]
        try writeRaw(modern, ".codex/sessions/2025/rollout-a.jsonl", home: h)
        try writeRaw(modern, ".codex/sessions/2025/rollout-a-copy.jsonl", home: h)

        let legacy = [
            try line(fixture.meta("b")[0]), try line(fixture.meta("b")[1]),
            try line(fixture.counter(100, -30)), try line(fixture.counter(150, -20)),
            try line(["type": "event_msg", "timestamp": fixture.stamp(-15),
                      "payload": ["type": "token_count", "info": ["total_token_usage": ["input_tokens": 3]]]]), // failed
        ]
        try writeRaw(legacy, ".codex/sessions/2025/rollout-b.jsonl", home: h)
        try writeRaw(legacy, ".codex/sessions/2025/rollout-b-copy.jsonl", home: h)

        // A fork replays its parent's requests and counters; only its own count.
        let child: [String: Any] = ["type": "session_meta", "timestamp": fixture.stamp(-90),
            "payload": ["id": "child", "forked_from_id": "parent", "source": "subagent"]]
        try writeRaw([try line(fixture.meta("parent")[0]), try line(request("parent-r", thread: "parent", tokens: 100))],
                     ".codex/sessions/2025/rollout-parent.jsonl", home: h)
        try writeRaw([try line(child), try line(fixture.meta("parent")[0]),
                      try line(request("parent-r", thread: "parent", tokens: 100)), try line(fixture.counter(5_000)),
                      try line(request("child-r", thread: "child", tokens: 30))],
                     ".codex/sessions/2025/rollout-child.jsonl", home: h)

        let (all, week, _) = try both(h)
        let expected = 20 + 30 + 150 + 100 + 30
        #expect(all.byAgent["Codex"] == expected)
        #expect(weekTotal(week, "Codex") == expected)
        let allHealth = try #require(all.formatHealth["Codex"])
        let weekHealth = try #require(week.formatHealth["Codex"])
        #expect(allHealth.failedLines == weekHealth.failedLines)
        #expect(allHealth.recognizedLines == weekHealth.recognizedLines)
        #expect(allHealth.failedLines == 2 * 3 + 2 * 1)
        #expect(allHealth.recognizedLines == 2 * 4 + 2 * 2 + 1 + 2)
        // Eight failures against fifteen readable records: both call it a format change.
        #expect(allHealth.formatWarning && weekHealth.formatWarning)
    }

    // MARK: - Format warnings

    @Test func changedFieldNamesRaiseTheSameFormatWarningOnBothPaths() throws {
        let h = try fixture.home(); defer { try? FileManager.default.removeItem(at: h) }
        try writeRaw((1...4).map { n in
            try line(claude("m\(n)", usage: ["inputTokens": 100, "outputTokens": 20], seconds: Double(-n)))
        }, ".claude/projects/p/a.jsonl", home: h)
        try writeRaw([try line(fixture.meta("a")[0]),
                      try line(request("r1", usage: ["totalTokens": 20]))], ".codex/sessions/rollout-a.jsonl", home: h)
        let (all, week, _) = try both(h)
        #expect(all.formatWarningAgents == ["Claude Code", "Codex"])
        #expect(week.formatWarningAgents == ["Claude Code", "Codex"])
        #expect(week.formatHealth["Claude Code"]?.failedLines == 4)
        #expect(all.byAgent["Claude Code"] == nil && week.widget.today == nil)
    }

    @Test func largeTranscriptsWithNoUsageWarnButAFreshSessionDoesNot() throws {
        let h = try fixture.home(); defer { try? FileManager.default.removeItem(at: h) }
        let user = try line(["type": "user", "sessionId": "claude-1", "timestamp": fixture.stamp(-5),
                             "cwd": "/private/project", "message": ["content": String(repeating: "x", count: 1000)]])
        try writeRaw([user], ".claude/projects/p/fresh.jsonl", home: h)
        var (all, week, _) = try both(h)
        #expect(all.formatWarningAgents.isEmpty && week.formatWarningAgents.isEmpty)

        try writeRaw(Array(repeating: user, count: 300), ".claude/projects/p/big.jsonl", home: h)
        (all, week, _) = try both(h)
        #expect(all.formatWarningAgents == ["Claude Code"])
        #expect(week.formatWarningAgents == ["Claude Code"])
    }

    @Test func formatWarningThresholds() {
        #expect(!UsageFormatHealth().formatWarning)
        #expect(UsageFormatHealth(recognizedLines: 0, failedLines: 1).formatWarning)
        #expect(!UsageFormatHealth(recognizedLines: 100, failedLines: 2).formatWarning)   // too few to judge
        #expect(!UsageFormatHealth(recognizedLines: 100, failedLines: 20).formatWarning)  // 16.7%
        #expect(UsageFormatHealth(recognizedLines: 80, failedLines: 20).formatWarning)    // 20%
        #expect(!UsageFormatHealth(bytesRead: UsageFormatHealth.silentBytes - 1).formatWarning)
        #expect(UsageFormatHealth(bytesRead: UsageFormatHealth.silentBytes).formatWarning)
    }

    // MARK: - Codex plan limits

    private func tokenCount(_ seconds: Double, rateLimits: Any) -> [String: Any] {
        ["type": "event_msg", "timestamp": fixture.stamp(seconds),
         "payload": ["type": "token_count", "info": NSNull(), "rate_limits": rateLimits]]
    }

    @Test func latestCodexRateLimitsAreKeptAndStaleWindowsHidden() throws {
        let h = try fixture.home(); defer { try? FileManager.default.removeItem(at: h) }
        let now = fixture.now
        let resets = now.addingTimeInterval(3600).timeIntervalSince1970
        _ = try fixture.write(fixture.meta("a") + [
            tokenCount(-60, rateLimits: ["primary": ["used_percent": 10.0, "window_minutes": 300, "resets_at": resets]]),
            tokenCount(-10, rateLimits: ["primary": ["used_percent": 42.5, "window_minutes": 300, "resets_at": resets],
                                         "secondary": ["used_percent": 7, "window_minutes": 10080, "resets_in_seconds": 86400],
                                         "credits": ["has_credits": false]]),
            tokenCount(-5, rateLimits: "unexpected shape"),
        ], ".codex/sessions/rollout-a.jsonl", home: h)
        _ = try fixture.write(fixture.meta("b") + [
            tokenCount(-30, rateLimits: ["primary": ["used_percent": 99.0, "window_minutes": 300, "resets_at": resets]]),
        ], ".codex/sessions/rollout-b.jsonl", home: h)

        let value = ConcurrentUsageReader().snapshot(home: h, now: now, timeZone: .gmt)
        let limits = try #require(value.codexRateLimits)
        #expect(limits.observedAt == now.addingTimeInterval(-10))
        #expect(limits.windows.map(\.name) == ["primary", "secondary"])
        #expect(limits.windows.first?.usedPercent == 42.5 && limits.windows.first?.windowMinutes == 300)
        #expect(limits.windows.last?.resetsAt == now.addingTimeInterval(-10 + 86400))
        // An unknown rate_limits shape is not a damaged usage record.
        #expect(value.widget.providers.first { $0.name == "Codex" }?.issues == nil)

        #expect(limits.current(at: now).count == 2)
        #expect(limits.current(at: now.addingTimeInterval(7200)).map(\.name) == ["secondary"])
        #expect(limits.current(at: now.addingTimeInterval(2 * 86400)).isEmpty)
    }

    @Test func rateLimitWindowsWithoutResetOrFromTheFutureAreNotShown() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let open = RateLimitWindow(name: "primary", windowMinutes: 300, usedPercent: 5, resetsAt: nil)
        let reset = RateLimitWindow(name: "primary", windowMinutes: 300, usedPercent: 5, resetsAt: now.addingTimeInterval(-1))
        let live = RateLimitWindow(name: "secondary", windowMinutes: nil, usedPercent: 5, resetsAt: now.addingTimeInterval(60))
        #expect(AgentRateLimits(agent: "Codex", observedAt: now, windows: [open, reset, live]).current(at: now) == [live])
        #expect(AgentRateLimits(agent: "Codex", observedAt: now.addingTimeInterval(3600), windows: [live])
            .current(at: now).isEmpty)
        // A reset time at or before the observation cannot describe it.
        let before = RateLimitWindow(name: "primary", windowMinutes: 300, usedPercent: 5, resetsAt: now.addingTimeInterval(60))
        #expect(AgentRateLimits(agent: "Codex", observedAt: now.addingTimeInterval(120), windows: [before])
            .current(at: now.addingTimeInterval(30)).isEmpty)
    }
}
