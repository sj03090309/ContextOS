import Foundation
import Darwin
import CoreFoundation
import ContextOSUsage

/// One AI coding session that ran against a project.
public struct AgentSession: Sendable {
    public var agent: String
    /// The session's working directory.
    public var project: String
    public var start: Double
    public var end: Double
    public var tokens: Int

    public init(agent: String, project: String, start: Double, end: Double, tokens: Int) {
        self.agent = agent
        self.project = project
        self.start = start
        self.end = end
        self.tokens = tokens
    }

    /// Whether an instant falls inside this session's wall-clock span.
    public func covers(_ timestamp: Double) -> Bool {
        timestamp >= start && timestamp <= end
    }
}

/// Everything the dashboard needs about local AI usage, from a single pass.
public struct AgentUsageSnapshot: Sendable {
    public var totalTokens = 0
    /// Agent → tokens, derived only from agent-authored local transcripts.
    public var byAgent: [String: Int] = [:]
    /// Agents for which at least one supported local transcript was found.
    /// This distinguishes no record from a reported total of zero.
    public var availableAgents: Set<String> = []
    /// project cwd → agent → tokens.
    public var byProjectAgent: [String: [String: Int]] = [:]
    /// local `yyyy-MM-dd` → tokens, across every agent.
    public var byDay: [String: Int] = [:]
    /// agent → local `yyyy-MM-dd` → tokens, for a per-agent split of any range.
    public var byAgentDay: [String: [String: Int]] = [:]
    public var sessions: [AgentSession] = []
    /// agent → why its figures are limited, e.g. a skipped over-long record.
    /// Empty means every supported record was read.
    public var issues: [String: Set<CollectionIssue>] = [:]
    /// agent → how well its usage records were understood, by the same rule
    /// as the seven-day view. Show a "log format may have changed" notice when
    /// `formatWarning` is set.
    public var formatHealth: [String: UsageFormatHealth] = [:]

    public init() {}

    /// Agents whose records look like a changed log format.
    public var formatWarningAgents: [String] {
        formatHealth.filter(\.value.formatWarning).keys.sorted()
    }
}

/// Reads every local AI coding agent's own token accounting in one pass.
///
/// ## What each agent exposes locally
/// - **Claude Code** — `~/.claude/projects/<encoded-cwd>/*.jsonl`. Every assistant
///   message carries an exact `usage` block and an ISO8601 `timestamp`, plus the
///   `cwd` it ran in. Complete: totals, per-project, per-day, session spans.
/// - **Codex** — `~/.codex/sessions/**/rollout-*.jsonl`. `session_meta` gives the
///   `cwd`; modern `token_usage_record` events identify each request's usage.
///   Older transcripts fall back to cumulative `token_count` differences.
/// - **Gemini CLI** — writes chat logs under `~/.gemini`, but no token accounting;
///   its usage telemetry is opt-in OTLP that goes to a collector, not to disk.
/// - **Cursor** — chat lives in a private, version-unstable `state.vscdb`, and
///   token accounting is server-side (subscription usage), never local.
///
/// So only Claude Code and Codex can be reported as exact token figures. The
/// other two are still detected (see `AgentDetector`) — we just don't invent
/// numbers for them. Build Log itself is agent-agnostic: it reads Git, which every agent
/// writes to identically.
///
/// Purely local: the user's own files on their own disk. Nothing leaves the machine.
public enum AgentSessionReader {

    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    static var claudeProjectsDir: URL { home.appendingPathComponent(".claude/projects") }
    static var codexSessionsDir: URL { home.appendingPathComponent(".codex/sessions") }

    // The snapshot is shared by several dashboard sections that refresh together;
    // recomputing it per section would walk the transcript tree N times.
    private struct Memo { var snapshot: AgentUsageSnapshot; var at: Double }
    nonisolated(unsafe) private static var memo: Memo?
    private static let memoLock = NSLock()

