import Foundation

/// Delivery histories for the conversations sharing one MCP process.
///
/// A host may route several contexts through one server: Claude Code runs its
/// subagents on the parent's connection, and `/clear` or compaction keeps the
/// process while the model loses earlier tool results. A body may therefore be
/// elided only for a caller that proves it received the earlier response, by
/// returning that response's receipt. No receipt, an unknown or expired one, a
/// model that counts text differently or `fresh` starts a new history, so the
/// worst case is a resend, never code withheld from a context that never saw it.
public final class DeliveryLanes: @unchecked Sendable {
    private struct Lane { let memory: SessionMemory; var model: String?; var used: Date }
    private var lanes: [String: Lane] = [:]
    private let lock = NSLock()
    private let limit: Int
    public let ttl: TimeInterval

    public init(limit: Int = 32, ttl: TimeInterval = 15 * 60) {
        self.limit = max(1, limit)
        self.ttl = ttl
    }

    /// The history to deliver against, and the receipt that continues it.
    /// `continued` is true only when the supplied receipt named a live history
    /// for this model, so bodies delivered earlier can be elided.
    public func resolve(receipt: String?, model: String?, fresh: Bool = false,
                        now: Date = Date()) -> (receipt: String, memory: SessionMemory, continued: Bool) {
        lock.lock(); defer { lock.unlock() }
        lanes = lanes.filter { let age = now.timeIntervalSince($0.value.used); return age >= 0 && age <= ttl }
        if !fresh, let receipt, var lane = lanes[receipt], Self.sameReader(lane.model, model) {
            lane.used = now
            // Once a history has a named model, a later ID is compared with that.
            if model?.isEmpty == false { lane.model = model }
            lanes[receipt] = lane
            return (receipt, lane.memory, true)
        }
        if lanes.count >= limit, let oldest = lanes.min(by: { $0.value.used < $1.value.used })?.key {
            lanes.removeValue(forKey: oldest)
        }
        var id = Self.newReceipt()
        while lanes[id] != nil { id = Self.newReceipt() }
        let lane = Lane(memory: SessionMemory(ttl: ttl), model: model, used: now)
        lanes[id] = lane
        return (id, lane.memory, false)
    }

    /// Whether two calls' models count delivered text the same way, so a
    /// history built for one still holds for the other: the same model
    /// written two ways (`…-5-5`, `…-5-5[1m]`), or two models with one
    /// counting profile. A call that named no model continues only into an
    /// ID this build does not recognize, or back from one (both are counted
    /// with the fallback profile). Learning a recognized model between two
    /// calls (none, then the session's ID) changes how the budget is counted
    /// and starts a new history. Two different IDs that are both
    /// unrecognized may be different tokenizers behind the same fallback
    /// profile, so they stay a model change.
    static func sameReader(_ earlier: String?, _ later: String?) -> Bool {
        if earlier == later { return true }
        let profile = TokenCountingProfile.resolve(model: earlier)
        guard profile == TokenCountingProfile.resolve(model: later) else { return false }
        return profile != .multilingual || earlier?.isEmpty != false || later?.isEmpty != false
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return lanes.count
    }

    /// Short, unguessable enough that one context cannot hit another's by chance.
    /// Letters only, so every receipt line costs the same estimated tokens.
    static func newReceipt() -> String {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz")
        return String((0..<10).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }
}
