import Foundation

/// One line to the user, never to the model, when a Claude Code conversation
/// has grown so long that every request re-sends a large context.
///
/// Over 21 days of sessions on one Mac (2026-11-28 to 12-18, 15,700 requests)
/// re-reading the accumulated conversation was 66% of the cost, and requests
/// whose prompt was over 200K tokens were 50% of the requests and 62% of the
/// cost. No hint can reach that: only the user clearing or compacting does.
/// The line goes out as the hook's `systemMessage`, which Claude Code shows
/// to the user and does not send to the model (checked 2026-12-19), so the
/// notice itself costs no tokens. On unless the user turns it off; anything
/// unexpected means no notice.
public enum LongSessionNotice {
    /// The first notice, and the distance to each later one.
    public static let stepTokens = 200_000
    /// The last request is normally within tens of kilobytes of the end; a
    /// single tool result line can be over 100 KB.
    static let tailBytes = 512 * 1024
    static let maximumSessions = 64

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
    /// at 400K and so on; after a compaction the steps start over.
    public static func lineOnce(hookInput: [String: Any], state: URL = stateURL(), flag: URL = flagURL(),
                                now: Date = Date()) -> String? {
        guard isEnabled(flag: flag), HookClient(hookInput: hookInput) == .claudeCode,
              let session = hookInput["session_id"] as? String, !session.isEmpty, session.count <= 128,
              let path = hookInput["transcript_path"] as? String,
              let tokens = lastPromptTokens(transcript: URL(fileURLWithPath: path)) else { return nil }
        let step = tokens / stepTokens
        var records = load(state)
        let told = records.first(where: { $0.session == session })?.step ?? 0
        guard step != told else { return nil }
        // Smaller than what was told: the conversation was compacted, so the
        // next crossing is news again. Recorded without a notice.
        records.removeAll { $0.session == session }
        if step > 0 { records.append(Record(session: session, step: step, at: now.timeIntervalSince1970)) }
        save(Array(records.suffix(maximumSessions)), to: state)
        return step > told ? line(tokens: tokens) : nil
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
    public static func lastPromptTokens(transcript: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: transcript) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        let start = end > UInt64(tailBytes) ? end - UInt64(tailBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        // A tail that starts mid-file starts mid-line.
        if start > 0, !lines.isEmpty { lines.removeFirst() }
        for line in lines.reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if object["subtype"] as? String == "compact_boundary" || object["isCompactSummary"] as? Bool == true { return nil }
            // A subagent's requests are its own conversation.
            guard object["type"] as? String == "assistant", object["isSidechain"] as? Bool != true,
                  let usage = (object["message"] as? [String: Any])?["usage"] as? [String: Any] else { continue }
            let total = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
                .reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
            // An error placeholder carries zero usage: keep looking.
            if total > 0 { return total }
        }
        return nil
    }

    private struct Record: Codable {
        let session: String
        let step: Int
        let at: Double
    }

    private static func load(_ url: URL) -> [Record] {
        guard let data = try? Data(contentsOf: url), data.count <= 64 * 1024,
              let records = try? JSONDecoder().decode([Record].self, from: data) else { return [] }
        return records
    }

    /// Best effort: two sessions writing at once can lose one record, which
    /// at worst repeats one notice.
    private static func save(_ records: [Record], to url: URL) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
