import Foundation
import ContextOSUsage

/// The transcript parse cache: every session log's parse, kept in memory for the
/// life of the process and written through to `UsageStore` so the next launch
/// starts warm.
///
/// The table is only ever this process's own derived data, so there is no point
/// reading it back on every refresh: that meant opening the database and
/// JSON-decoding every row twice per pass (once to use it, once more to prune
/// it). It is read once, and the database is only opened again when a row has
/// actually changed.
final class TranscriptCache: @unchecked Sendable {

    static let shared = TranscriptCache(storePath: UsageStore.defaultURL().path)

    private let storePath: String
    /// Nil until the first pass loads the persisted table.
    private var rows: [String: SessionCacheRow]?
    /// The snapshot `rows` fold into. A pass that finds every transcript
    /// unchanged returns it instead of folding every message again.
    /// Its days are local ones, so another time zone needs another fold.
    private var folded: (snapshot: AgentUsageSnapshot, agents: Set<String>, zone: String)?
    /// One pass at a time: two overlapping refreshes would parse the same bytes
    /// twice and race to write the same rows.
    private let lock = NSLock()

    init(storePath: String) {
        self.storePath = storePath
    }

    /// Forget derived in-memory data when log collection is disabled. Existing
    /// on-disk records and original agent transcripts are deliberately retained.
    func reset() {
        lock.lock(); defer { lock.unlock() }
        rows = nil
        folded = nil
    }

