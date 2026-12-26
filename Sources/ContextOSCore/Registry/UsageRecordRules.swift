import Foundation
import CoreFoundation
import ContextOSUsage

/// One token counter as it appears on a log line.
enum UsageCounter: Equatable, Sendable {
    case absent, invalid, value(Int64)

    var orZero: Int64 { if case .value(let v) = self { v } else { 0 } }
    var isInvalid: Bool { self == .invalid }

    /// From a `JSONSerialization` value: a JSON integer of zero or more.
    init(json raw: Any?) {
        guard let raw, !(raw is NSNull) else { self = .absent; return }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let value = Int64(number.stringValue), value >= 0 else { self = .invalid; return }
        self = .value(value)
    }
}

/// The token counters of one `usage` block, read the same way whichever
/// reader found it. Unknown keys (reasoning, cache-write, ...) are ignored.
struct UsageCounters: Decodable, Equatable, Sendable {
    var input = UsageCounter.absent
    var output = UsageCounter.absent
    var cacheRead = UsageCounter.absent
    var cacheCreation = UsageCounter.absent
    var cachedInput = UsageCounter.absent
    var total = UsageCounter.absent
    /// `usage` was present but not an object.
    var malformed = false

    static let malformedBlock = UsageCounters(malformed: true)

    init(input: UsageCounter = .absent, output: UsageCounter = .absent, cacheRead: UsageCounter = .absent,
         cacheCreation: UsageCounter = .absent, cachedInput: UsageCounter = .absent,
         total: UsageCounter = .absent, malformed: Bool = false) {
        self.input = input; self.output = output; self.cacheRead = cacheRead
        self.cacheCreation = cacheCreation; self.cachedInput = cachedInput; self.total = total
        self.malformed = malformed
    }

    /// From a `JSONSerialization` value. Nil when there is no usage block.
    init?(json raw: Any?) {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let usage = raw as? [String: Any] else { self = .malformedBlock; return }
        self.init(input: .init(json: usage["input_tokens"]), output: .init(json: usage["output_tokens"]),
                  cacheRead: .init(json: usage["cache_read_input_tokens"]),
                  cacheCreation: .init(json: usage["cache_creation_input_tokens"]),
                  cachedInput: .init(json: usage["cached_input_tokens"]),
                  total: .init(json: usage["total_tokens"]))
    }

    private enum Keys: String, CodingKey {
        case input_tokens, output_tokens, cache_read_input_tokens, cache_creation_input_tokens,
             cached_input_tokens, total_tokens
    }

    /// Never throws for a bad counter: the shared rule decides what it means.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        func field(_ key: Keys) -> UsageCounter {
            guard c.contains(key) else { return .absent }
            if (try? c.decodeNil(forKey: key)) == true { return .absent }
            guard let value = try? c.decode(Int64.self, forKey: key), value >= 0 else { return .invalid }
            return .value(value)
        }
        self.init(input: field(.input_tokens), output: field(.output_tokens),
                  cacheRead: field(.cache_read_input_tokens), cacheCreation: field(.cache_creation_input_tokens),
                  cachedInput: field(.cached_input_tokens), total: field(.total_tokens))
    }
}

/// The one rule both usage readers (all-time `AgentSessionReader` and the
/// seven-day `ConcurrentUsageReader`) apply to a single log line: which
/// counters make its tokens, which key it is de-duplicated under, and whether
/// it is valid at all. A line rejected here is a failed usage line, which the
/// readers count for `UsageFormatHealth` rather than dropping silently.
///
/// De-duplication across lines and files is the readers' job, with the same
/// keys: a Claude message counts once across every transcript (its largest
/// streamed total), a Codex request once across every rollout.
enum UsageRecordRules {
    static let maximumIDBytes = 128
    static let maximumTimestampBytes = 64

    enum Verdict: Equatable {
        /// `key` identifies the record across files; `tokens` may be zero.
        case counted(key: String, tokens: Int64, epoch: Double)
        /// Looked like a usage record but cannot be interpreted.
        case invalid
        /// A request record without the ids this version understands.
        case unsupported
    }

