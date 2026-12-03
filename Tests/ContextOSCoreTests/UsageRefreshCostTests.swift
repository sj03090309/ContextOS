import Foundation
import Darwin
import Testing
@testable import ContextOSCore

/// The usage refresh was made cheaper without changing what it reports. Each
/// shortcut is compared here with the slower form it replaced.
@Suite("Usage refresh cost")
struct UsageRefreshCostTests {

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-refresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - One lstat per transcript

    @Test("lstat reports what attributesOfItem reports, modification date bit for bit")
    func fileStatusMatchesFoundation() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("t.jsonl")
        try Data("{}\n".utf8).write(to: file)
        var checked = 0
        // Fixed edge values first, then values spread over the whole range.
        var nanos: [Int] = [0, 1, 2, 3, 10, 123_456_789, 500_000_000, 999_999_998, 999_999_999]
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<3000 { nanos.append(Int.random(in: 0..<1_000_000_000, using: &generator)) }
        for (index, nano) in nanos.enumerated() {
            let seconds = 1_600_000_000 + index * 7_919
            var times = [timespec(tv_sec: seconds, tv_nsec: nano), timespec(tv_sec: seconds, tv_nsec: nano)]
            #expect(utimensat(AT_FDCWD, file.path, &times, 0) == 0)
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let status = try #require(FileStatus(path: file.path))
            let expected = try #require(attributes[.modificationDate] as? Date)
            #expect(status.modified.timeIntervalSince1970.bitPattern == expected.timeIntervalSince1970.bitPattern,
                    "nanoseconds \(nano)")
            checked += 1
        }
        #expect(checked == nanos.count)

        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let status = try #require(FileStatus(path: file.path))
        #expect(status.isRegular)
        #expect(status.size == (attributes[.size] as? NSNumber)?.intValue)
        #expect(status.inode == (attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
        #expect(status.permissions == (attributes[.posixPermissions] as? NSNumber)?.intValue)

        // A final symbolic link is reported as itself, never followed.
        let link = dir.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let linked = try #require(FileStatus(path: link.path))
        #expect(!linked.isRegular)
        #expect((try FileManager.default.attributesOfItem(atPath: link.path))[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(FileStatus(path: dir.appendingPathComponent("missing").path) == nil)
    }

    // MARK: - Day placement without a calendar call per metric

    @Test("day buckets agree with Calendar.startOfDay wherever the week view looks")
    func weekDayBucketsMatchCalendar() throws {
        // Zones with daylight saving, one whose change happens at midnight,
        // one far from UTC and one with a half-hour offset.
        let zones = ["Asia/Seoul", "America/New_York", "America/Santiago", "America/Havana",
                     "Asia/Beirut", "Pacific/Chatham", "Australia/Lord_Howe", "UTC"]
        // "Now" values around 2026 and 2027 transitions and ordinary days.
        let nows: [TimeInterval] = [1_772_000_000, 1_775_000_000, 1_780_000_000, 1_790_000_000, 1_796_000_000,
                                    1_802_000_000, 1_806_000_000, 1_810_000_000, 1_825_000_000]
        var compared = 0
        for name in zones {
            let zone = try #require(TimeZone(identifier: name))
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            for nowValue in nows {
                let now = Date(timeIntervalSince1970: nowValue)
                let today = calendar.startOfDay(for: now)
                let start = try #require(calendar.date(byAdding: .day, value: -6, to: today))
                let buckets = ConcurrentUsageReader.WeekDayBuckets(calendar: calendar, start: start, today: today)
                var step: TimeInterval = start.timeIntervalSince1970 - 3 * 86_400
                let end: TimeInterval = today.timeIntervalSince1970 + 3 * 86_400
                while step < end {
                    // Every 17 minutes plus the exact edges of each day start.
                    for offset: TimeInterval in [0, -0.001, 0.001] {
                        let date = Date(timeIntervalSince1970: step + offset)
                        let reference: Date = calendar.startOfDay(for: date)
                        if let day = buckets.startOfDay(for: date) {
                            #expect(day == reference, "\(name) \(date)")
                        } else {
                            #expect(!(reference >= start && reference <= today), "\(name) \(date)")
                            #expect(reference != today)
                        }
                        compared += 1
                    }
                    step += 1_020
                }
                for boundary in buckets.starts {
                    for offset: TimeInterval in [-0.000_001, 0, 0.000_001] {
                        let date = boundary.addingTimeInterval(offset)
                        if let day = buckets.startOfDay(for: date) { #expect(day == calendar.startOfDay(for: date)) }
                        compared += 1
                    }
                }
            }
        }
        #expect(compared > 100_000)
    }

    // MARK: - The fold is reused only when nothing changed

    private func claudeLine(id: String, input: Int, day: String = "2026-07-01") -> String {
        "{\"type\":\"assistant\",\"timestamp\":\"\(day)T10:00:00.000Z\",\"cwd\":\"/tmp/proj\",\"message\":"
            + "{\"id\":\"\(id)\",\"usage\":{\"input_tokens\":\(input),\"cache_read_input_tokens\":0,"
            + "\"cache_creation_input_tokens\":0,\"output_tokens\":10}}}\n"
    }

    /// Everything a snapshot reports, in a stable order.
    private func dump(_ snapshot: AgentUsageSnapshot) -> String {
        let sessions: [String] = snapshot.sessions.map { "\($0.agent)|\($0.project)|\($0.start)|\($0.end)|\($0.tokens)" }.sorted()
        let projects: [String] = snapshot.byProjectAgent.map { "\($0.key):\($0.value.sorted { $0.key < $1.key })" }.sorted()
        let agentDays: [String] = snapshot.byAgentDay.map { "\($0.key):\($0.value.sorted { $0.key < $1.key })" }.sorted()
        let issues: [String] = snapshot.issues.map { "\($0.key):\($0.value.map { "\($0)" }.sorted())" }.sorted()
        return "\(snapshot.totalTokens) \(snapshot.byAgent.sorted { $0.key < $1.key }) \(snapshot.availableAgents.sorted()) "
            + "\(snapshot.byDay.sorted { $0.key < $1.key }) \(projects) \(agentDays) \(sessions) \(issues)"
    }

    @Test("a reused fold equals a fresh one through unchanged, grown, unreadable and removed transcripts")
    func reusedFoldMatchesFreshFold() throws {
        let dir = try tempDir()
        defer {
            for name in ["b.jsonl"] { chmod(dir.appendingPathComponent(name).path, 0o644) }
            try? FileManager.default.removeItem(at: dir)
        }
        let a = dir.appendingPathComponent("a.jsonl")
        let b = dir.appendingPathComponent("b.jsonl")
        let copy = dir.appendingPathComponent("copy.jsonl")
        let rollout = dir.appendingPathComponent("rollout-x.jsonl")
        try (claudeLine(id: "m1", input: 100) + claudeLine(id: "m2", input: 50, day: "2026-07-02")).write(to: a, atomically: true, encoding: .utf8)
        try claudeLine(id: "m3", input: 200).write(to: b, atomically: true, encoding: .utf8)
        // A resumed session copies earlier messages; the fold de-duplicates them.
        try (claudeLine(id: "m1", input: 100) + claudeLine(id: "m4", input: 30)).write(to: copy, atomically: true, encoding: .utf8)
        try Data().write(to: rollout)
        let db = dir.appendingPathComponent("usage.sqlite").path
        let cache = TranscriptCache(storePath: db)
        var files: [(url: URL, agent: String)] = [(a, "Claude Code"), (b, "Claude Code"), (copy, "Claude Code"), (rollout, "Codex")]

        func expectSameAsFresh(_ label: String) {
            let reused = dump(cache.snapshot(of: files))
            let fresh = dump(TranscriptCache(storePath: dir.appendingPathComponent("fresh-\(UUID().uuidString).sqlite").path).snapshot(of: files))
            #expect(reused == fresh, "\(label)")
        }

        expectSameAsFresh("first pass")
        expectSameAsFresh("unchanged")
        expectSameAsFresh("unchanged again")

        let handle = try FileHandle(forWritingTo: a)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(claudeLine(id: "m5", input: 70).utf8))
        try handle.close()
        expectSameAsFresh("grown")
        expectSameAsFresh("unchanged after growing")

        // Unreadable: the row drops out, and must not come back from a reused fold.
        #expect(chmod(b.path, 0o000) == 0)
        expectSameAsFresh("unreadable")
        expectSameAsFresh("still unreadable")
        #expect(chmod(b.path, 0o644) == 0)
        expectSameAsFresh("readable again")

        // The only Codex file becomes unreadable and then goes away: the agent
        // list changes while every remaining row is reused.
        #expect(chmod(rollout.path, 0o000) == 0)
        expectSameAsFresh("codex file unreadable")
        #expect(cache.snapshot(of: files).availableAgents.contains("Codex"))
        files.removeAll { $0.agent == "Codex" }
        try FileManager.default.removeItem(at: rollout)
        expectSameAsFresh("codex file removed")
        #expect(!cache.snapshot(of: files).availableAgents.contains("Codex"))

        // A transcript removed from the listing.
        files.removeAll { $0.url == copy }
        expectSameAsFresh("transcript removed")
        expectSameAsFresh("unchanged after removal")
        #expect(cache.snapshot(of: files).totalTokens == (100 + 10) + (50 + 10) + (70 + 10) + (200 + 10))
    }
}
