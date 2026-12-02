import Foundation
import Testing
@testable import ContextOSCore

@Suite("Secret masking in delivered code and stored queries")
struct SecretMaskingDeliveryTests {
    // Synthetic values assembled at runtime; no secret-shaped literal is committed.
    private let aws = "AK" + "IA" + String(repeating: "Z7", count: 8)
    private let github = "gh" + "p_" + String(repeating: "a1", count: 18)
    private let pemBody = (0..<20).map { String(repeating: "Ab\($0 % 10)+", count: 16) }

    private func project(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-secret-\(UUID())")
        for (path, body) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    private var keySource: String {
        (["def load_key():", "    aws = \"\(aws)\"", "    return \"\"\"", "-----BEGIN " + "PRIVATE KEY-----"]
            + pemBody + ["-----END " + "PRIVATE KEY-----", "\"\"\"", ""]).joined(separator: "\n")
    }

    @Test("bundle masks values, keeps line count and adds one notice")
    func bundleMasksAndNotes() throws {
        let root = try project(["keys.py": keySource])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService(useGitSignals: false)
        let result = try service.optimizedBundle(query: "load_key keys.py", projectRoot: root, tokenBudget: 8000)
        #expect(result.selection.included.map(\.path) == ["keys.py"])
        #expect(!result.bundle.contains(aws))
        #expect(!pemBody.contains { result.bundle.contains($0) })
        #expect(result.bundle.components(separatedBy: SecretMasker.notice(count: 2)).count == 2)
        #expect(result.bundle.contains("    aws = \"\(SecretMasker.marker)\""))
        #expect(result.bundle.contains("-----BEGIN " + "PRIVATE KEY-----"))
        // Notice and header lines aside, the delivered body keeps every source line.
        let masked = SecretMasker.mask(keySource).text
        #expect(masked.components(separatedBy: "\n").count == keySource.components(separatedBy: "\n").count)
        #expect(result.bundle.contains(masked))
    }

    @Test("token estimate and budget fitting use the masked text")
    func budgetUsesMaskedText() throws {
        let root = try project(["keys.py": keySource])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService(useGitSignals: false)
        let estimator = service.optimizer.estimator
        let roomy = try service.optimizedBundle(query: "keys.py", projectRoot: root, tokenBudget: 8000)
        #expect(roomy.selection.included.first?.estimatedTokens == estimator.estimate(text: roomy.bundle))
        #expect(roomy.deliveredTokens == estimator.estimate(text: roomy.bundle))
        // The unmasked file would not fit this budget; the masked one does.
        let budget = roomy.deliveredTokens
        #expect(estimator.estimate(text: "// ===== FILE: keys.py =====\n" + keySource + "\n") > budget)
        let tight = try service.optimizedBundle(query: "keys.py", projectRoot: root, tokenBudget: budget)
        #expect(tight.selection.omissions.isEmpty)
        #expect(tight.bundle == roomy.bundle)
    }

    @Test("session dedup hashes the masked body consistently")
    func dedupStable() throws {
        let root = try project(["keys.py": keySource])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService(useGitSignals: false)
        let memory = SessionMemory()
        let first = try service.optimizedBundle(query: "keys.py", projectRoot: root, tokenBudget: 8000, memory: memory)
        #expect(first.skippedUnchanged == 0 && first.bundle.contains(SecretMasker.marker))
        let second = try service.optimizedBundle(query: "keys.py", projectRoot: root, tokenBudget: 8000, memory: memory)
        #expect(second.skippedUnchanged == 1)
        #expect(!second.bundle.contains(aws))
    }

    @Test("stored query is masked along with sensitive file references")
    func storedQueryMasked() throws {
        let store = try UsageStore(path: ":memory:")
        try store.record(UsageEvent(project: "/audit/project", query: "why does \(github) fail with \(aws) in .env",
                                    selectedTokens: 1, fullTokens: 10, contextScore: 1, fileCount: 1))
        let query = try #require(store.recentEvents(limit: 1).first?.query)
        #expect(!query.contains(github) && !query.contains(aws))
        #expect(query == "why does \(SecretMasker.marker) fail with \(SecretMasker.marker) in [민감 파일]")
    }
}
