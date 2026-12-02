import Foundation
import Testing
@testable import ContextOSCore

@Suite("Delivery lanes")
struct DeliveryLanesTests {
    @Test("Only the receipt holder continues a history")
    func receiptContinuesHistory() {
        let lanes = DeliveryLanes()
        let parent = lanes.resolve(receipt: nil, model: "m")
        parent.memory.markServed(project: "p", path: "a.swift", bodyHash: "h")
        let resumed = lanes.resolve(receipt: parent.receipt, model: "m")
        #expect(resumed.receipt == parent.receipt)
        #expect(resumed.memory.isUnchanged(project: "p", path: "a.swift", bodyHash: "h"))
        // Only the call that handed back a live receipt counts as continued.
        #expect(!parent.continued && resumed.continued)
        // A subagent or a cleared conversation on the same process has no receipt.
        let other = lanes.resolve(receipt: nil, model: "m")
        #expect(other.receipt != parent.receipt)
        #expect(!other.memory.isUnchanged(project: "p", path: "a.swift", bodyHash: "h"))
        #expect(!other.continued)
    }

    @Test("Unknown receipts, model changes and fresh start new histories")
    func newHistories() {
        let lanes = DeliveryLanes()
        let first = lanes.resolve(receipt: nil, model: "m")
        first.memory.markServed(project: "p", path: "a.swift", bodyHash: "h")
        for next in [lanes.resolve(receipt: "unknown", model: "m"),
                     lanes.resolve(receipt: first.receipt, model: "other"),
                     lanes.resolve(receipt: first.receipt, model: "m", fresh: true)] {
            #expect(next.receipt != first.receipt)
            #expect(!next.memory.isUnchanged(project: "p", path: "a.swift", bodyHash: "h"))
            #expect(!next.continued)
        }
    }

    @Test("Expired and least recently used lanes are dropped")
    func expiryAndLimit() {
        let start = Date(timeIntervalSince1970: 1_000)
        let lanes = DeliveryLanes(limit: 2, ttl: 60)
        let old = lanes.resolve(receipt: nil, model: nil, now: start)
        let expired = lanes.resolve(receipt: old.receipt, model: nil, now: start.addingTimeInterval(61))
        #expect(expired.receipt != old.receipt && !expired.continued)
        let a = lanes.resolve(receipt: nil, model: nil, now: start.addingTimeInterval(100))
        let b = lanes.resolve(receipt: nil, model: nil, now: start.addingTimeInterval(101))
        _ = lanes.resolve(receipt: a.receipt, model: nil, now: start.addingTimeInterval(102))
        _ = lanes.resolve(receipt: nil, model: nil, now: start.addingTimeInterval(103))
        #expect(lanes.count == 2)
        #expect(lanes.resolve(receipt: a.receipt, model: nil, now: start.addingTimeInterval(104)).receipt == a.receipt)
        #expect(lanes.resolve(receipt: b.receipt, model: nil, now: start.addingTimeInterval(105)).receipt != b.receipt)
    }

    @Test("Receipts have a fixed shape")
    func receiptShape() {
        let receipt = DeliveryLanes.newReceipt()
        #expect(receipt.count == 10)
        #expect(receipt.allSatisfy { $0.isLetter && $0.isLowercase })
    }

    @Test("Protocol negotiation echoes supported revisions and never invents one")
    func protocolNegotiation() {
        #expect(RuntimeContract.negotiatedProtocolVersion(requested: "2024-11-05") == "2024-11-05")
        #expect(RuntimeContract.negotiatedProtocolVersion(requested: "2025-06-18") == "2025-06-18")
        #expect(RuntimeContract.negotiatedProtocolVersion(requested: "2025-03-26") == "2024-11-05")
        #expect(RuntimeContract.negotiatedProtocolVersion(requested: "2099-01-01") == RuntimeContract.mcpProtocolVersion)
        #expect(RuntimeContract.negotiatedProtocolVersion(requested: "1999-01-01") == RuntimeContract.mcpProtocolVersion)
        #expect(RuntimeContract.negotiatedProtocolVersion(requested: nil) == RuntimeContract.mcpProtocolVersion)
    }

    @Test("The ASCII substring path answers exactly like String.contains")
    func asciiContains() {
        let words = ["", "a", "ab", "abc", "login", "loginsession", "session", "sess", "ion", "x", "로그인", "café", "e\u{301}"]
        for haystack in words { for needle in words {
            #expect(TextTokens.contains(haystack, needle) == haystack.contains(needle), "\(haystack) / \(needle)")
        } }
    }

    @Test("Score guidance names the weak half only")
    func scoreGuidance() {
        func file(_ score: Double) -> ScoredFile {
            ScoredFile(path: "f", language: .swift, score: score, estimatedTokens: 1, reasons: [])
        }
        #expect(ContextOptimizer.scoreGuidance(included: [file(5)], excluded: []) == nil)
        #expect(ContextOptimizer.scoreGuidance(included: [], excluded: [file(5)]) == nil)
        let budget = ContextOptimizer.scoreGuidance(included: [file(5)], excluded: [file(5), file(5)]) ?? ""
        #expect(budget.contains("token_budget") && !budget.contains("exact symbol"))
        let vague = ContextOptimizer.scoreGuidance(included: [file(1)], excluded: []) ?? ""
        #expect(vague.contains("exact symbol") && !vague.contains("token_budget"))
    }
}
