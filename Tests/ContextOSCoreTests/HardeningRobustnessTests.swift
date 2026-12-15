import Foundation
import SQLite3
import Testing
@testable import ContextOSCore

/// Damaged or hostile local data must degrade to "nothing here", never trap.
/// XCTest/Testing cannot catch a trap, so each test simply calls the code that
/// used to crash and checks it returns.
@Suite("Hardening: damaged data and bounded reads")
struct HardeningRobustnessTests {

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("contextos-hardening-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func claudeLine(id: String? = nil, input: Int, cwd: String = "/tmp/proj") -> String {
        let idPart = id.map { "\"id\":\"\($0)\"," } ?? ""
        return """
        {"type":"assistant","timestamp":"2026-07-01T10:00:00.000Z","cwd":"\(cwd)","message":{\(idPart)"usage":\
        {"input_tokens":\(input),"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":0}}}
        """
    }

    private func codexRequest(_ id: String, tokens: Int) -> String {
        """
        {"timestamp":"2026-07-01T10:00:00.000Z","type":"token_usage_record","payload":{"thread_id":"t1",\
        "response_id":"\(id)","usage":{"total_tokens":\(tokens)}}}
        """
    }

    // MARK: - 1. NULL columns and negative cached offsets

    @Test("a usage.sqlite with NULL text columns reads as empty strings")
    func nullColumns() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("usage.sqlite").path

        // The same tables without NOT NULL, as a tampered file could have.
        var raw: OpaquePointer?
        #expect(sqlite3_open(path, &raw) == SQLITE_OK)
        let statements = [
            "CREATE TABLE usage (id INTEGER PRIMARY KEY, ts REAL, project TEXT, query TEXT, selected INTEGER, full INTEGER, score INTEGER, files INTEGER, omitted INTEGER);",
            "INSERT INTO usage (ts, project, query, selected, full, score, files) VALUES (1800000000, NULL, NULL, 1, 2, 3, 4);",
            "CREATE TABLE session_cache (path TEXT, agent TEXT, mtime REAL, size INTEGER, cursor REAL, lastProject TEXT, projects TEXT);",
            "INSERT INTO session_cache (path, agent, mtime, size, cursor) VALUES (NULL, NULL, 1, 1, 0);",
            "CREATE TABLE debt_snapshot (project TEXT, day TEXT, kind TEXT, count INTEGER);",
            "INSERT INTO debt_snapshot VALUES ('p', '2026-07-01', NULL, 3);",
            "CREATE TABLE tool_calls_daily (day TEXT, project TEXT, tool TEXT, calls INTEGER DEFAULT 0, receipt_sent INTEGER DEFAULT 0, receipt_matched INTEGER DEFAULT 0, bodies_elided INTEGER DEFAULT 0);",
            "INSERT INTO tool_calls_daily (day, project, tool) VALUES ('2026-07-01', NULL, NULL);",
            "CREATE TABLE client_calls_daily (day TEXT, client TEXT, calls INTEGER DEFAULT 0, last_ts REAL DEFAULT 0);",
            "INSERT INTO client_calls_daily (day, client) VALUES ('2026-07-01', NULL);"
        ]
        for statement in statements { #expect(sqlite3_exec(raw, statement, nil, nil, nil) == SQLITE_OK) }
        sqlite3_close(raw)

        let store = try UsageStore(path: path)
        let events = try store.checkedRecentEvents(limit: 5)
        #expect(events.count == 1 && events[0].project == "" && events[0].query == "")
        #expect(store.summary().perProject.first?.project == "")
        #expect(store.savingsByDay(since: 0).count == 1)
        #expect(try store.checkedSessionCache()[""]?.agent == "")
        #expect(store.sessionCachePaths() == [""])
        #expect(store.oldestDebtSnapshot(project: "p", since: "2026-07-02", days: 30).count <= 1)
        #expect(store.debtTrend(project: "p", kind: "x").isEmpty)
        #expect(try store.toolCallTotals(since: "2026-01-01").count == 1)
        #expect(try store.toolCallRows(since: "2026-01-01").first?.project == "")
        #expect(try store.clientCallRows(since: "2026-01-01").first?.client == "")
    }