    /// Aggregate local AI usage. Results are memoized for `maxAge` seconds;
    /// pass `force: true` to rebuild now (the manual ↻ button).
    public static func snapshot(maxAge: Double = 25, force: Bool = false) -> AgentUsageSnapshot {
        guard AgentLogCollectionPolicy.isEnabled else {
            invalidate()
            TranscriptCache.shared.reset()
            return AgentUsageSnapshot()
        }
        let now = Date().timeIntervalSince1970
        if !force {
            memoLock.lock()
            let hit = memo
            memoLock.unlock()
            if let hit, now - hit.at < maxAge { return hit.snapshot }
        }
        let fresh = build()
        memoLock.lock()
        memo = Memo(snapshot: fresh, at: now)
        memoLock.unlock()
        return fresh
    }

    /// Previously saved aggregates remain readable when new log collection is
    /// off. Reading the application's own database never opens agent logs.
    public static func savedSnapshot(from store: UsageStore) -> AgentUsageSnapshot {
        TranscriptCache.summarize(store.sessionCache().values)
    }

    public static func checkedSavedSnapshot(from store: UsageStore) throws -> AgentUsageSnapshot {
        TranscriptCache.summarize(try store.checkedSessionCache().values)
    }

    /// History windows use live aggregation only with consent; otherwise show
    /// the last saved counts instead of making the calendar appear erased.
    public static func historySnapshot(force: Bool = false,
                                       storePath: String = UsageStore.defaultURL().path) throws -> AgentUsageSnapshot {
        if AgentLogCollectionPolicy.isEnabled { return snapshot(force: force) }
        guard FileManager.default.fileExists(atPath: storePath) else { return AgentUsageSnapshot() }
        return savedSnapshot(from: try UsageStore(path: storePath))
    }

    /// The working directory a transcript last recorded, if it has been parsed;
    /// for a Claude Code log not parsed yet, the directory decoded from its
    /// folder name (lossy for names with a "-", so only a fallback). Never
    /// waits on a refresh that is parsing right now.
    public static func project(ofTranscript path: String) -> String? {
        guard AgentLogCollectionPolicy.isEnabled else { return nil }
        if let recorded = TranscriptCache.shared.lastProject(forPath: path) { return recorded }
        let url = URL(fileURLWithPath: path)
        guard url.deletingLastPathComponent().deletingLastPathComponent().path == claudeProjectsDir.path
        else { return nil }
        return decodeClaudeDir(url.deletingLastPathComponent().lastPathComponent)
    }

    /// Forget the memoized snapshot (tests, or an explicit refresh).
    public static func invalidate() {
        memoLock.lock()
        memo = nil
        memoLock.unlock()
    }

    private static func build() -> AgentUsageSnapshot {
        let files = claudeTranscripts().map { (url: $0, agent: "Claude Code") }
            + codexTranscripts().map { (url: $0, agent: "Codex") }
        return TranscriptCache.shared.snapshot(of: files)
    }

    // MARK: - Transcript discovery

    private static func claudeTranscripts() -> [URL] {
        guard realDirectory(claudeProjectsDir), realDirectory(claudeProjectsDir.deletingLastPathComponent()) else { return [] }
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: claudeProjectsDir, includingPropertiesForKeys: nil) else { return [] }
        return dirs.flatMap { dir -> [URL] in
            guard AgentLogCollectionPolicy.isEnabled, realDirectory(dir) else { return [] }
            return (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
                .filter { $0.pathExtension == "jsonl" } ?? []
        }
    }