    /// The working directory a transcript last recorded, if parsed. Returns nil
    /// rather than waiting while a pass holds the lock — the caller is the UI.
    func lastProject(forPath path: String) -> String? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        guard let project = rows?[path]?.lastProject, !project.isEmpty else { return nil }
        return project
    }

    /// Bring every transcript's parse up to date and fold them into a snapshot.
    func snapshot(of files: [(url: URL, agent: String)]) -> AgentUsageSnapshot {
        lock.lock()
        defer { lock.unlock() }
        guard AgentLogCollectionPolicy.isEnabled else {
            rows = nil
            folded = nil
            return AgentUsageSnapshot()
        }

        var store: UsageStore?
        func openStore() -> UsageStore? {
            if store == nil { store = try? UsageStore(path: storePath) }
            return store
        }

        let cache = rows ?? openStore()?.sessionCache() ?? [:]
        var fresh: [String: SessionCacheRow] = [:]
        var changed: [SessionCacheRow] = []
        var live: Set<String> = []
        // Every listed transcript handed back its previous row untouched.
        var allReused = rows != nil
        for file in files {
            let path = file.url.path
            live.insert(path)
            let cached = cache[path]
            guard let (row, reused) = AgentSessionReader.refreshedRow(for: file.url, agent: file.agent, cached: cached)
            else { allReused = false; continue }
            fresh[path] = row
            if !reused { allReused = false }

            // Write back whenever the file's identity moved — its mtime as well
            // as its size. A transcript that is touched without growing gets
            // re-parsed in full, and when only a size change counted as news its
            // new mtime was never saved: the cache kept describing the old file,
            // so the same full parse ran again on every refresh. Sixteen touched
            // logs made that 266MB of JSON every 32 seconds — a whole core for
            // six seconds out of every thirty-two, for as long as the app ran.
            if cached?.size != row.size || cached?.mtime != row.mtime
                || cached?.fileIdentity != row.fileIdentity
                || cached?.codexAccounting?.version != row.codexAccounting?.version
                || cached?.claudeAccounting?.version != row.claudeAccounting?.version {
                changed.append(row)
            }
        }

        // Same rows as the previous pass (each reused row came from `rows`, and
        // as many as there were) and the same agents: the fold is the same.
        let agents = Set(files.map(\.agent)), zone = TimeZone.current.identifier
        if allReused, fresh.count == cache.count, let folded, folded.agents == agents, folded.zone == zone {
            return folded.snapshot
        }

        var snapshot = Self.summarize(fresh.values)
        snapshot.availableAgents.formUnion(agents)

        // Rows for transcripts that no longer exist are parse-cache entries,
        // not the authoritative original logs. Explicit cache pruning remains
        // separate from reading the saved calendar while collection is paused.
        let gone = cache.keys.filter { !live.contains($0) }
        if !changed.isEmpty || !gone.isEmpty, let db = openStore() {
            try? db.upsertSessionCache(changed)
            db.deleteSessionCache(paths: gone)
        }
        rows = fresh
        folded = (snapshot, agents, zone)
        return snapshot
    }

    /// Fold saved counters with the same de-duplication as a live refresh.
    /// Does not stat, open or enumerate any original transcript or project.
    static func summarize<S: Sequence>(_ rows: S) -> AgentUsageSnapshot where S.Element == SessionCacheRow {
        let ordered = rows.sorted(by: { $0.path < $1.path })
        var snapshot = AgentUsageSnapshot()
        snapshot.availableAgents = Set(ordered.map(\.agent))
        let modernSessions = Set(ordered.compactMap { row in
            row.codexAccounting?.usesRequests == true ? row.codexAccounting?.session : nil
        })
        // A legacy (cumulative-counter) Codex session copied into several
        // rollouts counts once: the copy with the most tokens, which a prefix
        // copy cannot exceed. The seven-day view merges the same copies.
        var legacy: [String: [SessionCacheRow]] = [:]
        for row in ordered {
            guard let accounting = row.codexAccounting, !accounting.usesRequests, !accounting.session.isEmpty
            else { continue }
            legacy[accounting.session, default: []].append(row)
        }
        var countedLegacy = Set<String>()
        for copies in legacy.values {
            var kept: [SessionCacheRow] = []
            for row in copies.sorted(by: { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.path < $1.path })
            where kept.allSatisfy({ restarted(row, $0) }) { kept.append(row) }
            countedLegacy.formUnion(kept.map(\.path))
        }
        var seenRequests = Set<String>()
        var claudeMessages: [String: ClaudeSessionAccounting.Message] = [:]
        for row in ordered {
            if !row.issues.isEmpty { snapshot.issues[row.agent, default: []].formUnion(row.issues) }
            snapshot.formatHealth[row.agent, default: UsageFormatHealth()].add(row.formatTally)
            for (id, message) in row.claudeAccounting?.messages ?? [:] {
                if let old = claudeMessages[id], old.tokens >= message.tokens { continue }
                claudeMessages[id] = message
            }
        }
        var seenClaudeMessages = Set<String>()
        for row in ordered {
            var projects = row.projects
            if let accounting = row.claudeAccounting {
                var canonical = row
                canonical.projects = [:]
                for id in accounting.messages.keys where seenClaudeMessages.insert(id).inserted {
                    if let message = claudeMessages[id] {
                        canonical.add(tokens: message.tokens, at: message.timestamp, project: message.project)
                    }
                }
                projects = canonical.projects
            }
            if let accounting = row.codexAccounting {
                if accounting.usesRequests {
                    var canonical = row
                    canonical.projects = [:]
                    for (id, request) in accounting.requests where seenRequests.insert(id).inserted {
                        canonical.add(tokens: request.tokens, at: request.timestamp, project: request.project)
                    }
                    projects = canonical.projects
                } else if !accounting.session.isEmpty && modernSessions.contains(accounting.session) {
                    continue // a copied legacy stream cannot repeat modern requests
                } else if !accounting.session.isEmpty && !countedLegacy.contains(row.path) {
                    continue
                }
            }

            // One transcript can span several directories, so each is folded in
            // separately rather than the whole session landing on one project.
            for (project, usage) in projects where usage.tokens > 0 {
                snapshot.totalTokens = Self.add(snapshot.totalTokens, usage.tokens)
                snapshot.byAgent[row.agent] = Self.add(snapshot.byAgent[row.agent] ?? 0, usage.tokens)
                snapshot.byProjectAgent[project, default: [:]][row.agent] = Self.add(snapshot.byProjectAgent[project]?[row.agent] ?? 0, usage.tokens)
                for (day, tokens) in usage.days {
                    snapshot.byDay[day] = Self.add(snapshot.byDay[day] ?? 0, tokens)
                    snapshot.byAgentDay[row.agent, default: [:]][day] = Self.add(snapshot.byAgentDay[row.agent]?[day] ?? 0, tokens)
                }
                snapshot.sessions.append(AgentSession(
                    agent: row.agent, project: project,
                    start: usage.start == .greatestFiniteMagnitude ? usage.end : usage.start,
                    end: usage.end, tokens: usage.tokens))
            }
        }

        return snapshot
    }

    /// Whether two rollouts of one session hold different work rather than the
    /// same: one begins after the other ended, and counted less than the other
    /// had already reached, so its counter started again from zero.
    private static func restarted(_ a: SessionCacheRow, _ b: SessionCacheRow) -> Bool {
        func span(_ row: SessionCacheRow) -> (start: Double, end: Double)? {
            guard let start = row.projects.values.map(\.start).min(), let end = row.projects.values.map(\.end).max(),
                  start <= end else { return nil }
            return (start, end)
        }
        guard let first = span(a), let second = span(b) else { return false }
        let (earlier, later) = first.start <= second.start ? (a, b) : (b, a)
        guard max(first.start, second.start) > min(first.end, second.end) else { return false }
        return later.tokens < earlier.codexAccounting?.legacyCounter ?? 0
    }

    private static func add(_ a: Int, _ b: Int) -> Int {
        Int(UsageNumbers.add(Int64(a), Int64(b)))
    }
}
