import Foundation
import SQLite3
import ContextOSUsage

/// A single "optimized a query" event.
public struct UsageEvent: Sendable, Equatable {
    public var timestamp: Double
    public var project: String
    public var query: String
    public var selectedTokens: Int
    public var fullTokens: Int
    public var contextScore: Int
    public var fileCount: Int
    /// Required pieces the answer left out and said so ("불완전"); zero for a
    /// complete answer. Nil for events recorded before this was counted.
    public var omitted: Int?

    public init(
        timestamp: Double = Date().timeIntervalSince1970,
        project: String,
        query: String,
        selectedTokens: Int,
        fullTokens: Int,
        contextScore: Int,
        fileCount: Int,
        omitted: Int? = nil
    ) {
        self.timestamp = timestamp
        self.project = project
        self.query = query
        self.selectedTokens = selectedTokens
        self.fullTokens = fullTokens
        self.contextScore = contextScore
        self.fileCount = fileCount
        self.omitted = omitted
    }

    public var savedTokens: Int { max(0, fullTokens - selectedTokens) }
}

/// Aggregated usage stats.
public struct UsageSummary: Sendable {
    public var queryCount: Int
    public var totalSaved: Int
    public var avgSelectedTokens: Int
    public var avgContextScore: Int
    public var perProject: [(project: String, saved: Int, count: Int)]

    public init(
        queryCount: Int, totalSaved: Int, avgSelectedTokens: Int,
        avgContextScore: Int, perProject: [(project: String, saved: Int, count: Int)]
    ) {
        self.queryCount = queryCount
        self.totalSaved = totalSaved
        self.avgSelectedTokens = avgSelectedTokens
        self.avgContextScore = avgContextScore
        self.perProject = perProject
    }
}

/// What one session spent inside one working directory.
///
/// A single transcript can span several directories — the user `cd`s, or resumes
/// a session somewhere else — so usage is bucketed per project rather than
/// pinned to whichever directory the session happened to end in.
public struct SessionProjectUsage: Sendable, Codable, Equatable {
    public var tokens: Int
    /// Wall-clock span of the work done here, used to attribute commits.
    public var start: Double
    public var end: Double
    /// Tokens bucketed by local `yyyy-MM-dd`.
    public var days: [String: Int]

    public init(tokens: Int = 0, start: Double = .greatestFiniteMagnitude,
                end: Double = 0, days: [String: Int] = [:]) {
        self.tokens = tokens
        self.start = start
        self.end = end
        self.days = days
    }

    // Short keys: this is serialized once per session file and never read by a
    // human, so the JSON stays small.
    enum CodingKeys: String, CodingKey {
        case tokens = "t", start = "s", end = "e", days = "d"
    }
}

/// One parsed AI session transcript, cached so it is only read once per change.
///
/// The transcripts are large and append-only; re-parsing every one on each
/// dashboard refresh (and again on every app launch) is the single most
/// expensive thing the app does. `mtime` + `size` identify a parse result.
public struct CodexSessionAccounting: Codable, Sendable {
    public var version = 1
    public var session = ""
    public var inherited = false
    public var usesRequests = false
    public var legacyCounter: Int?
    public var requests: [String: Request] = [:]
    public struct Request: Codable, Sendable {
        public var tokens: Int
        public var timestamp: Double
        public var project: String
    }
}

public struct ClaudeSessionAccounting: Codable, Sendable {
    public var version = 1
    public var messages: [String: Message] = [:]
    public struct Message: Codable, Sendable {
        public var tokens: Int
        public var timestamp: Double?
        public var project: String
    }
}

private struct CachedSessionAccounting: Codable {
    var mtime: Double
    var size: Int
    var fileIdentity: UInt64?
    var accounting: CodexSessionAccounting?
    var claude: ClaudeSessionAccounting?
    // Optional so earlier saved states still decode.
    var skipping: Bool?
    var issues: [CollectionIssue]?
    var tally: UsageFormatHealth?
}