    static func epoch(_ stamp: String?) -> Double? {
        guard let stamp, stamp.utf8.count <= maximumTimestampBytes else { return nil }
        return TimeKeys.epoch(fromISO8601: stamp)
    }

    private static func validID(_ id: String?) -> String? {
        guard let id, !id.isEmpty, id.utf8.count <= maximumIDBytes else { return nil }
        return id
    }

    /// A Claude Code assistant message's `usage`. Needs the message id, a
    /// timestamp and both `input_tokens` and `output_tokens`; the two cache
    /// counters count as zero when absent. Lines with no message id are not
    /// counted: one reply is written as several lines (one per content block)
    /// that share only that id, so any other key would count it repeatedly.
    static func claude(messageID: String?, usage: UsageCounters, timestamp: String?) -> Verdict {
        guard !usage.malformed,
              case .value(let input) = usage.input, case .value(let output) = usage.output,
              !usage.cacheRead.isInvalid, !usage.cacheCreation.isInvalid,
              let id = validID(messageID), let epoch = epoch(timestamp) else { return .invalid }
        let tokens = [input, output, usage.cacheRead.orZero, usage.cacheCreation.orZero]
            .reduce(0, UsageNumbers.add)
        return .counted(key: "message:" + id, tokens: tokens, epoch: epoch)
    }

    /// A Codex `token_usage_record`. `total_tokens` already includes cached
    /// input and reasoning, so it is the figure; every other known counter
    /// only has to be well-formed.
    static func codexRequest(responseID: String?, threadID: String?, usage: UsageCounters?,
                             timestamp: String?) -> Verdict {
        guard let response = validID(responseID), validID(threadID) != nil else { return .unsupported }
        guard let usage, wellFormed(usage), case .value(let total) = usage.total,
              let epoch = epoch(timestamp) else { return .invalid }
        return .counted(key: "response:" + response, tokens: total, epoch: epoch)
    }

    /// A legacy Codex `token_count` event's cumulative `total_token_usage`.
    /// Nil when it cannot be interpreted.
    static func codexCumulative(usage: UsageCounters, timestamp: String?) -> (total: Int64, epoch: Double)? {
        guard wellFormed(usage), case .value(let total) = usage.total, let epoch = epoch(timestamp) else { return nil }
        return (total, epoch)
    }

    private static func wellFormed(_ usage: UsageCounters) -> Bool {
        !usage.malformed && ![usage.input, usage.output, usage.cacheRead, usage.cacheCreation,
                              usage.cachedInput, usage.total].contains(.invalid)
    }

    /// Record types that never report tokens, however long they are.
    private static let claudeWithoutUsage: Set<String> = ["user", "attachment", "system", "queue-operation",
        "file-history-snapshot", "file-history-delta", "api-request-blob"]
    private static let codexWithoutUsage: Set<String> = ["response_item", "world_state", "compacted",
        "inter_agent_communication_metadata"]

    /// Whether a line skipped for its length may have been a usage record,
    /// judged by the type at its start. An unknown type may be one.
    static func mayCarryUsage(oversized prefix: UnsafeRawBufferPointer, claude: Bool) -> Bool {
        guard let type = LineReader.envelopeType(in: prefix) else { return true }
        return !(claude ? claudeWithoutUsage : codexWithoutUsage).contains(type)
    }

    /// FNV-1a. Unlike `Hasher` it gives the same value on every launch.
    static func stableHash(_ text: String) -> UInt64 {
        var text = text
        return text.withUTF8 { stableHash(UnsafeRawBufferPointer($0)) }
    }
    static func stableHash(_ bytes: UnsafeRawBufferPointer, seed: UInt64 = 0xcbf2_9ce4_8422_2325) -> UInt64 {
        bytes.reduce(seed) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
    }

    /// Raw-byte markers of a line that may carry usage. A line that fails to
    /// parse at all is a failed usage line only when it holds one of these.
    static let claudeUsageMarkers = ["\"usage\""]
    static let codexUsageMarkers = ["token_count", "token_usage_record"]
}
