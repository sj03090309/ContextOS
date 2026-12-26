import Foundation
import Darwin

public enum AgentWorkPhase: Sendable, Equatable {
    case working, waiting, completed, interrupted, unknown
    public var isWorking: Bool { self == .working || self == .waiting }
}

/// Evidence about one turn. Dates are transcript dates, never an idle timer's date.
public struct SessionActivityStatus: Sendable, Equatable {
    public var session: String
    public var agent: String
    public var project: String?
    public var phase: AgentWorkPhase
    public var startedAt: Date?
    public var lastEventAt: Date?
    public var endedAt: Date?
    public var pendingTools: Int
    public var optimizing: Bool
    public var planning: Bool
    public var recheckAt: Date?
}

public struct SessionActivitySnapshot: Sendable, Equatable {
    public var selected: SessionActivityStatus?
    public var activeSessions: Int
    public var optimizing: Bool
    public var planning: Bool
    public var recheckAt: Date?

    public static let empty = SessionActivitySnapshot(selected: nil, activeSessions: 0,
        optimizing: false, planning: false, recheckAt: nil)
}

enum SessionActivityEvent: Sendable {
    /// `command`: something was entered that may or may not start a turn.
    case started, command, activity, toolStarted(String, String), toolFinished(String), ended, interrupted
}

/// A silence changes working → waiting → unknown; it never invents a completion.
struct SessionTurnState: Sendable {
    static let quietWindow: TimeInterval = 20
    static let staleWindow: TimeInterval = 60 * 60
    var phase: AgentWorkPhase = .unknown
    var startedAt: Date?
    var lastEventAt: Date?
    var endedAt: Date?
    var project: String?
    var pending: [String: String] = [:]
    private var lifecycle = Date.distantPast
    /// A command after the last turn that no assistant record answered yet.
    private var unconfirmedStart: Date?

    mutating func apply(_ event: SessionActivityEvent, at date: Date, now: Date) {
        // Replayed or delayed events from a finished turn cannot reopen it.
        guard date <= now.addingTimeInterval(300), date >= lifecycle else { return }
        switch event {
        case .started:
            if !phase.isWorking && phase != .unknown && date == lifecycle { return }
            // A repeated start (log replay, duplicate user envelope) is idempotent.
            if startedAt == date { return }
            phase = .working; startedAt = date; endedAt = nil
            pending.removeAll(); lifecycle = date; unconfirmedStart = nil
        case .command:
            // `/model` and `/clear` finish on their own without a closing
            // record; a custom command goes on to an assistant record.
            guard !phase.isWorking else { return }
            unconfirmedStart = date
            return
        case .activity:
            confirmStart()
            // In a bounded bootstrap tail the original prompt can be absent.
            // A real assistant/tool event is evidence of work, without a made-up start.
            if phase == .unknown { phase = .working }
            guard phase.isWorking else { return }
        case .toolStarted(let id, let name):
            confirmStart()
            if !phase.isWorking && phase != .unknown && date == lifecycle { return }
            if !phase.isWorking { phase = .working; startedAt = nil; endedAt = nil }
            pending[id] = name
        case .toolFinished(let id):
            guard phase.isWorking else { return }
            pending.removeValue(forKey: id)
        case .ended, .interrupted:
            phase = { if case .ended = event { return .completed }; return .interrupted }()
            endedAt = date; pending.removeAll(); lifecycle = date; unconfirmedStart = nil
        }
        lastEventAt = max(lastEventAt ?? date, date)
    }

    private mutating func confirmStart() {
        guard let start = unconfirmedStart else { return }
        phase = .working; startedAt = start; endedAt = nil
        pending.removeAll(); lifecycle = start; unconfirmedStart = nil
    }

    func status(session: String, agent: String, now: Date, readable: Bool = true) -> SessionActivityStatus {
        var shown = readable ? phase : .unknown
        var next: Date?
        if phase.isWorking, readable, let last = lastEventAt {
            let quiet = now.timeIntervalSince(last)
            if quiet >= Self.staleWindow { shown = .unknown }
            else if quiet >= Self.quietWindow {
                shown = .waiting; next = last.addingTimeInterval(Self.staleWindow)
            } else {
                shown = .working; next = last.addingTimeInterval(Self.quietWindow)
            }
        }
        let names = shown.isWorking ? Array(pending.values) : []
        return SessionActivityStatus(session: session, agent: agent, project: project,
            phase: shown, startedAt: startedAt, lastEventAt: lastEventAt, endedAt: endedAt,
            pendingTools: names.count,
            optimizing: names.contains { $0 == "mcp__contextos__read_optimized" },
            planning: names.contains { $0.hasPrefix("mcp__contextos__") && $0 != "mcp__contextos__read_optimized" },
            recheckAt: next)
    }
}

