import Foundation

/// One line to the user, never to the model, when a Claude Code or Codex
/// conversation has grown so long that every request re-sends a large context.
///
/// Over 21 days of sessions on one Mac (2026-11-28 to 12-18, 15,700 requests)
/// re-reading the accumulated conversation was 66% of the cost, and requests
/// whose prompt was over 200K tokens were 50% of the requests and 62% of the
/// cost. No hint can reach that: only the user clearing or compacting does.
/// The line goes out as the hook's `systemMessage`, which Claude Code shows
/// to the user and does not send to the model (checked 2026-12-19), so the
/// notice itself costs no tokens. Codex (0.172.0) shows the same field as a
/// dimmed `↳ Hook ·` line and does not send it to the model either
/// (`codex-rs` `HookUniversalOutputWire`, `tui/src/history_cell/hook_cell.rs`),
/// and has the same `/clear` and `/compact`. On unless the user turns it off;
/// anything unexpected means no notice.
public enum LongSessionNotice {
    /// The first notice, and the distance to each later one.
    public static let stepTokens = 200_000
    /// The last request is normally within tens of kilobytes of the end; a
    /// single tool result line can be over 100 KB.
    static let tailBytes = 512 * 1024
    static let maximumSessions = 64
    /// No request is this large. A bigger number is a damaged line, not a size.
    static let maximumPromptTokens = 10_000_000

    /// Its presence turns the notice off.
    public static func flagURL() -> URL {
        UsageStore.defaultURL().deletingLastPathComponent().appendingPathComponent("long-session-notice-off")
    }

    /// Which step each recent session was last told about.
    public static func stateURL() -> URL {
        UsageStore.defaultURL().deletingLastPathComponent().appendingPathComponent("long-session-notices.json")
    }

    public static func isEnabled(flag: URL = flagURL()) -> Bool {
        !FileManager.default.fileExists(atPath: flag.path)
    }

    public static func setEnabled(_ enabled: Bool, flag: URL = flagURL()) throws {
        if !enabled {
            try FileManager.default.createDirectory(at: flag.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: flag)
        } else if !isEnabled(flag: flag) {
            try FileManager.default.removeItem(at: flag)
        }
    }

    /// The notice for this prompt, or nil. Said once per step: at 200K, then
    /// at 400K and so on; after a compaction the steps start over. Said only
    /// when the step could be recorded, or it would be said on every prompt.
    public static func lineOnce(hookInput: [String: Any], state: URL = stateURL(), flag: URL = flagURL(),
                                now: Date = Date()) -> String? {
        guard isEnabled(flag: flag),
              let session = hookInput["session_id"] as? String, !session.isEmpty, session.count <= 128,
              let path = hookInput["transcript_path"] as? String else { return nil }
        let transcript = URL(fileURLWithPath: path)
        let latest = scan(transcript, codex: HookClient(hookInput: hookInput) == .codex)
        var records = load(state)
        let record = records.first { $0.session == session }
        // Compacted since the last notice, even when the size has already
        // grown back past what the check below would call a compaction.
        let startsOver = record.map { told in latest.compactedAt.map { $0 > told.at } ?? latest.endsCompacted } ?? false
        let told = startsOver ? 0 : record?.step ?? 0
        let step = (latest.tokens ?? 0) / stepTokens
        // Well below what was told: the conversation was compacted, so the
        // next crossing is news again; recorded without a notice. A size that
        // only dips under the line it crossed (a request can be a little
        // smaller than the one before) is not, or each dip would repeat it.
        guard startsOver || latest.tokens.map({ step > told || $0 <= told * stepTokens - stepTokens / 4 }) == true else { return nil }
        records.removeAll { $0.session == session }
        if step > 0 { records.append(Record(session: session, step: step, at: now.timeIntervalSince1970)) }
        guard save(Array(records.suffix(maximumSessions)), to: state), step > told, let tokens = latest.tokens else { return nil }
        return line(tokens: tokens)
    }

    public static func line(tokens: Int) -> String {
        let tenThousands = Int((Double(tokens) / 10_000).rounded())
        return "ContextOS: 이 대화는 요청마다 약 \(tenThousands)만 토큰을 다시 보내요. "
            + "작업이 바뀌면 /clear, 이어 가려면 /compact 하면 덜 들어요."
    }