    @Test("a cached negative size is discarded and the transcript is read again from the start")
    func negativeCachedSize() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s.jsonl")
        try [claudeLine(id: "a", input: 100), claudeLine(id: "b", input: 20), ""]
            .joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)

        var cached = try #require(AgentSessionReader.row(for: url, agent: "Claude Code", cached: nil))
        #expect(cached.tokens == 120)
        let realSize = cached.size
        cached.size = -4096   // damaged cache row

        let row = try #require(AgentSessionReader.row(for: url, agent: "Claude Code", cached: cached))
        #expect(row.tokens == 120)          // not doubled, not lost
        #expect(row.size == realSize)
    }

    @Test("a negative start offset reads nothing instead of trapping")
    func negativeOffset() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("f.jsonl")
        try "one\ntwo\n".write(to: url, atomically: true, encoding: .utf8)
        var lines = 0
        #expect(LineReader.forEachLine(of: url, from: -1) { _ in lines += 1 } == nil)
        var skipping = false
        #expect(LineReader.boundedLines(of: url, from: -1, maximumLineBytes: 100, maximumReadBytes: 100,
                                        skippingOversizedLine: &skipping, onSkipped: {}) { _ in lines += 1 } == nil)
        #expect(lines == 0)
    }

    // MARK: - 2. Per-transcript caps

    @Test("Claude: past the cap new message ids are refused, counted ones stay exact")
    func claudeKeyCap() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s.jsonl")
        let body = (1...5).map { claudeLine(id: "m\($0)", input: 10 * $0) }.joined(separator: "\n") + "\n"
        try body.write(to: url, atomically: true, encoding: .utf8)

        let row = try #require(AgentSessionReader.row(for: url, agent: "Claude Code", cached: nil, maximumKeys: 3))
        #expect(row.claudeAccounting?.messages.count == 3)
        #expect(row.tokens == 10 + 20 + 30)
        #expect(row.issues.contains(.recordLimit))

        // A larger figure for an id that is already tracked is still taken.
        let again = dir.appendingPathComponent("t.jsonl")
        try (["m1", "m2", "m3", "m4", "m1"].enumerated().map { claudeLine(id: $1, input: $0 == 4 ? 99 : 10) }
            .joined(separator: "\n") + "\n").write(to: again, atomically: true, encoding: .utf8)
        let second = try #require(AgentSessionReader.row(for: again, agent: "Claude Code", cached: nil, maximumKeys: 3))
        #expect(second.tokens == 99 + 10 + 10)
    }

    @Test("Codex: past the cap new request ids are refused, counted ones stay")
    func codexKeyCap() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("c.jsonl")
        let meta = #"{"timestamp":"2026-07-01T10:00:00.000Z","type":"session_meta","payload":{"id":"t1","cwd":"/tmp/proj"}}"#
        let body = ([meta] + (1...4).map { codexRequest("r\($0)", tokens: 100) } + [codexRequest("r1", tokens: 100)])
            .joined(separator: "\n") + "\n"
        try body.write(to: url, atomically: true, encoding: .utf8)

        let row = try #require(AgentSessionReader.row(for: url, agent: "Codex", cached: nil, maximumKeys: 2))
        #expect(row.codexAccounting?.requests.count == 2)
        #expect(row.tokens == 200)
        #expect(row.issues.contains(.recordLimit))
    }

    @Test("a row tracks a bounded number of working directories")
    func projectCap() {
        var row = SessionCacheRow(path: "/x", agent: "Claude Code", mtime: 0, size: 0)
        for index in 0..<(SessionCacheRow.maximumProjects + 50) {
            row.add(tokens: 1, at: nil, project: "/p/\(index)")
        }
        #expect(row.projects.count == SessionCacheRow.maximumProjects)
        #expect(row.issues.contains(.recordLimit))
        row.add(tokens: 5, at: nil, project: "/p/0")   // an existing one still counts
        #expect(row.projects["/p/0"]?.tokens == 6)
        #expect(row.tokens == SessionCacheRow.maximumProjects + 5)
    }

    // MARK: - 3. Bounded reads

    @Test("BoundedFile reads a regular file and refuses links, FIFOs, directories and oversize files")
    func boundedFile() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ok.txt")
        try "hello".write(to: file, atomically: true, encoding: .utf8)
        #expect(BoundedFile.text(atPath: file.path, maximumBytes: 100) == "hello")
        #expect(BoundedFile.text(atPath: file.path, maximumBytes: 4) == nil)
        #expect(BoundedFile.isUsable(atPath: file.path, maximumBytes: 5))
        #expect(!BoundedFile.isUsable(atPath: file.path, maximumBytes: 4))

        let link = dir.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(BoundedFile.data(atPath: link.path, maximumBytes: 100) == nil)
        #expect(!BoundedFile.isUsable(atPath: link.path, maximumBytes: 100))

        let fifo = dir.appendingPathComponent("pipe")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        #expect(BoundedFile.data(atPath: fifo.path, maximumBytes: 100) == nil)   // returns, does not block

        #expect(BoundedFile.data(atPath: dir.path, maximumBytes: 100) == nil)
        #expect(BoundedFile.data(atPath: dir.appendingPathComponent("missing").path, maximumBytes: 100) == nil)
    }

    @Test("Package.swift that is a link or too large gives no manifest")
    func manifestBounded() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.swift")
        try "let package = Package(targets: [.target(name: \"A\", path: \"Lib\")])".write(to: real, atomically: true, encoding: .utf8)
        let manifest = dir.appendingPathComponent("Package.swift")
        try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: real)
        #expect(CodeDebtReader.testableRoots(root: dir) == nil)

        try FileManager.default.removeItem(at: manifest)
        try Data(count: BoundedFile.maximumConfigBytes + 1).write(to: manifest)
        #expect(CodeDebtReader.testableRoots(root: dir) == nil)

        try FileManager.default.removeItem(at: manifest)
        try "let package = Package(targets: [.target(name: \"A\", path: \"Lib\")])".write(to: manifest, atomically: true, encoding: .utf8)
        #expect(CodeDebtReader.testableRoots(root: dir) == ["Lib/"])
    }

    @Test("an oversized or linked .git/config is not read for the remote")
    func gitConfigBounded() throws {
        let config = "[remote \"origin\"]\n\turl = https://github.com/acme/app.git\n"

        let good = try tempDir()
        defer { try? FileManager.default.removeItem(at: good) }
        try FileManager.default.createDirectory(at: good.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try config.write(to: good.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        #expect(ProjectAITokenReader.canonicalProject(good.path).key == "git:github.com/acme/app")

        let big = try tempDir()
        defer { try? FileManager.default.removeItem(at: big) }
        try FileManager.default.createDirectory(at: big.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try (config + String(repeating: "#", count: BoundedFile.maximumConfigBytes))
            .write(to: big.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        #expect(!ProjectAITokenReader.canonicalProject(big.path).key.hasPrefix("git:"))

        let linked = try tempDir()
        defer { try? FileManager.default.removeItem(at: linked) }
        try FileManager.default.createDirectory(at: linked.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent(".git/config"),
                                                   withDestinationURL: good.appendingPathComponent(".git/config"))
        #expect(!ProjectAITokenReader.canonicalProject(linked.path).key.hasPrefix("git:"))
    }

    @Test("a linked or oversized logo counts as no logo")
    func logoBounded() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outside = dir.appendingPathComponent("outside.png")
        try Data([1, 2, 3]).write(to: outside)

        let project = dir.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("icon.png"), withDestinationURL: outside)
        #expect(ProjectLogo.find(in: project) == nil)

        let big = project.appendingPathComponent("logo.png")
        try Data(count: ProjectLogo.maximumBytes + 1).write(to: big)
        #expect(ProjectLogo.find(in: project) == nil)
        #expect(ProjectLogo.imageData(at: big) == nil)

        // A usable lower-ranked file is still found past the refused ones.
        try Data([1, 2, 3]).write(to: project.appendingPathComponent("favicon.ico"))
        #expect(ProjectLogo.find(in: project)?.lastPathComponent == "favicon.ico")
        #expect(ProjectLogo.imageData(at: project.appendingPathComponent("favicon.ico")) == Data([1, 2, 3]))
    }

    // MARK: - 5. Stored strings

    @Test("a stored query is cut to 200 characters after masking")
    func queryLength() throws {
        let store = try UsageStore(path: ":memory:")
        try store.record(UsageEvent(project: "/p", query: String(repeating: "가", count: 1_000),
                                    selectedTokens: 1, fullTokens: 2, contextScore: 3, fileCount: 4))
        try store.record(UsageEvent(timestamp: 1, project: "/p", query: "short",
                                    selectedTokens: 1, fullTokens: 2, contextScore: 3, fileCount: 4))
        let events = store.recentEvents(limit: 5)
        #expect(events.map(\.query.count).sorted() == [5, 200])
    }

    @Test("remote keys drop embedded credentials and stay the same without them")
    func remoteCredentials() {
        let normalize = ProjectAITokenReader.normalizeRemote
        // No credentials: unchanged from before.
        #expect(normalize("git@github.com:Acme/App.git") == "github.com/acme/app")
        #expect(normalize("https://github.com/Acme/App.git") == "github.com/acme/app")
        #expect(normalize("ssh://git@github.com/acme/app") == "github.com/acme/app")
        #expect(normalize("git://example.com/acme/app/") == "example.com/acme/app")
        // Credentials removed, so the same repo keeps one key and no secret is stored.
        #expect(normalize("https://user:ghp_secret@github.com/acme/app.git") == "github.com/acme/app")
        #expect(normalize("https://ghp_onlytoken@github.com/acme/app") == "github.com/acme/app")
        #expect(normalize("ssh://deploy:hunter2@host.example:2222/acme/app") == "host.example/2222/acme/app")
        #expect(!normalize("https://user:ghp_secret@github.com/acme/app").contains("secret"))
    }
}