/// Reads only lifecycle/tool metadata. No prompt, code or tool output is retained.
/// Cached per file and incrementally resumed; bootstraps from at most 2 MiB per log.
/// A pass reads at most 4 MiB across all logs and retains at most 256 KiB per
/// JSON record. Missing/oversized evidence is unknown, never a made-up finish.
public final class SessionActivityTracker: @unchecked Sendable {
    private struct Entry {
        var state = SessionTurnState()
        var offset = 0
        var size = 0
        var inode: UInt64 = 0
        var mtime = Date.distantPast
        var readable = true
        var skippingLongLine = false
        var needsMoreRead = false
        var evidenceLost = false
    }
    private var entries: [String: Entry] = [:]
    private let lock = NSLock()
    private let bootstrapBytes: Int
    private let maximumLineBytes: Int
    private let maximumReadBytes: Int

    public init(bootstrapBytes: Int = 2 * 1024 * 1024,
                maximumLineBytes: Int = 256 * 1024, maximumReadBytes: Int = 4 * 1024 * 1024) {
        self.bootstrapBytes = max(256, bootstrapBytes)
        self.maximumLineBytes = max(128, min(256 * 1024, maximumLineBytes))
        self.maximumReadBytes = max(self.maximumLineBytes + 16, min(4 * 1024 * 1024, maximumReadBytes))
    }