    /// The prompt size of the conversation's latest request (new input plus
    /// cache writes and reads), from the end of its transcript. Nil when the
    /// end holds none, or when a compaction came after it: the next request
    /// is then far smaller than the last one recorded.
    public static func lastPromptTokens(transcript: URL) -> Int? { scan(transcript, codex: false).tokens }

    /// The same for a Codex rollout: the input of the latest request, from the
    /// last `token_count` event (`info.last_token_usage.input_tokens`, which
    /// includes cached input). Nil after a compaction, or without one.
    public static func lastCodexPromptTokens(rollout: URL) -> Int? { scan(rollout, codex: true).tokens }

    /// What the end of a transcript says: the latest request's size, unknown
    /// when a compaction came after it (`endsCompacted`), and the time of the
    /// latest compaction in that part of the file.
    private struct Latest {
        var tokens: Int?
        var endsCompacted = false
        var compactedAt: Double?
    }

    private static func scan(_ url: URL, codex: Bool) -> Latest {
        var latest = Latest()
        guard let lines = tailLines(url) else { return latest }
        let marker = Data("compact".utf8)
        for line in lines.reversed() {
            // Once the size is known only a compaction before it is of interest.
            if latest.tokens != nil, line.range(of: marker) == nil { continue }
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if codex ? isCodexCompaction(object) : isCompaction(object) {
                latest.endsCompacted = latest.tokens == nil
                latest.compactedAt = (object["timestamp"] as? String).flatMap(TimeKeys.epoch(fromISO8601:))
                return latest
            }
            guard latest.tokens == nil, let tokens = codex ? codexRequestTokens(object) : requestTokens(object) else { continue }
            // A damaged number: the size is unknown, not the one before it.
            guard tokens >= 0 else { return latest }
            // An error placeholder carries zero usage: keep looking.
            if tokens > 0 { latest.tokens = tokens }
        }
        return latest
    }

    private static func isCompaction(_ object: [String: Any]) -> Bool {
        object["subtype"] as? String == "compact_boundary" || object["isCompactSummary"] as? Bool == true
    }

    private static func isCodexCompaction(_ object: [String: Any]) -> Bool {
        object["type"] as? String == "compacted" || (object["type"] as? String == "event_msg"
            && (object["payload"] as? [String: Any])?["type"] as? String == "context_compacted")
    }

    /// Nil when the line is not a request of the conversation itself (a
    /// subagent's requests are its own); negative when its numbers are damaged.
    private static func requestTokens(_ object: [String: Any]) -> Int? {
        guard object["type"] as? String == "assistant", object["isSidechain"] as? Bool != true,
              let usage = (object["message"] as? [String: Any])?["usage"] as? [String: Any] else { return nil }
        let parts = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
            .map { (usage[$0] as? NSNumber)?.intValue ?? 0 }
        return parts.allSatisfy { (0...maximumPromptTokens).contains($0) } ? parts.reduce(0, +) : -1
    }

    private static func codexRequestTokens(_ object: [String: Any]) -> Int? {
        let payload = object["payload"] as? [String: Any]
        guard object["type"] as? String == "event_msg", payload?["type"] as? String == "token_count",
              let usage = (payload?["info"] as? [String: Any])?["last_token_usage"] as? [String: Any],
              let input = (usage["input_tokens"] as? NSNumber)?.intValue else { return nil }
        return (0...maximumPromptTokens).contains(input) ? input : -1
    }

    /// Whole lines in the last `tailBytes` of a regular file: a pipe or a
    /// device would never end, and a tail that starts mid-file starts mid-line.
    private static func tailLines(_ url: URL) -> [Data.SubSequence]? {
        guard isFile(url), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        let start = end > UInt64(tailBytes) ? end - UInt64(tailBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.read(upToCount: tailBytes) else { return nil }
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        if start > 0, !lines.isEmpty { lines.removeFirst() }
        return lines
    }

    private static func isFile(_ url: URL) -> Bool {
        (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }

    private struct Record: Codable {
        let session: String
        let step: Int
        let at: Double
    }

    private static func load(_ url: URL) -> [Record] {
        guard isFile(url), let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 64 * 1024,
              let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([Record].self, from: data) else { return [] }
        return records
    }

    /// Best effort: two sessions writing at once can lose one record, which
    /// at worst repeats one notice. False when nothing was written.
    private static func save(_ records: [Record], to url: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(records) else { return false }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: url, options: .atomic)) != nil
    }
}