public struct SessionCacheRow: Sendable {
    public var path: String
    public var agent: String
    public var mtime: Double
    /// Bytes consumed so far — the offset just past the last **complete** line.
    /// Transcripts are append-only, so the next refresh resumes from here and
    /// only parses what was appended. A partial trailing line is left unread
    /// until the writer finishes it.
    public var size: Int
    /// File identity prevents an atomically replaced, larger log from being
    /// mistaken for appended bytes of the previous transcript.
    public var fileIdentity: UInt64?
    /// Parser state carried across incremental reads. Codex reports a
    /// *cumulative* total per event, so resuming needs the previous value to
    /// turn the next one back into a delta. Unused (0) for Claude, whose usage
    /// figures are already per-message.
    public var cursor: Double
    /// The last working directory seen, so a line that omits `cwd` still lands
    /// in the right bucket. Not itself a usage figure.
    public var lastProject: String
    /// Usage keyed by working directory.
    public var projects: [String: SessionProjectUsage]
    public var codexAccounting: CodexSessionAccounting?
    public var claudeAccounting: ClaudeSessionAccounting?
    /// `size` stops inside an over-long line; the next read skips to its end.
    public var skippingLongLine = false
    /// Why this parse is incomplete, e.g. a skipped over-long usage record.
    public var issues: Set<CollectionIssue> = []
    /// Usage lines recognized / failed in the bytes parsed since this count
    /// began. Rows saved before it existed start from zero bytes, so they can
    /// never raise a format warning on their own.
    public var formatTally = UsageFormatHealth()

    public init(path: String, agent: String, mtime: Double, size: Int,
                cursor: Double = 0, lastProject: String = "",
                projects: [String: SessionProjectUsage] = [:]) {
        self.path = path
        self.agent = agent
        self.mtime = mtime
        self.size = size
        self.cursor = cursor
        self.lastProject = lastProject
        self.projects = projects
    }

    /// Working directories tracked per transcript. A real session touches a
    /// handful; the cap only bounds a forged log that invents a cwd per line.
    static let maximumProjects = 5_000

    public var tokens: Int { projects.values.reduce(0) { Int(UsageNumbers.add(Int64($0), Int64($1.tokens))) } }

    /// Fold `tokens` spent at `timestamp` in `project` into the row.
    mutating func add(tokens: Int, at timestamp: Double?, project: String) {
        guard tokens > 0, !project.isEmpty else { return }
        // Updated in place. Reading the bucket out and storing it back left two
        // owners of its `days` table, so every call copied that table, and the
        // fold calls this once per message of every transcript.
        func fold(_ bucket: inout SessionProjectUsage) {
            bucket.tokens = Int(UsageNumbers.add(Int64(bucket.tokens), Int64(tokens)))
            if let timestamp {
                bucket.start = min(bucket.start, timestamp)
                bucket.end = max(bucket.end, timestamp)
                let day = TimeKeys.localDay(timestamp)
                bucket.days[day] = Int(UsageNumbers.add(Int64(bucket.days[day] ?? 0), Int64(tokens)))
            }
        }
        // Totals already counted stay exact; only a new directory past the cap is refused.
        if projects[project] == nil && projects.count >= Self.maximumProjects {
            issues.insert(.recordLimit)
            return
        }
        fold(&projects[project, default: SessionProjectUsage()])
    }
}

/// Local, cross-project analytics DB. Short-lived: open, use, discard.
///
/// Kept entirely separate from the per-project index so analytics survive
/// re-indexing and span every project on the machine. Also holds the parse
/// caches for AI session transcripts and Git history — derived data that is
/// expensive to rebuild and safe to throw away, so it lives here rather than in
/// a second database.
public final class UsageStore {