    public func snapshot(logs: [(url: URL, mtime: Date)], now: Date = Date()) -> SessionActivitySnapshot {
        lock.lock(); defer { lock.unlock() }
        guard AgentLogCollectionPolicy.isEnabled else {
            entries.removeAll()
            return .empty
        }
        // Bounded work at launch; fresh active sessions take priority over history.
        var unique: [String: (url: URL, mtime: Date)] = [:]
        // Every known log is canonicalized on every evaluation, and logs share
        // a handful of directories: resolve each directory once per call.
        var resolvedParents: [String: URL] = [:]
        for log in logs {
            // Canonicalize legitimate parent aliases such as /tmp, while
            // preserving the last component so a linked log is still rejected.
            let parent = log.url.deletingLastPathComponent()
            let resolved: URL
            if let known = resolvedParents[parent.path] {
                resolved = known
            } else {
                resolved = parent.resolvingSymlinksInPath()
                resolvedParents[parent.path] = resolved
            }
            let url = resolved.appendingPathComponent(log.url.lastPathComponent)
            if unique[url.path] == nil || unique[url.path]!.mtime < log.mtime {
                unique[url.path] = (url, log.mtime)
            }
        }
        let selected = unique.values.sorted { $0.mtime > $1.mtime }.prefix(64)
        let paths = Set(selected.map { $0.url.path })
        entries = entries.filter { paths.contains($0.key) }
        var statuses: [SessionActivityStatus] = []
        var readBudget = maximumReadBytes
        var needsContinuation = false
        for log in selected {
            let path = log.url.path
            var entry = entries[path] ?? Entry()
            // One `lstat` gives type, size, identity and time. The general
            // attributes call also reads extended attributes, and this runs
            // for up to 64 logs each time any session log is written.
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
                statuses.append(entry.state.status(session: path, agent: Self.agent(path), now: now, readable: false))
                continue
            }
            let bytes = Int(info.st_size)
            let inode = UInt64(info.st_ino)
            let mtime = FileStatus.date(info.st_mtimespec)
            let changed = entry.inode != inode || entry.size != bytes || entry.mtime != mtime || entry.needsMoreRead
            if changed {
                let reset = entry.inode != inode || bytes < entry.size
                    || (bytes == entry.size && entry.mtime != mtime)
                if reset {
                    entry = Entry()
                    entry.offset = max(0, bytes - bootstrapBytes)
                    entry.skippingLongLine = entry.offset > 0
                }
                var skipping = entry.skippingLongLine
                var evidenceLost = entry.evidenceLost
                let result = LineReader.boundedLines(of: log.url, from: entry.offset,
                    maximumLineBytes: maximumLineBytes, maximumReadBytes: readBudget,
                    skippingOversizedLine: &skipping,
                    onSkipped: { evidenceLost = true }) { line in
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                        evidenceLost = true; return
                    }
                    let previousStart = entry.state.startedAt
                    let previousEnd = entry.state.endedAt
                    if !Self.consume(obj, state: &entry.state, now: now) {
                        if ["user", "assistant", "event_msg", "response_item"].contains(obj["type"] as? String ?? "") {
                            evidenceLost = true
                        }
                    } else if entry.state.startedAt != previousStart || entry.state.endedAt != previousEnd {
                        // Only a real lifecycle boundary can recover certainty
                        // after a skipped record, not another metadata envelope.
                        evidenceLost = false
                    }
                }
                entry.skippingLongLine = skipping
                entry.evidenceLost = evidenceLost
                if let result {
                    entry.offset += result.consumed
                    readBudget = max(0, readBudget - result.bytesRead)
                    entry.needsMoreRead = !result.reachedEOF && entry.offset < bytes
                } else {
                    entry.needsMoreRead = false
                }
                entry.readable = result != nil && !evidenceLost && !entry.needsMoreRead
                needsContinuation = needsContinuation || entry.needsMoreRead
                entry.size = bytes; entry.inode = inode; entry.mtime = mtime
                entries[path] = entry
            }
            var status = entry.state.status(session: path, agent: Self.agent(path), now: now, readable: entry.readable)
            // An unknown or unreadable log is useful evidence of uncertainty, not completion.
            if status.lastEventAt == nil { status.lastEventAt = log.mtime }
            statuses.append(status)
        }
        let active = statuses.filter { $0.phase.isWorking }
        let chosen = (active.isEmpty ? statuses : active).max {
            ($0.lastEventAt ?? .distantPast) < ($1.lastEventAt ?? .distantPast)
        }
        return SessionActivitySnapshot(selected: chosen, activeSessions: active.count,
            optimizing: active.contains { $0.optimizing }, planning: active.contains { $0.planning },
            recheckAt: (active.compactMap(\.recheckAt) + (needsContinuation ? [now.addingTimeInterval(1)] : [])).min())
    }

    private static func agent(_ path: String) -> String {
        path.contains("/.claude/") ? "Claude Code" : "Codex"
    }

    /// What Claude Code records for a slash command, a `!` command and their
    /// output. None of them says that the model was asked anything.
    private static func isCommandRecord(_ text: String) -> Bool {
        let text = text.drop { $0.isWhitespace }
        return ["<command-name>", "<command-message>", "<command-args>", "<local-command-",
                "<bash-input>", "<bash-stdout>", "<bash-stderr>"].contains { text.hasPrefix($0) }
    }

    @discardableResult
    static func consume(_ obj: [String: Any], state: inout SessionTurnState, now: Date) -> Bool {
        let type = obj["type"] as? String ?? ""
        let relevant = ["user", "assistant", "event_msg", "response_item"].contains(type)
        let payload = obj["payload"] as? [String: Any] ?? [:]
        if let cwd = (obj["cwd"] as? String) ?? (payload["cwd"] as? String), cwd.hasPrefix("/"),
           let timestamp = obj["timestamp"] as? String,
           let epoch = TimeKeys.epoch(fromISO8601: timestamp),
           epoch <= now.timeIntervalSince1970 + 300,
           epoch >= (state.lastEventAt?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude) {
            state.project = (cwd as NSString).lastPathComponent
        }
        guard relevant else { return true }
        guard let timestamp = obj["timestamp"] as? String,
              let epoch = TimeKeys.epoch(fromISO8601: timestamp),
              epoch <= now.timeIntervalSince1970 + 300 else { return false }
        let at = Date(timeIntervalSince1970: epoch)
        if type == "event_msg" {
            switch payload["type"] as? String {
            case "task_started", "turn_started", "user_message": state.apply(.started, at: at, now: now)
            case "task_complete", "turn_completed": state.apply(.ended, at: at, now: now)
            case "turn_aborted", "turn_interrupted", "task_failed", "shutdown": state.apply(.interrupted, at: at, now: now)
            case "agent_message", "agent_reasoning": state.apply(.activity, at: at, now: now)
            default: break
            }
            return true
        }
        if type == "response_item" {
            let kind = payload["type"] as? String ?? ""
            if let id = payload["call_id"] as? String {
                if ["function_call", "custom_tool_call", "tool_search_call"].contains(kind) {
                    state.apply(.toolStarted(id, payload["name"] as? String ?? ""), at: at, now: now)
                } else if ["function_call_output", "custom_tool_call_output", "tool_search_output"].contains(kind) {
                    state.apply(.toolFinished(id), at: at, now: now)
                }
            } else if kind == "message" {
                if payload["role"] as? String == "user" { state.apply(.started, at: at, now: now) }
                else if payload["role"] as? String == "assistant" {
                    state.apply(payload["phase"] as? String == "final_answer" ? .ended : .activity, at: at, now: now)
                }
            } else if kind == "reasoning" { state.apply(.activity, at: at, now: now) }
            return true
        }
        guard let message = obj["message"] as? [String: Any] else { return false }
        let blocks = message["content"] as? [[String: Any]] ?? []
        let firstText = (message["content"] as? String)
            ?? blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String ?? ""
        if type == "user", firstText.hasPrefix("[Request interrupted by user") {
            state.apply(.interrupted, at: at, now: now); return true
        }
        if type == "user", obj["isCompactSummary"] as? Bool == true || isCommandRecord(firstText) {
            state.apply(.command, at: at, now: now); return true
        }
        if type == "user", obj["isMeta"] as? Bool != true,
           !blocks.contains(where: { $0["type"] as? String == "tool_result" }),
           !firstText.isEmpty {
            state.apply(.started, at: at, now: now)
        } else if type == "assistant" { state.apply(.activity, at: at, now: now) }
        for block in blocks {
            if block["type"] as? String == "tool_use", let id = block["id"] as? String {
                state.apply(.toolStarted(id, block["name"] as? String ?? ""), at: at, now: now)
            } else if block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String {
                state.apply(.toolFinished(id), at: at, now: now)
            }
        }
        if type == "assistant" {
            switch message["stop_reason"] as? String {
            case "end_turn", "stop_sequence": state.apply(.ended, at: at, now: now)
            case "max_tokens": state.apply(.interrupted, at: at, now: now)
            default: break
            }
        }
        return true
    }
}
