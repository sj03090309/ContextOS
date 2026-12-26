import Foundation
import CryptoKit
import ContextOSUsage

/// Metadata-only accounting. Decodable deliberately has no text, prompt,
/// arguments, output, or credential fields. Raw JSONL bytes stay transient.
/// App presence is supplied separately by AppKit and never affects accounting.
public final class ConcurrentUsageReader: @unchecked Sendable {
    // Counters are read into `UsageCounters` and judged by `UsageRecordRules`,
    // the same rule `AgentSessionReader` applies to the all-time totals.
    private typealias Counter = UsageCounters
    private struct Block: Decodable { var type: String?; var id: String?; var tool_use_id: String? }
    private struct Message: Decodable {
        var id: String?; var model: String?; var usage: Counter?; var stop_reason: String?
        var blocks: [Block] = []; var hasContent = false
        enum CodingKeys: String, CodingKey { case id, model, usage, stop_reason, content }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(String.self, forKey: .id)
            model = try c.decodeIfPresent(String.self, forKey: .model)
            usage = try c.decodeIfPresent(Counter.self, forKey: .usage)
            stop_reason = try c.decodeIfPresent(String.self, forKey: .stop_reason)
            hasContent = c.contains(.content)
            // A string content is deliberately never decoded.
            blocks = (try? c.decode([Block].self, forKey: .content)) ?? []
        }
    }
    private struct Info: Decodable { var total_token_usage: Counter? }
    /// `rate_limits` of a Codex `token_count` event. A shape this version does
    /// not know yields no windows; it never makes the line unreadable.
    private struct RateLimits: Decodable {
        struct Window: Decodable {
            var used_percent: Double?; var window_minutes: Int?
            var resets_at: Double?; var resets_in_seconds: Double?
        }
        private enum Keys: String, CodingKey { case primary, secondary }
        var windows: [(name: String, window: Window)] = []
        init(from decoder: Decoder) throws {
            guard let c = try? decoder.container(keyedBy: Keys.self) else { return }
            for key in [Keys.primary, .secondary] {
                if let window = try? c.decodeIfPresent(Window.self, forKey: key) { windows.append((key.stringValue, window)) }
            }
        }
    }
    private enum Source: Decodable {
        case named(String), subagent, unknown
        private enum Keys: String, CodingKey { case subagent }
        init(from decoder: Decoder) throws {
            if let name = try? decoder.singleValueContainer().decode(String.self), name.utf8.count <= 64 { self = .named(name) }
            else if let c = try? decoder.container(keyedBy: Keys.self), c.contains(.subagent) { self = .subagent }
            else { self = .unknown }
        }
    }
    private struct Payload: Decodable {
        var type: String?; var id: String?; var cwd: String?; var model: String?; var turn_id: String?
        var role: String?; var phase: String?; var call_id: String?
        var forked_from_id: String?; var info: Info?
        var source: Source?; var originator: String?
        var thread_id: String?; var response_id: String?; var usage: Counter?
        var rate_limits: RateLimits?
    }
    private struct Envelope: Decodable {
        var type: String?; var timestamp: String?; var sessionId: String?; var uuid: String?
        var cwd: String?; var isMeta: Bool?; var isSidechain: Bool?
        var message: Message?; var payload: Payload?
        /// Top-level usage, read as a fallback exactly as the all-time reader does.
        var usage: Counter?
    }
    private struct Metric {
        var date: Date; var tokens: Int64; var model: String; var project: String; var cumulative: Int64? = nil; var sequence = 0
        var response = false
    }
    /// Where a legacy cumulative counter stood at the last record taken out of
    /// `Row.metrics`, and the tokens counted up to there.
    private struct Baseline {
        var date: Date; var sequence: Int; var counter: Int64; var total: Int64
        func covers(_ metric: Metric) -> Bool {
            metric.date < date || (metric.date == date && metric.sequence <= sequence)
        }
        static func later(_ left: Baseline?, _ right: Baseline?) -> Baseline? {
            guard let left, let right else { return left ?? right }
            if left.date != right.date { return left.date < right.date ? right : left }
            return left.total < right.total ? right : left
        }
    }
    private struct Row {
        var inode: UInt64 = 0; var offset = 0; var size = 0; var mtime = Date.distantPast
        var session = ""; var model = "모델 미상"; var project = "프로젝트 미상"
        var previous: Int64 = 0; var metrics: [String: Metric] = [:]
        /// Cumulative counter events seen, whether or not still in `metrics`.
        var counters = 0
        /// Messages and requests no longer in `metrics` (older than the week,
        /// or dropped at the limit): enough to keep the session total and to
        /// recognize a repeated record, without a place in any day.
        var older: [UInt64: Int64] = [:]
        /// Their tokens once `older` itself is full.
        var olderExtra: Int64 = 0
        /// The same for a legacy cumulative counter: what it had reached.
        var baseline: Baseline?
        /// The newest record dropped at the limit rather than for its age.
        var droppedThrough: Date?
        /// Bytes just before `offset`, to tell an append from a rewrite.
        var mark: UInt64 = 0
        var lastEvent: Date?; var phase: WorkState = .unknown; var pending = Set<String>()
        var partial = false; var inherited = false
        var origin: ObservedSession.Origin = .unknown
        var skippingLongLine = false
        var needsMoreRead = false
        var runEvents = Set<ExplicitAIRunEvent>()
        var runIncomplete = false
        var hasResponseRecords = false
        var issues = Set<CollectionIssue>()
        var tally = UsageFormatHealth()
        var rateLimits: AgentRateLimits?
        mutating func mark(_ issue: CollectionIssue) { partial = true; issues.insert(issue) }
        var count: Int { metrics.count + runEvents.count }

        /// Take these metrics out of the day buckets, keeping their tokens.
        mutating func retire(_ keys: [String]) {
            var counters: [Metric] = []
            for key in keys {
                guard let metric = metrics.removeValue(forKey: key) else { continue }
                if metric.cumulative != nil { counters.append(metric); continue }
                let id = UsageRecordRules.stableHash(key)
                if let old = older[id] { older[id] = max(old, metric.tokens) }
                else if older.count < ConcurrentUsageReader.maximumOlder { older[id] = metric.tokens }
                else { olderExtra = UsageNumbers.add(olderExtra, metric.tokens) }
            }
            for metric in counters.sorted(by: { $0.date != $1.date ? $0.date < $1.date : $0.sequence < $1.sequence }) {
                guard let value = metric.cumulative, !(baseline?.covers(metric) ?? false) else { continue }
                let before = baseline?.counter ?? 0
                baseline = Baseline(date: metric.date, sequence: metric.sequence, counter: value,
                                    total: UsageNumbers.add(baseline?.total ?? 0, value < before ? value : value - before))
            }
        }
        mutating func retire(before cutoff: Date) {
            retire(metrics.compactMap { $0.value.date < cutoff ? $0.key : nil })
            runEvents = runEvents.filter { $0.date >= cutoff }
        }
        /// Drop the oldest records until `limit` are left.
        mutating func trim(to limit: Int) {
            let excess = count - limit
            guard excess > 0 else { return }
            let dates = (metrics.values.map(\.date) + runEvents.map(\.date)).sorted()
            drop(through: dates[excess - 1], atMost: excess)
        }
        mutating func drop(through date: Date, atMost excess: Int) {
            var left = excess
            let old = metrics.filter { $0.value.date <= date }
                .sorted { $0.value.date != $1.value.date ? $0.value.date < $1.value.date : $0.value.sequence < $1.value.sequence }
                .prefix(left)
            if let newest = old.last?.value.date {
                droppedThrough = max(droppedThrough ?? newest, newest)
                left -= old.count
                retire(old.map(\.key))
            }
            guard left > 0 else { return }
            let runs = runEvents.filter { $0.date <= date }.sorted { $0.date < $1.date }.prefix(left)
            if !runs.isEmpty { runEvents.subtract(runs); runIncomplete = true }
        }
        /// A usage-like line the shared rule rejected.
        mutating func fail(_ issue: CollectionIssue) { mark(issue); tally.failedLines += 1 }
    }
    private var rows: [String: Row] = [:]
    private struct MemoKey: Equatable {
        var revision: UInt64; var day: Date; var zone: String
        var live: Set<String>; var discovery: [CollectionState]
    }
    private var memo: (key: MemoKey, value: ConcurrentUsageSnapshot, phases: [String: WorkState])?
    private var revision: UInt64 = 0
    private var readBudget = 0
    /// Records before this were retired from every row.
    private var retiredBefore = Date.distantPast
    private static let maximumRowMetrics = 4096
    fileprivate static let maximumOlder = 8192
    private var deferredRead = false
    private let maximumFilesPerProvider: Int
    private let maximumMetrics: Int
    private let maximumLineBytes: Int
    private let maximumReadBytes: Int
    private let maximumEntries: Int
    private let lock = NSLock()
    public init(maximumFilesPerProvider: Int = 128, maximumMetrics: Int = 20_000,
                maximumLineBytes: Int = 2 * 1024 * 1024, maximumReadBytes: Int = 4 * 1024 * 1024,
                maximumEntries: Int = 100_000) {
        self.maximumFilesPerProvider = max(1, min(128, maximumFilesPerProvider))
        self.maximumMetrics = max(1, min(20_000, maximumMetrics))
        self.maximumLineBytes = max(16, min(2 * 1024 * 1024, maximumLineBytes))
        self.maximumReadBytes = max(self.maximumLineBytes + 16, min(4 * 1024 * 1024, maximumReadBytes))
        // Only stops a runaway tree: the file cap above applies to recent logs.
        self.maximumEntries = max(1, maximumEntries)
    }

    public func snapshot(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         now: Date = Date(), timeZone: TimeZone = .current) -> ConcurrentUsageSnapshot {
        lock.lock(); defer { lock.unlock() }
        guard AgentLogCollectionPolicy.isEnabled else {
            rows.removeAll(); memo = nil
            return ConcurrentUsageSnapshot(widget: .init(generatedAt: now, timeZoneID: timeZone.identifier,
                providers: ["Codex", "Claude Code"].map { .init(name: $0, state: .paused) }))
        }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -6, to: today)!
        var dayTotals: [Date: Int64] = [:], agentTotals: [String: Int64] = [:]
        var modelTotals: [UsageModelKey: Int64] = [:], projectTotals: [String: Int64] = [:]
        var week = WeekUsage()
        var providers: [UsageProvider] = [], sessions: [ObservedSession] = []
        let sources = [("Codex", ".codex/sessions", false), ("Claude Code", ".claude/projects", true)]
        let discoveries = sources.map { discover(root: home.appendingPathComponent($0.1), claude: $0.2, since: start) }
        var live = Set(discoveries.flatMap { $0.files.map(\.path) })
        rows = rows.filter { live.contains($0.key) }
        readBudget = maximumReadBytes
        // Days outside the displayed week only feed session totals, so their
        // records must not use up the limit. Two spare days let the time zone
        // change without reading again.
        let cutoff = calendar.date(byAdding: .day, value: -2, to: start)!
        if start < retiredBefore { rows.removeAll(); retiredBefore = .distantPast } // the clock went back
        if cutoff > retiredBefore {
            for path in rows.keys { rows[path]!.retire(before: cutoff) }
            retiredBefore = cutoff
        }
        var discoveryStates: [CollectionState] = []
        var decodedRows: [(String, [String: Row], CollectionState, Date?, Set<CollectionIssue>, Bool)] = []
        var readFailure = false
        var formatHealth: [String: UsageFormatHealth] = [:]
        var codexRateLimits: AgentRateLimits?
        for (index, source) in sources.enumerated() {
            let (agent, _, claude) = source
            let discovery = discoveries[index]
            var state = discovery.state
            var issues = discovery.issues
            var collecting = false
            discoveryStates.append(state)
            var latest: Date?
            var merged: [String: Row] = [:]
            for file in discovery.files {
                live.insert(file.path)
                deferredRead = false
                guard let row = read(file: file, claude: claude, now: now) else {
                    state = .partial
                    if deferredRead { collecting = true }
                    else { readFailure = true; issues.insert(.unreadable) }
                    continue
                }
                issues.formUnion(row.issues)
                let limited = row.droppedThrough.map { $0 >= start } ?? false
                if limited { issues.insert(.recordLimit) }
                formatHealth[agent, default: UsageFormatHealth()].add(row.tally)
                if !claude, let limits = row.rateLimits,
                   limits.observedAt > (codexRateLimits?.observedAt ?? .distantPast) { codexRateLimits = limits }
                if row.inherited && !row.hasResponseRecords { issues.insert(.inheritedHistory) }
                collecting = collecting || row.needsMoreRead
                if row.partial || (row.inherited && !row.hasResponseRecords) || row.needsMoreRead || limited { state = .partial }
                if let date = row.lastEvent { latest = max(latest ?? date, date) }
                guard !row.session.isEmpty else {
                    if row.partial { state = .partial }
                    continue
                }
                let identity = agent + ":" + row.session
                if var old = merged[identity] {
                    var combined = old.metrics
                    for (key, metric) in row.metrics {
                        if let previous = combined[key] {
                            // Cumulative values are reconstructed below. Prefer the
                            // copy with more preceding accounting events, not a
                            // larger file-local delta from a truncated copy.
                            if metric.cumulative != nil ? previous.sequence < metric.sequence : previous.tokens < metric.tokens { combined[key] = metric }
                        } else { combined[key] = metric }
                    }
                    // Both copies hold the same history, so the larger figure stands.
                    let combinedOlder = old.older.merging(row.older, uniquingKeysWith: max)
                    let combinedExtra = max(old.olderExtra, row.olderExtra)
                    let combinedDropped = [old.droppedThrough, row.droppedThrough].compactMap { $0 }.max()
                    let combinedBaseline = Baseline.later(old.baseline, row.baseline)
                    let combinedRuns = old.runEvents.union(row.runEvents)
                    let incompleteRuns = old.runIncomplete || row.runIncomplete
                    let combinedIssues = old.issues.union(row.issues)
                    let combinedPartial = old.partial || row.partial
                    let combinedNeedsMoreRead = old.needsMoreRead || row.needsMoreRead
                    let hasResponses = old.hasResponseRecords || row.hasResponseRecords
                    if (row.lastEvent ?? .distantPast) > (old.lastEvent ?? .distantPast) { old = row }
                    old.metrics = combined
                    old.older = combinedOlder; old.olderExtra = combinedExtra
                    old.droppedThrough = combinedDropped; old.baseline = combinedBaseline
                    old.runEvents = combinedRuns
                    old.runIncomplete = incompleteRuns
                    old.partial = combinedPartial
                    old.issues = combinedIssues
                    old.hasResponseRecords = hasResponses
                    old.needsMoreRead = combinedNeedsMoreRead
                    merged[identity] = old
                } else { merged[identity] = row }
            }
            decodedRows.append((agent, merged, state, latest, issues, collecting))
        }
        let key = MemoKey(revision: revision, day: today, zone: timeZone.identifier,
                          live: live, discovery: discoveryStates)
        if !readFailure, let memo, memo.key == key {
            var value = memo.value
            value.widget.generatedAt = now
            value.aiExecution = ExplicitAIRuns.summarize(decodedRows.filter { $0.0 == "Codex" }.flatMap { source in
                source.1.flatMap { identity, row in row.runEvents.map { ExplicitAIRunEvent(id: identity + ":" + $0.id, kind: $0.kind, date: $0.date) } }
            }, now: now, timeZone: timeZone, incomplete: memo.value.aiExecution.state == .partial,
                available: discoveries[0].state != .unavailable)
            value.sessions = value.sessions.map { session in
                var s = session
                s.state = Self.aged(memo.phases[s.id] ?? .unknown, last: s.lastEvent, now: now)
                return s
            }
            return value
        }
        let buckets = WeekDayBuckets(calendar: calendar, start: start, today: today)
        var phases: [String: WorkState] = [:]
        var runEvents: [ExplicitAIRunEvent] = []
        var runIncomplete = decodedRows.first?.2 == .partial
        for (agent, merged, initialState, latest, initialIssues, collecting) in decodedRows {
            var state = initialState
            var issues = initialIssues
            var hasAccounting = false
            var modelKeys: [String: UsageModelKey] = [:]
            // A record copied into several sessions counts once, as in the
            // all-time totals: a resumed Claude session repeats its parent's
            // messages under its own sessionId. The copy with the largest
            // total wins, credited to the session that was active earliest.
            var owners: [String: (identity: String, metric: Metric)] = [:]
            var olderOwners: [UInt64: (identity: String, tokens: Int64)] = [:]
            for (identity, row) in merged.sorted(by: {
                let l = $0.value.lastEvent ?? .distantPast, r = $1.value.lastEvent ?? .distantPast
                return l != r ? l < r : $0.key < $1.key
            }) {
                for (id, tokens) in row.older where tokens > olderOwners[id]?.tokens ?? -1 {
                    olderOwners[id] = (olderOwners[id]?.identity ?? identity, tokens)
                }
                for (key, metric) in row.metrics where metric.cumulative == nil && (metric.response || !row.hasResponseRecords) {
                    if let owner = owners[key] {
                        if metric.tokens > owner.metric.tokens { owners[key] = (owner.identity, metric) }
                    } else { owners[key] = (identity, metric) }
                }
            }
            // One copy can still hold a record another had to drop at the limit.
            if !olderOwners.isEmpty, merged.values.contains(where: { $0.droppedThrough != nil }) {
                for key in owners.keys { olderOwners[UsageRecordRules.stableHash(key)] = nil }
            }
            for (identity, row) in merged.sorted(by: { $0.key < $1.key }) {
                if agent == "Codex" {
                    runEvents += row.runEvents.map { .init(id: identity + ":" + $0.id, kind: $0.kind, date: $0.date) }
                    runIncomplete = runIncomplete || row.runIncomplete || row.partial || (row.inherited && !row.hasResponseRecords) || row.needsMoreRead
                }
                var total: Int64?, todayTotal: Int64?, previous: Int64 = 0
                // Reconstruct one canonical counter stream across copied/resumed files.
                // Claude messages choose the largest observed streamed total per message ID.
                // Modern request records are authoritative for local observed
                // usage. Their legacy cumulative echoes must not be added a
                // second time, nor may a paginated lifetime baseline be dated
                // as today's usage. Legacy-only transcripts keep their path.
                let accounting = row.hasResponseRecords ? row.metrics.filter { $0.value.response } : row.metrics
                let ordered = accounting.sorted(by: {
                    if $0.value.date != $1.value.date { return $0.value.date < $1.value.date }
                    if $0.value.sequence != $1.value.sequence { return $0.value.sequence < $1.value.sequence }
                    return $0.key < $1.key
                })
                for id in row.older.keys {
                    guard let owner = olderOwners[id], owner.identity == identity else { continue }
                    total = UsageNumbers.add(total ?? 0, owner.tokens)
                }
                if row.olderExtra > 0 { total = UsageNumbers.add(total ?? 0, row.olderExtra) }
                let baseline = row.hasResponseRecords ? nil : row.baseline
                if let baseline {
                    previous = baseline.counter
                    total = UsageNumbers.add(total ?? 0, baseline.total)
                }
                if total != nil { hasAccounting = true }
                var metricIndex = 0
                while metricIndex < ordered.count {
                    var metric = ordered[metricIndex].value
                    let metricKey = ordered[metricIndex].key
                    metricIndex += 1
                    if metric.cumulative == nil {
                        guard let owner = owners[metricKey], owner.identity == identity else { continue }
                        metric = owner.metric
                    } else if baseline?.covers(metric) == true { continue }
                    while metricIndex < ordered.count {
                        let next = ordered[metricIndex].value
                        guard next.date == metric.date, next.sequence == metric.sequence,
                              let nextCounter = next.cumulative, let counter = metric.cumulative else { break }
                        // Independent fragments do not establish order. Retain
                        // their observed high-water counter, not a guessed reset.
                        state = .partial
                        issues.insert(.ambiguousCounters)
                        if nextCounter > counter { metric = next }
                        metricIndex += 1
                    }
                    let tokens: Int64
                    if let cumulative = metric.cumulative {
                        tokens = cumulative < previous ? cumulative : cumulative - previous
                        previous = cumulative
                    } else { tokens = metric.tokens }
                    hasAccounting = true
                    total = UsageNumbers.add(total ?? 0, tokens)
                    // Outside the displayed days a metric only adds to `total`.
                    guard let day = buckets.startOfDay(for: metric.date) else { continue }
                    if day >= start && day <= today {
                        dayTotals[day] = UsageNumbers.add(dayTotals[day] ?? 0, tokens)
                        projectTotals[metric.project] = UsageNumbers.add(projectTotals[metric.project] ?? 0, tokens)
                        week.agentDays[day, default: [:]][agent] = UsageNumbers.add(week.agentDays[day]?[agent] ?? 0, tokens)
                        week.projects[metric.project, default: [:]][agent] = UsageNumbers.add(week.projects[metric.project]?[agent] ?? 0, tokens)
                        let modelKey: UsageModelKey
                        if let cached = modelKeys[metric.model] { modelKey = cached }
                        else {
                            modelKey = UsageModelKey(provider: agent, model: metric.model)
                            modelKeys[metric.model] = modelKey
                        }
                        week.models[modelKey] = UsageNumbers.add(week.models[modelKey] ?? 0, tokens)
                        if day == today { modelTotals[modelKey] = UsageNumbers.add(modelTotals[modelKey] ?? 0, tokens) }
                    }
                    if day == today {
                        todayTotal = UsageNumbers.add(todayTotal ?? 0, tokens)
                        agentTotals[agent] = UsageNumbers.add(agentTotals[agent] ?? 0, tokens)
                    }
                }
                var phase = row.phase
                if row.partial || (row.inherited && !row.hasResponseRecords) || row.needsMoreRead || row.lastEvent == nil { phase = .unknown }
                let id = Self.digest(identity)
                phases[id] = phase
                sessions.append(ObservedSession(id: id, agent: agent,
                    project: row.project, model: row.model, state: Self.aged(phase, last: row.lastEvent, now: now), lastEvent: row.lastEvent,
                    todayTokens: todayTotal, totalTokens: total, origin: row.origin))
            }
            if state == .ready && !hasAccounting { state = .noRecords }
            providers.append(.init(name: agent, state: state, latestEvent: latest,
                isCollecting: collecting ? true : nil,
                issues: issues.isEmpty ? nil : CollectionIssue.allCases.filter { issues.contains($0) }))
        }
        rows = rows.filter { live.contains($0.key) }
        providers += ["Gemini CLI", "Cursor", "GitHub Copilot"].map { .init(name: $0, state: .unsupported) }
        let days = (0..<7).map { offset in
            let date = calendar.date(byAdding: .day, value: offset, to: start)!
            return UsageDay(date: date, tokens: dayTotals[date])
        }
        func ranks(_ values: [String: Int64]) -> [UsageRank] {
            let entries: [UsageRank] = values.map { item in
                UsageRank(item.key, item.value)
            }
            let ordered = entries.sorted { left, right in
                if left.tokens != right.tokens { return left.tokens > right.tokens }
                return left.name < right.name
            }
            return Array(ordered.prefix(3))
        }
        let todayModels = TodayModelUsage.ordered(modelTotals.map { TodayModelUsage(provider: $0.key.provider, model: $0.key.model, tokens: $0.value) })
        let value = ConcurrentUsageSnapshot(widget: .init(generatedAt: now, timeZoneID: timeZone.identifier,
            days: days, models: todayModels.prefix(3).map { UsageRank($0.key.provider + " · " + $0.key.model, $0.tokens) }, agents: ranks(agentTotals), projects: ranks(projectTotals),
            providers: providers),
            sessions: sessions.sorted { ($0.lastEvent ?? .distantPast) > ($1.lastEvent ?? .distantPast) },
            aiExecution: ExplicitAIRuns.summarize(runEvents, now: now, timeZone: timeZone,
                incomplete: runIncomplete || readFailure, available: discoveries[0].state != .unavailable), todayModels: todayModels, week: week,
            formatHealth: formatHealth, codexRateLimits: codexRateLimits)
        if !readFailure { memo = (key, value, phases) }
        return value
    }

    /// `calendar.startOfDay(for:)` for dates on the displayed days, from day
    /// starts computed once per snapshot. Every metric of every row is placed
    /// on a day each time, and the calendar call was a large part of that.
    struct WeekDayBuckets {
        /// Consecutive day starts: the first is no later than `start`, the last
        /// is the start of the day after `today`.
        let starts: [Date]

        init(calendar: Calendar, start: Date, today: Date) {
            var starts = [calendar.startOfDay(for: start)]
            while let last = starts.last, last <= today, starts.count < 64,
                  let next = calendar.date(byAdding: .day, value: 1, to: last) {
                let day = calendar.startOfDay(for: next)
                guard day > last else { break }
                starts.append(day)
            }
            self.starts = starts
        }

        /// The start of `date`'s day, or nil when that day is certainly before
        /// `start` or after `today` (the only days the caller looks at).
        func startOfDay(for date: Date) -> Date? {
            guard let first = starts.first, let last = starts.last, date >= first, date < last else { return nil }
            var index = starts.count - 2
            while starts[index] > date { index -= 1 }
            return starts[index]
        }
    }

    private static func aged(_ phase: WorkState, last: Date?, now: Date) -> WorkState {
        guard let last, phase == .working || phase == .waiting else { return phase }
        let age = now.timeIntervalSince(last)
        return age >= 3600 ? .unknown : age >= 20 ? .waiting : phase
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }
    private static func safeLabel(_ value: String?, fallback: String) -> String {
        guard let value, !value.isEmpty else { return fallback }
        return String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(100))
    }
    private func discover(root: URL, claude: Bool, since: Date) -> (files: [URL], state: CollectionState, issues: Set<CollectionIssue>) {
        let fm = FileManager.default
        guard let rootAttrs = try? fm.attributesOfItem(atPath: root.path) else {
            // ENOENT and inaccessible must be distinguished without bypassing permissions.
            do { _ = try fm.contentsOfDirectory(atPath: root.path) }
            catch let e as NSError {
                let missing = e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError
                return ([], missing ? .noRecords : .unavailable, missing ? [] : [.unreadable])
            }
            return ([], .unavailable, [.unreadable])
        }
        guard rootAttrs[.type] as? FileAttributeType == .typeDirectory else { return ([], .unavailable, [.unreadable]) }
        var ancestor = root.deletingLastPathComponent()
        while ancestor.path != "/" {
            if let attrs = try? fm.attributesOfItem(atPath: ancestor.path), attrs[.type] as? FileAttributeType == .typeSymbolicLink {
                return ([], .unavailable, [.unreadable])
            }
            // Stop before the caller's explicit home (including /tmp's system alias).
            if ancestor.lastPathComponent == ".codex" || ancestor.lastPathComponent == ".claude" { break }
            ancestor.deleteLastPathComponent()
        }
        var issues = Set<CollectionIssue>(); var files: [(URL, Date)] = []; var entries = 0
        // Claude Code keeps transcripts exactly one directory down; what lies
        // deeper is a session's own folder. Codex nests by date, so later names
        // are listed first and a runaway tree loses its oldest days.
        var pending: [(directory: URL, level: Int)] = [(root, 0)]
        scan: while let (directory, level) = pending.popLast() {
            guard let listed = try? fm.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]) else { issues.insert(.unreadable); continue }
            var directories: [URL] = []
            for file in listed {
                entries += 1
                if entries > maximumEntries { issues.insert(.scanLimit); break scan }
                guard let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .contentModificationDateKey]) else { issues.insert(.unreadable); continue }
                if values.isSymbolicLink == true { issues.insert(.unreadable); continue }
                if values.isDirectory == true {
                    if !claude || level == 0 { directories.append(file) }
                    continue
                }
                guard values.isRegularFile == true, file.pathExtension == "jsonl",
                      claude ? level == 1 : file.lastPathComponent.hasPrefix("rollout-") else { continue }
                // A normally appended transcript cannot contain this week's events
                // when it has not changed since before the displayed week. Apply
                // the bound after the scope check, before consuming the file cap.
                if let modified = values.contentModificationDate, modified < since { continue }
                files.append((file, values.contentModificationDate ?? .distantPast))
            }
            pending += directories.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { ($0, level + 1) }
        }
        if files.count > maximumFilesPerProvider {
            files.sort { $0.1 > $1.1 }
            files.removeLast(files.count - maximumFilesPerProvider)
            issues.insert(.fileLimit)
        }
        return (files.sorted { $0.1 == $1.1 ? $0.0.path < $1.0.path : $0.1 > $1.1 }.map(\.0),
                issues.isEmpty ? .ready : (files.isEmpty && issues.contains(.unreadable) ? .unavailable : .partial), issues)
    }
    private func read(file: URL, claude: Bool, now: Date) -> Row? {
        guard let status = FileStatus(path: file.path), status.isRegular else { return nil }
        let mtime = status.modified
        // Permission revocation can leave inode/size/mtime unchanged. Validate
        // access before reusing a cached success; never fall back after denial.
        guard let access = LineReader.openRegularFile(file) else { return nil }
        defer { try? access.close() }
        let cached = rows[file.path]
        let fileInode = status.inode
        let fileSize = status.size
        var row = cached ?? Row()
        // A file emptied and written again can end up longer than before; only
        // the bytes already read tell that from an append.
        let canReuse = cached != nil && row.inode == fileInode && fileSize >= row.size
            && (fileSize > row.size || row.mtime == mtime)
            && (fileSize == row.size || LineReader.mark(before: row.offset, in: access) == row.mark)
        if !canReuse { row = Row() }
        if canReuse && fileSize == row.size && !row.needsMoreRead { return row }
        guard readBudget > 0 else {
            deferredRead = true
            guard canReuse else { return nil }
            // Keep the accounted prefix while deferring the unread tail. Mark
            // only this snapshot partial and leave the cached cursor untouched.
            row.needsMoreRead = true
            return row
        }
        var skipping = row.skippingLongLine
        let result = LineReader.boundedLines(of: file, from: row.offset, maximumLineBytes: maximumLineBytes,
            maximumReadBytes: readBudget, skippingOversizedLine: &skipping, onSkipped: {},
            onSkippedPrefix: { bytes in
                if UsageRecordRules.mayCarryUsage(oversized: bytes, claude: claude) { row.mark(.oversizedRecord) }
            }) { bytes in
            guard let e = try? JSONDecoder().decode(Envelope.self, from: Data(bytes)) else {
                row.mark(.malformedRecord)
                let markers = claude ? UsageRecordRules.claudeUsageMarkers : UsageRecordRules.codexUsageMarkers
                if markers.contains(where: { LineReader.contains(bytes, $0) }) { row.tally.failedLines += 1 }
                return
            }
            self.consume(e, claude: claude, now: now, row: &row)
        }
        guard let result else { return nil }
        let count = result.consumed
        readBudget = max(0, readBudget - result.bytesRead)
        row.skippingLongLine = skipping
        row.needsMoreRead = !result.reachedEOF && row.offset + count < fileSize
        row.tally.bytesRead += count
        row.offset += count; row.size = fileSize; row.inode = fileInode; row.mtime = mtime
        row.mark = LineReader.mark(before: row.offset, in: access) ?? 0
        row.retire(before: retiredBefore)
        row.trim(to: min(Self.maximumRowMetrics, maximumMetrics))
        rows[file.path] = row
        revision &+= 1
        trimAllRows()
        return rows[file.path]
    }
    /// Over the shared limit the oldest records go, whichever file they are in:
    /// a session that started today must not lose out to last week's.
    private func trimAllRows() {
        let excess = rows.values.reduce(0) { $0 + $1.count } - maximumMetrics
        guard excess > 0 else { return }
        var dates: [(date: Date, path: String)] = []
        for (path, row) in rows {
            dates += row.metrics.values.map { ($0.date, path) }
            dates += row.runEvents.map { ($0.date, path) }
        }
        dates.sort { $0.date != $1.date ? $0.date < $1.date : $0.path < $1.path }
        var drops: [String: (through: Date, count: Int)] = [:]
        for entry in dates.prefix(excess) {
            drops[entry.path] = (entry.date, (drops[entry.path]?.count ?? 0) + 1)
        }
        for (path, drop) in drops { rows[path]?.drop(through: drop.through, atMost: drop.count) }
    }
    private func consume(_ e: Envelope, claude: Bool, now: Date, row: inout Row) {
        let p = e.payload
        if claude, e.isSidechain == true { return } // Parent-only scope; avoid subagent double counting.
        if claude, let id = e.sessionId {
            guard id.utf8.count <= 128 else { row.mark(.invalidRecord); return }; row.session = id
        }
        if !claude, e.type == "session_meta" {
            if let id = p?.id {
                guard id.utf8.count <= 128 else { row.mark(.invalidRecord); return }
                // Paginated fork histories may embed a parent's session_meta.
                // The first header owns this file; replay must not rename it.
                guard row.session.isEmpty || row.session == id else { return }
                row.session = id
            }
            if p?.forked_from_id != nil { row.inherited = true }
            switch p?.source {
            case .subagent: row.origin = .subagent; row.inherited = true
            case .named(let name):
                if name == "subagent" { row.origin = .subagent; row.inherited = true }
                else if ["Codex Desktop", "codex_work_desktop"].contains(p?.originator ?? "") { row.origin = .desktop }
                else { row.origin = name == "cli" ? .cli : name == "vscode" ? .editor : name == "exec" ? .sdk : .unknown }
            default: break
            }
        }
        if let cwd = e.cwd ?? p?.cwd {
            row.project = Self.safeLabel(URL(fileURLWithPath: cwd).lastPathComponent, fallback: "프로젝트 미상")
                + " · " + Self.digest(cwd).prefix(4)
        }
        // Reserved placeholder records are not model accounting or work signals.
        // Their zero usage must not become a fabricated observed zero/rank.
        if claude, e.message?.model == "<synthetic>" { row.issues.insert(.unreportedUsage); return }
        if let model = e.message?.model ?? (e.type == "turn_context" ? p?.model : nil) {
            row.model = Self.safeLabel(model, fallback: "모델 미상")
        }
        guard let stamp = e.timestamp, let epoch = UsageRecordRules.epoch(stamp) else {
            let usageLike = claude ? (e.message?.usage ?? e.usage) != nil
                : e.type == "token_usage_record" || (e.type == "event_msg" && p?.type == "token_count" && p?.info?.total_token_usage != nil)
            if usageLike { row.fail(.invalidRecord) }
            else if p?.type == "token_count" { row.mark(.invalidRecord) }
            if !claude && ["task_started", "turn_started", "task_complete", "turn_complete", "turn_aborted"].contains(p?.type ?? "") { row.runIncomplete = true }
            return
        }
        let date = Date(timeIntervalSince1970: epoch)
        guard date <= now.addingTimeInterval(300) else { row.mark(.invalidRecord); return }
        if !claude, e.type == "event_msg", p?.type == "token_count", let limits = p?.rate_limits,
           date >= (row.rateLimits?.observedAt ?? .distantPast) {
            let windows = limits.windows.compactMap { item -> RateLimitWindow? in
                guard let used = item.window.used_percent, used.isFinite, used >= 0, used <= 1000 else { return nil }
                let minutes = item.window.window_minutes.flatMap { $0 > 0 ? $0 : nil }
                var resets: Date?
                if let at = item.window.resets_at, at.isFinite, at > 0 { resets = Date(timeIntervalSince1970: at) }
                else if let after = item.window.resets_in_seconds, after.isFinite, after >= 0 { resets = date.addingTimeInterval(after) }
                // No plan window lasts a year; a damaged value is not a time.
                if let at = resets, at > date.addingTimeInterval(366 * 86_400) { resets = nil }
                return RateLimitWindow(name: item.name, windowMinutes: minutes, usedPercent: used, resetsAt: resets)
            }
            if !windows.isEmpty { row.rateLimits = AgentRateLimits(agent: "Codex", observedAt: date, windows: windows) }
        }
        let isNewest = date >= (row.lastEvent ?? .distantPast)
        if isNewest {
            let kind = p?.type ?? ""
            if !claude {
                if e.type == "event_msg" {
                    switch kind {
                    case "task_started", "turn_started", "user_message": row.phase = .working; row.pending = []
                    case "task_complete", "turn_complete", "turn_completed": row.phase = .idle; row.pending = []
                    case "turn_aborted", "turn_interrupted", "task_failed", "shutdown": row.phase = .interrupted; row.pending = []
                    case "agent_message", "agent_reasoning": if row.phase != .idle { row.phase = .working }
                    default: break
                    }
                } else if e.type == "response_item", p?.role == "assistant", p?.phase == "final_answer" { row.phase = .idle }
            } else if let message = e.message {
                if e.type == "user", e.isMeta != true, message.hasContent,
                   !message.blocks.contains(where: { $0.type == "tool_result" }) { row.phase = .working }
                if e.type == "assistant" {
                    row.phase = .working
                    if ["end_turn", "stop_sequence"].contains(message.stop_reason) { row.phase = .idle }
                    if message.stop_reason == "max_tokens" { row.phase = .interrupted }
                }
            }
            // Only lifecycle/accounting events establish freshness, never file mtime or PID.
            if ["event_msg", "response_item", "user", "assistant"].contains(e.type) { row.lastEvent = date }
        }
        if !claude, !row.inherited, e.type == "event_msg" {
            let kind: ExplicitAIRunEvent.Kind?
            switch p?.type {
            case "task_started", "turn_started": kind = .start
            case "task_complete", "turn_complete": kind = .end
            case "turn_aborted", "turn_interrupted", "task_failed": kind = .abort
            default: kind = nil
            }
            if let kind {
                if let id = p?.turn_id, !id.isEmpty, id.utf8.count <= 128 {
                    let event = ExplicitAIRunEvent(id: id, kind: kind, date: date)
                    row.runEvents.insert(event) // an identical replay changes nothing
                } else { row.runIncomplete = true }
            }
        }
        if !claude, e.type == "token_usage_record" {
            // Request-level records need stable ownership and response IDs.
            // Unknown shapes are an explicit scope exclusion, not a read error;
            // malformed counters in the supported shape remain a failure.
            let verdict = UsageRecordRules.codexRequest(responseID: p?.response_id, threadID: p?.thread_id,
                                                        usage: p?.usage, timestamp: stamp)
            let key: String, tokens: Int64
            switch verdict {
            case .unsupported: row.issues.insert(.unsupportedAccounting); row.tally.failedLines += 1; return
            case .invalid: row.fail(.invalidRecord); return
            case .counted(let k, let t, _): key = k; tokens = t
            }
            row.tally.recognizedLines += 1
            guard let thread = p?.thread_id else { return }
            if row.session.isEmpty { row.session = thread }
            // Inherited parent requests retain their original thread identity.
            guard thread == row.session else { return }
            row.hasResponseRecords = true
            if let old = row.metrics[key] {
                if old.tokens != tokens { row.mark(.invalidRecord) }
                return
            }
            if row.older[UsageRecordRules.stableHash(key)] != nil { return }
            row.metrics[key] = Metric(date: date, tokens: tokens, model: row.model, project: row.project, response: true)
            return
        }
        guard !row.inherited else { return } // Legacy cumulative fork history has no safe ownership boundary.
        if claude, let usage = e.message?.usage ?? e.usage {
            guard case .counted(let key, let tokens, _) = UsageRecordRules.claude(
                messageID: e.message?.id, usage: usage, timestamp: stamp) else { row.fail(.invalidRecord); return }
            row.tally.recognizedLines += 1
            if let old = row.metrics[key], old.tokens >= tokens { return }
            let id = UsageRecordRules.stableHash(key)
            if let old = row.older[id] { row.older[id] = max(old, tokens); return }
            row.metrics[key] = Metric(date: row.metrics[key]?.date ?? date, tokens: tokens,
                                      model: row.model, project: row.project)
        } else if !claude, e.type == "event_msg", p?.type == "token_count", let usage = p?.info?.total_token_usage {
            guard !row.hasResponseRecords else { return }
            guard let (total, _) = UsageRecordRules.codexCumulative(usage: usage, timestamp: stamp) else {
                row.fail(.invalidRecord); return
            }
            row.tally.recognizedLines += 1
            let key = "counter:" + stamp + ":" + String(total)
            // Up to the baseline everything is counted; the next value makes
            // up for a late record there, because the counter is cumulative.
            guard row.metrics[key] == nil, date > row.baseline?.date ?? .distantPast else { return }
            let delta = total < row.previous ? total : total - row.previous
            row.previous = total
            row.metrics[key] = Metric(date: date, tokens: delta, model: row.model, project: row.project, cumulative: total, sequence: row.counters)
            row.counters += 1
        }
    }
}