    private var db: OpaquePointer?
    /// Longest query text kept per usage row.
    static let maximumQueryCharacters = 200
    /// Largest token count one event is stored with or adds to a total (the
    /// `MIN` in the sums below, for rows written before the limit): two rows
    /// near `Int64.max` made `SUM` fail and the dashboard show nothing.
    static let maximumEventTokens = 1_000_000_000_000
    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `~/Library/Application Support/ContextOS/usage.sqlite`.
    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent("ContextOS", isDirectory: true)
            .appendingPathComponent("usage.sqlite")
    }

    public init(path: String, busyTimeoutMilliseconds: Int32 = 5000) throws {
        let databasePath = path == ":memory:" ? path : try PrivateUsageDatabase.prepare(path: path)
        guard sqlite3_open_v2(databasePath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(db))
            sqlite3_close(db)
            db = nil
            throw IndexStoreError.open(message)
        }
        // Every session's MCP server (plus the per-prompt hook, plus the menu-bar
        // app reading) writes/reads this one shared DB — wait for the lock rather
        // than failing instantly when they overlap. A best-effort writer passes
        // a shorter wait so it can give up instead of holding its caller.
        if path != ":memory:" {
            try exec("PRAGMA busy_timeout=\(busyTimeoutMilliseconds);")
            try exec("PRAGMA journal_mode=WAL;")
        }
        try exec("""
        CREATE TABLE IF NOT EXISTS usage (
            id         INTEGER PRIMARY KEY,
            ts         REAL NOT NULL,
            project    TEXT NOT NULL,
            query      TEXT NOT NULL,
            selected   INTEGER NOT NULL,
            full       INTEGER NOT NULL,
            score      INTEGER NOT NULL,
            files      INTEGER NOT NULL
        );
        """)
        // Day-bucketed queries scan by timestamp; without this every refresh is
        // a full table scan that grows for as long as the user keeps the app.
        try exec("CREATE INDEX IF NOT EXISTS usage_ts ON usage(ts);")
        try exec("""
        CREATE TABLE IF NOT EXISTS session_cache (
            path        TEXT PRIMARY KEY,
            agent       TEXT NOT NULL,
            mtime       REAL NOT NULL,
            size        INTEGER NOT NULL,
            cursor      REAL NOT NULL,
            lastProject TEXT NOT NULL,
            projects    TEXT NOT NULL
        );
        """)
        try exec("CREATE TABLE IF NOT EXISTS session_accounting_cache (path TEXT PRIMARY KEY, state TEXT NOT NULL);")
        try exec("CREATE TRIGGER IF NOT EXISTS session_cache_accounting_delete AFTER DELETE ON session_cache BEGIN DELETE FROM session_accounting_cache WHERE path = OLD.path; END;")
        // One row per project/day/kind. Debt is only measurable against itself
        // over time, and nothing else records history, so it accumulates here.
        try exec("""
        CREATE TABLE IF NOT EXISTS debt_snapshot (
            project TEXT NOT NULL,
            day     TEXT NOT NULL,
            kind    TEXT NOT NULL,
            count   INTEGER NOT NULL,
            PRIMARY KEY (project, day, kind)
        );
        """)
        // How often agents really call each tool and whether read_optimized got
        // its receipt back. One counter row per local day/project/tool, never a
        // row per call, so it grows with days and projects only; see
        // `recordToolCall` for the retention.
        try exec("""
        CREATE TABLE IF NOT EXISTS tool_calls_daily (
            day             TEXT NOT NULL,
            project         TEXT NOT NULL,
            tool            TEXT NOT NULL,
            calls           INTEGER NOT NULL DEFAULT 0,
            receipt_sent    INTEGER NOT NULL DEFAULT 0,
            receipt_matched INTEGER NOT NULL DEFAULT 0,
            bodies_elided   INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (day, project, tool)
        );
        """)
        // Which agent called and when it last did, per local day. Kept apart
        // from the project/tool counters so their key does not change.
        try exec("""
        CREATE TABLE IF NOT EXISTS client_calls_daily (
            day     TEXT NOT NULL,
            client  TEXT NOT NULL,
            calls   INTEGER NOT NULL DEFAULT 0,
            last_ts REAL NOT NULL DEFAULT 0,
            PRIMARY KEY (day, client)
        );
        """)
        // Columns added after release. Older writers leave them at zero.
        try addColumnIfMissing(table: "tool_calls_daily", column: "incomplete", definition: "INTEGER NOT NULL DEFAULT 0")
        // Nullable: rows from before it existed stay unknown, not "complete".
        try addColumnIfMissing(table: "usage", column: "omitted", definition: "INTEGER")
    }

    /// Another process can add the same column between the check and the
    /// change; its duplicate-column error means the column is there.
    private func addColumnIfMissing(table: String, column: String, definition: String) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else {
            throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db)))
        }
        var present = false
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = sqlite3_column_text(stmt, 1), String(cString: name) == column { present = true }
        }
        sqlite3_finalize(stmt)
        guard !present else { return }
        do { try exec("ALTER TABLE \(table) ADD COLUMN \(column) \(definition);") }
        catch IndexStoreError.step(let message) where message.contains("duplicate column") { return }
    }

    deinit { sqlite3_close(db) }

    /// Posted (cross-process) right after an optimization is recorded, so a
    /// monitor like the menu-bar app can react in real time instead of polling.
    public static let optimizedNotification = Notification.Name("com.contextos.optimized")

    /// Posted (cross-process) when the MCP server handles a real **tool call** —
    /// a lightweight "an agent is working right now" heartbeat that keeps the
    /// mascot alive even for agents whose session logs we can't read.
    ///
    /// Deliberately not fired for every request: an idle MCP connection still
    /// exchanges `ping`, `initialize` and `tools/list`, so heart-beating on those
    /// made the mascot eat whenever a session was merely open. See
    /// `isAgentActivity`.
    public static let activityNotification = Notification.Name("com.contextos.activity")

    /// Whether a JSON-RPC method means the agent is actively working, rather than
    /// protocol housekeeping (handshake, capability listing, keepalive ping). Only
    /// a tool call is real work; the rest happens on an idle connection and must
    /// not wake the mascot.
    public static func isAgentActivity(method: String) -> Bool {
        method == "tools/call"
    }

    /// Posted the instant a turn *starts* (the UserPromptSubmit hook) and *ends*
    /// (the Stop hook), so the mascot can react in real time — eating the moment
    /// the user hits enter and stopping the moment the agent finishes.
    public static let turnStartNotification = Notification.Name("com.contextos.turnStart")
    public static let turnStopNotification = Notification.Name("com.contextos.turnStop")

    /// Convenience: open the default DB, record one event, close.
    public static func record(_ event: UsageEvent) {
        guard let store = try? UsageStore(path: defaultURL().path) else { return }
        guard (try? store.record(event)) != nil else { return }
        DistributedNotificationCenter.default().postNotificationName(
            optimizedNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }

    public func record(_ event: UsageEvent) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
        INSERT INTO usage (ts, project, query, selected, full, score, files, omitted)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """, -1, &stmt, nil) == SQLITE_OK else {
            throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, event.timestamp)
        bindText(stmt, 2, event.project)
        // Mask first, then cut, so a secret straddling the limit is never half kept.
        let storedQuery = SensitiveFilePolicy.redactingReferences(in: SecretMasker.masked(event.query))
        bindText(stmt, 3, String(storedQuery.prefix(Self.maximumQueryCharacters)))
        sqlite3_bind_int64(stmt, 4, Int64(min(max(0, event.selectedTokens), Self.maximumEventTokens)))
        sqlite3_bind_int64(stmt, 5, Int64(min(max(0, event.fullTokens), Self.maximumEventTokens)))
        sqlite3_bind_int64(stmt, 6, Int64(event.contextScore))
        sqlite3_bind_int64(stmt, 7, Int64(event.fileCount))
        if let omitted = event.omitted { sqlite3_bind_int64(stmt, 8, Int64(max(0, omitted))) }
        else { sqlite3_bind_null(stmt, 8) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw IndexStoreError.step(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Tokens saved since local midnight.
    public func todaySaved() -> Int {
        let startOfDay = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        return scalar("SELECT COALESCE(SUM(MIN(MAX(full - selected, 0), 1000000000000)), 0) FROM usage WHERE ts >= \(startOfDay);")
    }

    /// What the menu bar shows — the event count, all-time savings, and savings
    /// since `startOfDay` — in a single pass over the table, rather than the four
    /// full-table aggregates plus a GROUP BY that `summary()` runs.
    public func savingsTotals(since startOfDay: Double) -> (queryCount: Int, totalSaved: Int, todaySaved: Int) {
        (try? checkedSavingsTotals(since: startOfDay)) ?? (0, 0, 0)
    }

    /// UI callers must distinguish a failed read from a real zero aggregate.
    public func checkedSavingsTotals(since startOfDay: Double) throws -> (queryCount: Int, totalSaved: Int, todaySaved: Int) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
        SELECT COUNT(*),
               COALESCE(SUM(MIN(MAX(full - selected, 0), 1000000000000)), 0),
               COALESCE(SUM(CASE WHEN ts >= ? THEN MIN(MAX(full - selected, 0), 1000000000000) ELSE 0 END), 0)
        FROM usage;
        """, -1, &stmt, nil) == SQLITE_OK else { throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, startOfDay)
        guard try checkedRow(stmt) else { throw IndexStoreError.step("Missing savings aggregate") }
        return (Int(sqlite3_column_int64(stmt, 0)),
                Int(sqlite3_column_int64(stmt, 1)),
                Int(sqlite3_column_int64(stmt, 2)))
    }

    /// Tokens saved per local day (`yyyy-MM-dd`) since `since` — the
    /// dashboard's trend line. Days with nothing saved are absent.
    public func savingsByDay(since: Double) -> [String: Int] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
        SELECT date(ts, 'unixepoch', 'localtime') AS day, COALESCE(SUM(MIN(MAX(full - selected, 0), 1000000000000)), 0)
        FROM usage WHERE ts >= ? GROUP BY day;
        """, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, since)
        var out: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            out[columnText(stmt, 0)] = Int(sqlite3_column_int64(stmt, 1))
        }
        return out
    }

    public func summary() -> UsageSummary {
        let count = scalar("SELECT COUNT(*) FROM usage;")
        let totalSaved = scalar("SELECT COALESCE(SUM(MIN(MAX(full - selected, 0), 1000000000000)), 0) FROM usage;")
        let avgSelected = scalar("SELECT COALESCE(CAST(AVG(selected) AS INTEGER), 0) FROM usage;")
        let avgScore = scalar("SELECT COALESCE(CAST(AVG(score) AS INTEGER), 0) FROM usage;")

        var perProject: [(String, Int, Int)] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, """
        SELECT project, COALESCE(SUM(MIN(MAX(full - selected, 0), 1000000000000)), 0) AS saved, COUNT(*) AS n
        FROM usage GROUP BY project ORDER BY saved DESC LIMIT 10;
        """, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let project = columnText(stmt, 0)
                perProject.append((project, Int(sqlite3_column_int64(stmt, 1)), Int(sqlite3_column_int64(stmt, 2))))
            }
        }
        sqlite3_finalize(stmt)

        return UsageSummary(
            queryCount: count, totalSaved: totalSaved,
            avgSelectedTokens: avgSelected, avgContextScore: avgScore,
            perProject: perProject
        )
    }

    /// Most recent events, newest first.
    public func recentEvents(limit: Int = 8) -> [UsageEvent] {
        (try? checkedRecentEvents(limit: limit)) ?? []
    }

    /// The most recent events of one project, newest first, however many
    /// other projects were asked about since.
    public func recentEvents(project: String, limit: Int) -> [UsageEvent] {
        (try? checkedRecentEvents(limit: limit, project: project)) ?? []
    }

    public func checkedRecentEvents(limit: Int = 8, project: String? = nil) throws -> [UsageEvent] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
        SELECT ts, project, query, selected, full, score, files, omitted
        FROM usage \(project == nil ? "" : "WHERE project = ? ")ORDER BY ts DESC LIMIT \(limit);
        """, -1, &stmt, nil) == SQLITE_OK else { throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        if let project { bindText(stmt, 1, project) }
        var events: [UsageEvent] = []
        while try checkedRow(stmt) {
            events.append(UsageEvent(
                timestamp: sqlite3_column_double(stmt, 0),
                project: columnText(stmt, 1),
                query: columnText(stmt, 2),
                selectedTokens: Int(sqlite3_column_int64(stmt, 3)),
                fullTokens: Int(sqlite3_column_int64(stmt, 4)),
                contextScore: Int(sqlite3_column_int64(stmt, 5)),
                fileCount: Int(sqlite3_column_int64(stmt, 6)),
                omitted: sqlite3_column_type(stmt, 7) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 7))
            ))
        }
        return events
    }

    // MARK: - Session transcript cache

    /// Every cached transcript parse, keyed by file path.
    public func sessionCache() -> [String: SessionCacheRow] {
        (try? checkedSessionCache()) ?? [:]
    }

    public func checkedSessionCache() throws -> [String: SessionCacheRow] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
        SELECT c.path, c.agent, c.mtime, c.size, c.cursor, c.lastProject, c.projects, a.state
        FROM session_cache c LEFT JOIN session_accounting_cache a ON a.path = c.path;
        """, -1, &stmt, nil) == SQLITE_OK else { throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        var out: [String: SessionCacheRow] = [:]
        while try checkedRow(stmt) {
            let path = columnText(stmt, 0)
            out[path] = SessionCacheRow(
                path: path,
                agent: columnText(stmt, 1),
                mtime: sqlite3_column_double(stmt, 2),
                size: Int(sqlite3_column_int64(stmt, 3)),
                cursor: sqlite3_column_double(stmt, 4),
                lastProject: columnText(stmt, 5),
                projects: Self.decodeProjects(columnText(stmt, 6)))
            if let raw = sqlite3_column_text(stmt, 7),
               let cached = try? JSONDecoder().decode(CachedSessionAccounting.self, from: Data(String(cString: raw).utf8)),
               cached.mtime == out[path]?.mtime, cached.size == out[path]?.size {
                out[path]?.codexAccounting = cached.accounting
                out[path]?.claudeAccounting = cached.claude
                out[path]?.fileIdentity = cached.fileIdentity
                out[path]?.skippingLongLine = cached.skipping ?? false
                out[path]?.issues = Set(cached.issues ?? [])
                out[path]?.formatTally = cached.tally ?? UsageFormatHealth()
            }
        }
        return out
    }

    /// Both aggregates and recent events belong to the same committed snapshot.
    public func withReadSnapshot<T>(_ read: () throws -> T) throws -> T {
        try exec("BEGIN;")
        do {
            let value = try read()
            try exec("COMMIT;")
            return value
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func checkedRow(_ stmt: OpaquePointer?) throws -> Bool {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw IndexStoreError.step(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Insert or refresh cached parses. Wrapped in one transaction — a session
    /// refresh can touch hundreds of rows and SQLite would otherwise fsync each.
    public func upsertSessionCache(_ rows: [SessionCacheRow]) throws {
        guard !rows.isEmpty else { return }
        try exec("BEGIN IMMEDIATE;")
        do {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, """
            INSERT INTO session_cache (path, agent, mtime, size, cursor, lastProject, projects)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET
                agent=excluded.agent, mtime=excluded.mtime, size=excluded.size,
                cursor=excluded.cursor, lastProject=excluded.lastProject,
                projects=excluded.projects;
            """, -1, &stmt, nil) == SQLITE_OK else {
                throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            var accountingStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "INSERT INTO session_accounting_cache(path, state) VALUES (?, ?) ON CONFLICT(path) DO UPDATE SET state=excluded.state;", -1, &accountingStmt, nil) == SQLITE_OK else {
                throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(accountingStmt) }
            for row in rows {
                sqlite3_reset(stmt)
                bindText(stmt, 1, row.path)
                bindText(stmt, 2, row.agent)
                sqlite3_bind_double(stmt, 3, row.mtime)
                sqlite3_bind_int64(stmt, 4, Int64(row.size))
                sqlite3_bind_double(stmt, 5, row.cursor)
                bindText(stmt, 6, row.lastProject)
                bindText(stmt, 7, Self.encodeProjects(row.projects))
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw IndexStoreError.step(String(cString: sqlite3_errmsg(db)))
                }
                do {
                    let data = try JSONEncoder().encode(CachedSessionAccounting(mtime: row.mtime, size: row.size,
                        fileIdentity: row.fileIdentity, accounting: row.codexAccounting, claude: row.claudeAccounting,
                        skipping: row.skippingLongLine ? true : nil,
                        issues: row.issues.isEmpty ? nil : CollectionIssue.allCases.filter(row.issues.contains),
                        tally: row.formatTally == UsageFormatHealth() ? nil : row.formatTally))
                    sqlite3_reset(accountingStmt)
                    bindText(accountingStmt, 1, row.path)
                    bindText(accountingStmt, 2, String(decoding: data, as: UTF8.self))
                    guard sqlite3_step(accountingStmt) == SQLITE_DONE else { throw IndexStoreError.step(String(cString: sqlite3_errmsg(db))) }
                }
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    /// Drop cache rows for transcripts that no longer exist on disk, so the
    /// table can't grow forever as sessions are deleted or rotated away.
    public func pruneSessionCache(keeping live: Set<String>) {
        deleteSessionCache(paths: sessionCachePaths().subtracting(live))
    }

    /// Every cached transcript's path — all a prune needs, without decoding the
    /// per-project JSON of rows that are about to be thrown away.
    public func sessionCachePaths() -> Set<String> {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT path FROM session_cache;", -1, &stmt, nil) == SQLITE_OK
        else { return [] }
        defer { sqlite3_finalize(stmt) }
        var paths: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            paths.insert(columnText(stmt, 0))
        }
        return paths
    }

    /// Remove the cached parses of these transcripts.
    public func deleteSessionCache<S: Sequence>(paths: S) where S.Element == String {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM session_cache WHERE path = ?;",
                                 -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for path in paths {
            sqlite3_reset(stmt)
            bindText(stmt, 1, path)
            _ = sqlite3_step(stmt)
        }
    }

    /// A session's per-project usage is small (a handful of directories over a
    /// handful of days), so JSON in one column beats a second table and a join.
    static func encodeProjects(_ projects: [String: SessionProjectUsage]) -> String {
        guard !projects.isEmpty,
              let data = try? JSONEncoder().encode(projects),
              let text = String(data: data, encoding: .utf8)
        else { return "{}" }
        return text
    }

    static func decodeProjects(_ text: String) -> [String: SessionProjectUsage] {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONDecoder().decode([String: SessionProjectUsage].self, from: data)
        else { return [:] }
        return obj
    }

    // MARK: - Code debt history

    /// Record today's debt counts. Re-running the same day overwrites, so the
    /// snapshot is "where the project ended up on that day".
    public func recordDebtSnapshot(project: String, day: String, counts: [String: Int]) throws {
        guard !counts.isEmpty else { return }
        try exec("BEGIN IMMEDIATE;")
        do {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, """
            INSERT INTO debt_snapshot (project, day, kind, count) VALUES (?, ?, ?, ?)
            ON CONFLICT(project, day, kind) DO UPDATE SET count = excluded.count;
            """, -1, &stmt, nil) == SQLITE_OK else {
                throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            for (kind, count) in counts {
                sqlite3_reset(stmt)
                bindText(stmt, 1, project)
                bindText(stmt, 2, day)
                bindText(stmt, 3, kind)
                sqlite3_bind_int64(stmt, 4, Int64(count))
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw IndexStoreError.step(String(cString: sqlite3_errmsg(db)))
                }
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    /// Counts from the oldest snapshot within `days` before `since`, for a
    /// baseline to compare today against. Empty when nothing was recorded yet.
    public func oldestDebtSnapshot(project: String, since day: String, days: Int) -> [String: Int] {
        var stmt: OpaquePointer?
        // Day keys are zero-padded, so lexical ordering is chronological.
        guard sqlite3_prepare_v2(db, """
        SELECT kind, count FROM debt_snapshot
        WHERE project = ? AND day < ?
          AND day >= date(?, '-' || ? || ' days')
          AND day = (SELECT MIN(day) FROM debt_snapshot
                     WHERE project = ? AND day < ?
                       AND day >= date(?, '-' || ? || ' days'));
        """, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in [project, day, day].enumerated() { bindText(stmt, Int32(index + 1), value) }
        sqlite3_bind_int64(stmt, 4, Int64(days))
        bindText(stmt, 5, project)
        bindText(stmt, 6, day)
        bindText(stmt, 7, day)
        sqlite3_bind_int64(stmt, 8, Int64(days))

        var out: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            out[columnText(stmt, 0)] = Int(sqlite3_column_int64(stmt, 1))
        }
        return out
    }

    /// A kind's daily counts for a project, oldest first — the raw trend series.
    public func debtTrend(project: String, kind: String, days: Int = 30) -> [(day: String, count: Int)] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
        SELECT day, count FROM debt_snapshot
        WHERE project = ? AND kind = ? AND day >= date('now', 'localtime', '-' || ? || ' days')
        ORDER BY day;
        """, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, project)
        bindText(stmt, 2, kind)
        sqlite3_bind_int64(stmt, 3, Int64(days))

        var out: [(String, Int)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((columnText(stmt, 0),
                        Int(sqlite3_column_int64(stmt, 1))))
        }
        return out
    }

    // MARK: - Tool call counters

    /// Days of counters kept, today included. Older days are dropped on write.
    public static let toolCallRetentionDays = 365

    /// Best-effort: open the default DB, count one call, close. Never throws,
    /// and gives up after a short wait on a busy database instead of the usual
    /// five seconds, because it runs right after a tool reply and inside the
    /// per-prompt hook. A lost count is cheaper than a delayed agent.
    public static func recordToolCall(_ call: ToolCallCount, maxWaitMilliseconds: Int32 = 200,
                                      storePath: String = UsageStore.defaultURL().path) {
        guard let store = try? UsageStore(path: storePath, busyTimeoutMilliseconds: maxWaitMilliseconds) else { return }
        try? store.recordToolCall(call)
    }

    /// Add one call to its local day's counter row.
    public func recordToolCall(_ call: ToolCallCount, at timestamp: Double = Date().timeIntervalSince1970) throws {
        let day = TimeKeys.localDay(timestamp)
        try exec("BEGIN IMMEDIATE;")
        do {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, """
            INSERT INTO tool_calls_daily (day, project, tool, calls, receipt_sent, receipt_matched, bodies_elided, incomplete)
            VALUES (?, ?, ?, 1, ?, ?, ?, ?)
            ON CONFLICT(day, project, tool) DO UPDATE SET
                calls = calls + 1,
                receipt_sent = receipt_sent + excluded.receipt_sent,
                receipt_matched = receipt_matched + excluded.receipt_matched,
                bodies_elided = bodies_elided + excluded.bodies_elided,
                incomplete = incomplete + excluded.incomplete;
            """, -1, &stmt, nil) == SQLITE_OK else {
                throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, day)
            bindText(stmt, 2, call.project)
            bindText(stmt, 3, call.tool)
            sqlite3_bind_int64(stmt, 4, call.receiptSent ? 1 : 0)
            sqlite3_bind_int64(stmt, 5, call.receiptMatched ? 1 : 0)
            sqlite3_bind_int64(stmt, 6, Int64(max(0, call.bodiesElided)))
            sqlite3_bind_int64(stmt, 7, call.incomplete ? 1 : 0)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw IndexStoreError.step(String(cString: sqlite3_errmsg(db)))
            }
            if let client = call.client, call.tool != ToolCallCount.promptHook {
                var clientStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, """
                INSERT INTO client_calls_daily (day, client, calls, last_ts) VALUES (?, ?, 1, ?)
                ON CONFLICT(day, client) DO UPDATE SET
                    calls = calls + 1, last_ts = MAX(last_ts, excluded.last_ts);
                """, -1, &clientStmt, nil) == SQLITE_OK else {
                    throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(clientStmt) }
                bindText(clientStmt, 1, day)
                bindText(clientStmt, 2, client)
                sqlite3_bind_double(clientStmt, 3, timestamp)
                guard sqlite3_step(clientStmt) == SQLITE_DONE else {
                    throw IndexStoreError.step(String(cString: sqlite3_errmsg(db)))
                }
            }
            // Day keys are zero-padded, so lexical ordering is chronological and
            // this is a primary-key range delete that normally removes nothing.
            var prune: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM tool_calls_daily WHERE day <= date(?, '-' || ? || ' days');",
                                     -1, &prune, nil) == SQLITE_OK else {
                throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(prune) }
            bindText(prune, 1, day)
            sqlite3_bind_int64(prune, 2, Int64(Self.toolCallRetentionDays))
            guard sqlite3_step(prune) == SQLITE_DONE else {
                throw IndexStoreError.step(String(cString: sqlite3_errmsg(db)))
            }
            var pruneClients: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM client_calls_daily WHERE day <= date(?, '-' || ? || ' days');",
                                     -1, &pruneClients, nil) == SQLITE_OK else {
                throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(pruneClients) }
            bindText(pruneClients, 1, day)
            sqlite3_bind_int64(pruneClients, 2, Int64(Self.toolCallRetentionDays))
            guard sqlite3_step(pruneClients) == SQLITE_DONE else {
                throw IndexStoreError.step(String(cString: sqlite3_errmsg(db)))
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    /// Counters per tool, summed over every project, for local days on or after
    /// `day` (`yyyy-MM-dd`). A tool that was never called is absent.
    public func toolCallTotals(since day: String) throws -> [String: ToolCallTotals] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
        SELECT tool, SUM(calls), SUM(receipt_sent), SUM(receipt_matched), SUM(bodies_elided), SUM(incomplete)
        FROM tool_calls_daily WHERE day >= ? GROUP BY tool;
        """, -1, &stmt, nil) == SQLITE_OK else { throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, day)
        var out: [String: ToolCallTotals] = [:]
        while try checkedRow(stmt) {
            out[columnText(stmt, 0)] = ToolCallTotals(
                calls: Int(sqlite3_column_int64(stmt, 1)),
                receiptSent: Int(sqlite3_column_int64(stmt, 2)),
                receiptMatched: Int(sqlite3_column_int64(stmt, 3)),
                bodiesElided: Int(sqlite3_column_int64(stmt, 4)),
                incomplete: Int(sqlite3_column_int64(stmt, 5)))
        }
        return out
    }

    /// Every counter row on or after `day`, for views that group by day or
    /// project themselves. Rows are per day, project and tool, never per call.
    public func toolCallRows(since day: String) throws -> [ToolCallDayRow] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
        SELECT day, project, tool, calls, receipt_sent, receipt_matched, bodies_elided, incomplete
        FROM tool_calls_daily WHERE day >= ? ORDER BY day;
        """, -1, &stmt, nil) == SQLITE_OK else { throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, day)
        var rows: [ToolCallDayRow] = []
        while try checkedRow(stmt) {
            rows.append(ToolCallDayRow(
                day: columnText(stmt, 0),
                project: columnText(stmt, 1),
                tool: columnText(stmt, 2),
                totals: ToolCallTotals(calls: Int(sqlite3_column_int64(stmt, 3)),
                                       receiptSent: Int(sqlite3_column_int64(stmt, 4)),
                                       receiptMatched: Int(sqlite3_column_int64(stmt, 5)),
                                       bodiesElided: Int(sqlite3_column_int64(stmt, 6)),
                                       incomplete: Int(sqlite3_column_int64(stmt, 7)))))
        }
        return rows
    }

    /// Per-agent call counts and last call times on or after `day`.
    public func clientCallRows(since day: String) throws -> [ClientCallRow] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
        SELECT day, client, calls, last_ts FROM client_calls_daily WHERE day >= ? ORDER BY day;
        """, -1, &stmt, nil) == SQLITE_OK else { throw IndexStoreError.prepare(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, day)
        var rows: [ClientCallRow] = []
        while try checkedRow(stmt) {
            rows.append(ClientCallRow(day: columnText(stmt, 0),
                                      client: columnText(stmt, 1),
                                      calls: Int(sqlite3_column_int64(stmt, 2)),
                                      lastCall: sqlite3_column_double(stmt, 3)))
        }
        return rows
    }

    // MARK: - Helpers

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw IndexStoreError.step(message)
        }
    }

    private func scalar(_ sql: String) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, Self.SQLITE_TRANSIENT)
    }

    /// A NULL column (a tampered or half-written database) reads as "" instead
    /// of trapping inside `String(cString:)`.
    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cString)
    }
}