    private static func codexTranscripts() -> [URL] {
        guard realDirectory(codexSessionsDir), realDirectory(codexSessionsDir.deletingLastPathComponent()) else { return [] }
        guard let walker = FileManager.default.enumerator(
            at: codexSessionsDir, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey]) else { return [] }
        var files: [URL] = []
        for case let file as URL in walker {
            guard AgentLogCollectionPolicy.isEnabled else { break }
            guard let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
                  values.isSymbolicLink != true else { walker.skipDescendants(); continue }
            if values.isRegularFile == true, file.lastPathComponent.hasPrefix("rollout-"), file.pathExtension == "jsonl" {
                files.append(file)
            }
        }
        return files
    }

    /// A directory itself, not a link to one.
    private static func realDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    // MARK: - Incremental parsing

    /// Longest JSONL record parsed, the same cap as `ConcurrentUsageReader`.
    /// A longer one is skipped without being buffered whole and reported.
    static let maximumLineBytes = 2 * 1024 * 1024
    /// Distinct message / request ids remembered per transcript. Far above any
    /// real session; it only stops a forged or runaway log from growing memory
    /// and the saved cache without limit.
    static let maximumKeys = 100_000

    /// Return an up-to-date parse of one transcript, doing as little work as the
    /// file's state allows: nothing if it is unchanged, tail-only if it grew.
    static func row(for file: URL, agent: String, cached: SessionCacheRow?,
                    maximumLineBytes: Int = AgentSessionReader.maximumLineBytes,
                    maximumKeys: Int = AgentSessionReader.maximumKeys) -> SessionCacheRow? {
        refreshedRow(for: file, agent: agent, cached: cached, maximumLineBytes: maximumLineBytes,
                     maximumKeys: maximumKeys)?.row
    }

    /// `row(for:)`, also saying whether the cached row was returned as it was:
    /// the file is unchanged and nothing had to be read.
    static func refreshedRow(for file: URL, agent: String, cached: SessionCacheRow?,
                             maximumLineBytes: Int = AgentSessionReader.maximumLineBytes,
                             maximumKeys: Int = AgentSessionReader.maximumKeys) -> (row: SessionCacheRow, reused: Bool)? {
        guard AgentLogCollectionPolicy.isEnabled else { return nil }
        guard let status = FileStatus(path: file.path), status.isRegular,
              status.permissions & 0o444 != 0,
              let access = LineReader.openRegularFile(file) else { return nil }
        defer { try? access.close() }
        let mtime = status.modified.timeIntervalSince1970
        let size = status.size
        // Rebuild only obsolete derived transcript parses, leaving usage events
        // and the original logs intact. Older Claude caches summed stream copies.
        let cached = cached.flatMap { (row: SessionCacheRow) -> SessionCacheRow? in
            // A negative size/cursor offset means a damaged cache row: reparse from scratch.
            guard row.agent == agent, row.size >= 0, row.size <= size,
                  describes(row, inode: status.inode, size: size, in: access) else { return nil }
            if agent == "Codex" {
                guard let accounting = row.codexAccounting, accounting.version == 1 else { return nil }
                // Reparse an old Double cursor if its integer value was lost.
                guard accounting.legacyCounter != nil || Int(exactly: row.cursor) != nil else { return nil }
                return row
            }
            return row.claudeAccounting?.version == 1 ? row : nil
        }
        // Deliberately not `URL.resourceValues`: NSURL memoizes those on the URL
        // instance, so asking the same URL twice returns the size and mtime from
        // the first ask and an append would never be noticed. `lstat` asks the
        // file system every time.
        // Unchanged since the last read — reuse it verbatim.
        if let cached, cached.mtime == mtime, cached.size == size { return (cached, true) }

        // Grew and the prefix we already consumed is still there: parse only the
        // appended bytes and fold them into the cached totals. This is the common
        // case — the session the user is in right now appends on every turn, and
        // its transcript can be tens of megabytes.
        if let cached, size > cached.size {
            var row = cached
            row.mtime = mtime
            guard let consumed = accumulate(file, from: cached.size, agent: agent,
                                            maximumLineBytes: maximumLineBytes, maximumKeys: maximumKeys, into: &row)
            else { return nil }
            row.size = cached.size + consumed
            row.fileIdentity = identity(of: row, inode: status.inode, in: access)
            return (row, false)
        }

        // No cache, or the file shrank/was rewritten — parse it whole.
        var row = SessionCacheRow(path: file.path, agent: agent, mtime: mtime, size: 0)
        guard let consumed = accumulate(file, from: 0, agent: agent,
                                        maximumLineBytes: maximumLineBytes, maximumKeys: maximumKeys,
                                        into: &row) else { return nil }
        row.size = consumed
        row.fileIdentity = identity(of: row, inode: status.inode, in: access)
        return (row, false)
    }

    /// What a parse belongs to. The upper half names the file and — for a
    /// cumulative Codex log, whose tokens are filed under local days while
    /// parsing — the time zone of those days. The lower half is a fingerprint
    /// of the bytes just before the point it was read to: a file emptied and
    /// rewritten longer keeps its inode, and only this tells it from an append.
    private static func identity(of row: SessionCacheRow, inode: UInt64, in file: FileHandle) -> UInt64? {
        LineReader.mark(before: row.size, in: file).map { owner(of: row, inode: inode) << 32 | ($0 & 0xffff_ffff) }
    }

    private static func owner(of row: SessionCacheRow, inode: UInt64) -> UInt64 {
        let zone = daysAreFixed(row) ? TimeZone.current.identifier : ""
        // The top bit keeps this apart from the bare inode of earlier builds.
        return UsageRecordRules.stableHash("\(inode) \(zone)") & 0xffff_ffff | 0x8000_0000
    }

    /// Whether the cached parse still describes this file, now `size` long.
    private static func describes(_ row: SessionCacheRow, inode: UInt64, size: Int, in file: FileHandle) -> Bool {
        guard let known = row.fileIdentity else { return false }
        // Rows saved by earlier builds hold the bare inode. They stay valid
        // unless their days may come from another time zone.
        if known == inode { return !daysAreFixed(row) }
        guard known >> 32 == owner(of: row, inode: inode) else { return false }
        return size == row.size || known == identity(of: row, inode: inode, in: file)
    }

    private static func daysAreFixed(_ row: SessionCacheRow) -> Bool {
        guard let accounting = row.codexAccounting else { return false }
        return !accounting.usesRequests && !row.projects.isEmpty
    }

    /// Stream `file` from `offset` and fold each line into `row`.
    ///
    /// Streaming rather than reading the file in: a 63MB transcript costs its
    /// size as `Data` and again as `String`, and a cold pass over every log
    /// peaked this app at ~295MB. Line by line it stays flat.
    ///
    /// - Returns: bytes of complete lines consumed, or nil if unreadable.
    private static func accumulate(_ file: URL, from offset: Int, agent: String, maximumLineBytes: Int,
                                   maximumKeys: Int, into row: inout SessionCacheRow) -> Int? {
        switch agent {
        case "Codex":
            return accumulateCodex(file, from: offset, maximumLineBytes: maximumLineBytes,
                                   maximumKeys: maximumKeys, into: &row)
        default:
            return accumulateClaude(file, from: offset, maximumLineBytes: maximumLineBytes,
                                    maximumKeys: maximumKeys, into: &row)
        }
    }

    struct LineRead { var consumed: Int; var skipping: Bool; var oversized: Bool }

    /// Every complete line from `offset` holding one of `needles`, as
    /// `LineReader.forEachLine` hands them out, but never buffering more than
    /// `maximumLineBytes` (+ one chunk) of a single line. A longer line is
    /// dropped; `oversized` reports one that may carry usage, as in
    /// `ConcurrentUsageReader`. `skipping` resumes inside a dropped line.
    static func lines(of file: URL, from offset: Int, matching needles: [String], agent: String,
                      maximumLineBytes: Int, skipping: Bool,
                      _ handler: (UnsafeRawBufferPointer) -> Void) -> LineRead? {
        var skip = skipping, oversized = false
        let result = LineReader.boundedLines(of: file, from: offset, maximumLineBytes: maximumLineBytes,
            maximumReadBytes: .max, skippingOversizedLine: &skip, onSkipped: {},
            onSkippedPrefix: { bytes in
                if UsageRecordRules.mayCarryUsage(oversized: bytes, claude: agent != "Codex") { oversized = true }
            }) { line in
            if needles.contains(where: { LineReader.contains(line, $0) }) { handler(line) }
        }
        return result.map { LineRead(consumed: $0.consumed, skipping: skip, oversized: oversized) }
    }

    // MARK: - Claude Code

    private static func accumulateClaude(_ file: URL, from offset: Int, maximumLineBytes: Int,
                                         maximumKeys: Int, into row: inout SessionCacheRow) -> Int? {
        var acc = row
        var accounting = row.claudeAccounting ?? ClaudeSessionAccounting()
        // A transcript is not pinned to one directory: the user can `cd`, or
        // resume the session elsewhere, and later lines carry a different cwd.
        // Attribute each message to the directory it was actually sent from.
        var cwd = row.lastProject.isEmpty
            ? decodeClaudeDir(URL(fileURLWithPath: row.path).deletingLastPathComponent().lastPathComponent)
            : row.lastProject

        // Keep usage and cwd metadata; reject unrelated turns on the raw bytes.
        var tally = UsageFormatHealth()
        let read = lines(of: file, from: offset, matching: ["\"usage\"", "\"cwd\""], agent: "Claude Code",
                         maximumLineBytes: maximumLineBytes, skipping: row.skippingLongLine) { line in
            guard let obj = jsonObject(line) else {
                if UsageRecordRules.claudeUsageMarkers.contains(where: { LineReader.contains(line, $0) }) {
                    tally.failedLines += 1
                }
                return
            }
            guard obj["isSidechain"] as? Bool != true else { return }
            let message = obj["message"] as? [String: Any]
            guard message?["model"] as? String != "<synthetic>" else { return }

            // The transcript records the cwd it ran in — more reliable than
            // decoding the directory name, which is lossy for any project whose
            // own name contains a "-".
            if let recorded = obj["cwd"] as? String, !recorded.isEmpty { cwd = recorded }

            guard let usage = UsageCounters(json: message?["usage"] ?? obj["usage"]) else { return }
            guard case .counted(let key, let counted, let epoch) = UsageRecordRules.claude(
                messageID: message?["id"] as? String, usage: usage, timestamp: obj["timestamp"] as? String)
            else { tally.failedLines += 1; return }
            tally.recognizedLines += 1
            let tokens = Int(clamping: counted)
            guard tokens > 0 else { return }

            let previous = accounting.messages[key]
            guard previous == nil || tokens > previous!.tokens else { return }
            // One transcript must not grow memory and the cache without bound.
            // Messages already counted stay; only new unique keys are refused, and
            // the row says so.
            if previous == nil && accounting.messages.count >= maximumKeys {
                acc.issues.insert(.recordLimit)
                return
            }
            let event = ClaudeSessionAccounting.Message(tokens: tokens,
                timestamp: previous?.timestamp ?? epoch,
                project: previous?.project ?? cwd)
            accounting.messages[key] = event
            acc.add(tokens: tokens - (previous?.tokens ?? 0), at: event.timestamp, project: event.project)
        }
        guard let read else { return nil }
        tally.bytesRead = read.consumed
        acc.formatTally.add(tally)
        acc.lastProject = cwd
        acc.claudeAccounting = accounting
        acc.record(read)
        row = acc
        return read.consumed
    }

    /// Turn Claude Code's encoded project directory name (a path with "/"
    /// replaced by "-") back into a path. Best-effort and lossy — a directory
    /// whose own name contains "-" is indistinguishable from a path separator —
    /// which is why the `cwd` recorded inside the transcript is preferred, and
    /// this is only a fallback for transcripts that carry no cwd at all.
    public static func decodeClaudeDir(_ name: String) -> String {
        name.hasPrefix("-")
            ? "/" + name.dropFirst().replacingOccurrences(of: "-", with: "/")
            : name.replacingOccurrences(of: "-", with: "/")
    }

    // MARK: - Codex

    private static func accumulateCodex(_ file: URL, from offset: Int, maximumLineBytes: Int,
                                        maximumKeys: Int, into row: inout SessionCacheRow) -> Int? {
        var acc = row
        var cwd = row.lastProject          // set once, by session_meta
        var accounting = row.codexAccounting ?? CodexSessionAccounting()
        var previous = max(0, accounting.legacyCounter ?? Int(exactly: row.cursor) ?? 0)

        var tally = UsageFormatHealth()
        // `session_meta` too: a header without a cwd still names the session and
        // marks a fork, and missing it would credit a fork's own requests to the
        // parent it replays.
        let read = lines(of: file, from: offset, matching: ["\"cwd\"", "session_meta", "token_count", "token_usage_record"],
                         agent: "Codex", maximumLineBytes: maximumLineBytes, skipping: row.skippingLongLine) { line in
            guard let obj = jsonObject(line) else {
                if UsageRecordRules.codexUsageMarkers.contains(where: { LineReader.contains(line, $0) }) {
                    tally.failedLines += 1
                }
                return
            }
            guard let payload = obj["payload"] as? [String: Any] else {
                if obj["type"] as? String == "token_usage_record" { tally.failedLines += 1 }
                return
            }

            switch obj["type"] as? String {
            case "session_meta":
                if let id = payload["id"] as? String {
                    guard accounting.session.isEmpty || accounting.session == id else {
                        // A fork replays its parent's header. Its directory is still
                        // the best one known when the fork's own header had none;
                        // without one its requests would be dropped, not counted.
                        if cwd.isEmpty, let recorded = payload["cwd"] as? String, !recorded.isEmpty { cwd = recorded }
                        return
                    }
                    accounting.session = id
                }
                let source = payload["source"]
                if payload["forked_from_id"] != nil || (source as? [String: Any])?["subagent"] != nil || source as? String == "subagent" {
                    accounting.inherited = true
                }
                if let recorded = payload["cwd"] as? String, !recorded.isEmpty { cwd = recorded }
            case "token_usage_record":
                let thread = payload["thread_id"] as? String
                let verdict = UsageRecordRules.codexRequest(
                    responseID: payload["response_id"] as? String, threadID: thread,
                    usage: UsageCounters(json: payload["usage"]), timestamp: obj["timestamp"] as? String)
                guard case .counted(let key, let total, let epoch) = verdict, let thread else {
                    tally.failedLines += 1; return
                }
                tally.recognizedLines += 1
                let id = String(key.dropFirst("response:".count))
                if accounting.session.isEmpty { accounting.session = thread }
                guard thread == accounting.session else { return }
                if !accounting.usesRequests {
                    accounting.usesRequests = true
                    acc.projects = [:] // discard cumulative echoes/baselines
                }
                guard accounting.requests[id] == nil else { return }
                if accounting.requests.count >= maximumKeys {
                    acc.issues.insert(.recordLimit)
                    return
                }
                let tokens = Int(clamping: total)
                accounting.requests[id] = .init(tokens: tokens, timestamp: epoch, project: cwd)
                acc.add(tokens: tokens, at: epoch, project: cwd)
            case "event_msg":
                guard !accounting.usesRequests, !accounting.inherited else { return }
                guard payload["type"] as? String == "token_count",
                      let info = payload["info"] as? [String: Any],
                      let usage = UsageCounters(json: info["total_token_usage"]) else { return }
                guard let (counted, epoch) = UsageRecordRules.codexCumulative(
                    usage: usage, timestamp: obj["timestamp"] as? String) else { tally.failedLines += 1; return }
                tally.recognizedLines += 1
                let total = Int(clamping: counted)

                // `total_token_usage` is cumulative for the session, so the work
                // done since the last event is the difference. A decrease means
                // the counter restarted, in which case the new value is itself
                // the delta.
                let delta = total < previous ? total : total - previous
                previous = total
                guard delta > 0 else { return }
                acc.add(tokens: delta, at: epoch, project: cwd)
            default:
                return
            }
        }
        guard let read else { return nil }
        tally.bytesRead = read.consumed
        acc.formatTally.add(tally)
        acc.cursor = Double(previous)
        accounting.legacyCounter = previous
        acc.lastProject = cwd
        acc.codexAccounting = accounting
        acc.record(read)
        row = acc
        return read.consumed
    }

    /// One JSONL line as a dictionary, straight from its bytes.
    private static func jsonObject(_ line: UnsafeRawBufferPointer) -> [String: Any]? {
        guard let base = line.baseAddress, !line.isEmpty else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(bytes: base, count: line.count))
            as? [String: Any]
    }
}

private extension SessionCacheRow {
    /// Carry the skip cursor across passes; a dropped usage record stays reported.
    mutating func record(_ read: AgentSessionReader.LineRead) {
        skippingLongLine = read.skipping
        if read.oversized { issues.insert(.oversizedRecord) }
    }
}
