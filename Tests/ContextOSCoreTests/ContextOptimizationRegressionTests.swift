import Foundation
import Testing
@testable import ContextOSCore

@Suite("Context optimization audit regressions")
struct ContextOptimizationRegressionTests {
    private func project(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-quality-\(UUID())")
        for (path, source) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try source.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }
    private let service = ContextService(useGitSignals: false)

    @Test("Python wildcard imports retain implementations and transitive re-exports")
    func pythonWildcard() throws {
        let root = try project([
            "entry.py": "from helpers import *\ndef login(value):\n    return verify(value)\n",
            "helpers.py": "from policy import verify\n__all__ = ['verify']\n",
            "policy.py": "def verify(value):\n    return value + 'REQUIRED_HELPER'\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "login", projectRoot: root, tokenBudget: 8000)
        #expect(result.bundle.contains("REQUIRED_HELPER"))
        #expect(result.bundle.contains("__all__ = ['verify']"))
        #expect(result.selection.omissions.isEmpty)
    }

    @Test("CommonJS bindings retain the required implementation", arguments: [
        "const { verify } = require('./helpers');\nfunction login(value) { return verify(value); }",
        "const { verify: check } = require('./helpers');\nfunction login(value) { return check(value); }",
        "const helpers = require('./helpers');\nfunction login(value) { return helpers.verify(value); }",
        "const check = require('./helpers').verify;\nfunction login(value) { return check(value); }",
        "const {\n verify: check\n} = require('./helpers');\nfunction login(value) { return check(value); }"
    ])
    func commonJS(_ entry: String) throws {
        let root = try project([
            "entry.js": entry,
            "helpers.js": "function verify(value) { return value + 'REQUIRED_HELPER'; }\nmodule.exports = { verify };\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "login", projectRoot: root, tokenBudget: 8000)
        #expect(result.bundle.contains("REQUIRED_HELPER"))
        #expect(result.selection.omissions.isEmpty)
    }

    @Test("Unresolved dynamic CommonJS dependencies cannot claim completeness")
    func dynamicCommonJS() throws {
        let root = try project(["entry.js": "const check = require(modulePath);\nfunction login(value) { return check(value); }\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "login", projectRoot: root, tokenBudget: 8000)
        #expect(!result.selection.omissions.isEmpty)
        #expect(result.bundle.contains("탐색 미완료"))
        #expect(result.deliveredFullTokens == 0)
    }

    @Test("Required CommonJS implementations exceeding the budget are reported")
    func commonJSBudget() throws {
        let root = try project([
            "entry.js": "const { verify } = require('./helpers');\nfunction login(v) { return verify(v); }\n",
            "helpers.js": "function verify(v) { return '" + String(repeating: "REQUIRED_PAYLOAD", count: 200) + "'; }\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "login", projectRoot: root, tokenBudget: 120)
        #expect(!result.selection.omissions.isEmpty)
        #expect(result.selection.omissions.joined().contains("helpers.js"))
        #expect(result.deliveredFullTokens == 0)
        #expect(result.deliveredTokens <= 120)
    }

    @Test("CommonJS ignores unused imports and require text in literals and comments")
    func unusedCommonJS() throws {
        let root = try project([
            "entry.js": "// const fake = require('./missing');\nconst message = \"require('./missing')\";\nconst { unused } = require('./noise');\nfunction login() { return true; }\n",
            "noise.js": "function unused() { return 'WRONG_HELPER'; }\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "login", projectRoot: root, tokenBudget: 8000)
        #expect(!result.bundle.contains("WRONG_HELPER"))
        #expect(result.selection.omissions.isEmpty)
    }

    @Test("Swift typed parameters retain the receiver implementation", arguments: [
        "func completePurchase(gateway: PaymentGateway) { gateway.authorize(amount: 1250) }",
        "func completePurchase(using gateway: PaymentGateway) { gateway.authorize(amount: 1250) }",
        "func completePurchase(_ gateway: PaymentGateway, completion: (Bool) -> Void) { gateway.authorize(amount: 1250) }",
        "func completePurchase(completion: (Bool) -> Void, gateway: PaymentGateway) { gateway.authorize(amount: 1250) }"
    ])
    func swiftParameters(_ caller: String) throws {
        let root = try project([
            "Purchase.swift": caller,
            "PaymentGateway.swift": "struct PaymentGateway {\n func authorize(amount: Int) { print(\"REQUIRED_AUTHORIZATION\") }\n}\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "completePurchase", projectRoot: root, tokenBudget: 8000)
        #expect(result.bundle.contains("REQUIRED_AUTHORIZATION"))
        #expect(result.selection.omissions.isEmpty)
    }

    @Test("Ambiguous receiver types report incomplete dependencies instead of guessing")
    func ambiguousSwiftReceiver() throws {
        let root = try project([
            "Purchase.swift": """
            func completePurchase(card: CardGateway, bank: BankGateway) {
                authorizeCard(gateway: card)
                authorizeBank(gateway: bank)
            }
            func authorizeCard(gateway: CardGateway) { gateway.authorize() }
            func authorizeBank(gateway: BankGateway) { gateway.authorize() }
            """,
            "CardGateway.swift": "struct CardGateway {\n func authorize() { print(\"REQUIRED_CARD\") }\n}\n",
            "BankGateway.swift": "struct BankGateway {\n func authorize() { print(\"REQUIRED_BANK\") }\n}\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "completePurchase", projectRoot: root, tokenBudget: 8000)
        #expect(result.selection.omissions.joined().contains("동명 수신자 타입 확인 필요"))
        #expect(result.bundle.contains("탐색 미완료"))
        #expect(result.deliveredFullTokens == 0)
    }

    @Test("An exact file/function scope does not buy unrelated code with spare budget")
    func exactScope() throws {
        var files = ["SessionMemory.swift": "struct SessionMemory {\n func isUnchanged() -> Bool { return true }\n}\n"]
        for i in 0..<15 {
            files["SessionOther\(i).swift"] = "func sessionMemoryOther\(i)() { print(\"WRONG_PADDING\") }\n"
        }
        let root = try project(files)
        defer { try? FileManager.default.removeItem(at: root) }
        for query in ["SessionMemory.isUnchanged in SessionMemory.swift", "SessionMemory.isUnchanged"] {
            let result = try service.optimizedBundle(query: query, projectRoot: root, tokenBudget: 8000)
            #expect(result.selection.included.map(\.path) == ["SessionMemory.swift"])
            #expect(!result.bundle.contains("WRONG_PADDING"))
            #expect(!result.bundle.contains("SessionOther"))
            #expect(result.deliveredTokens < 100)
            #expect(result.selection.omissions.isEmpty)
        }
    }

    @Test("Natural language optimization intent selects the optimizer before dashboard vocabulary", arguments: [
        "컨텍스트 최적화 기능이 필요한 코드를 유지하면서 토큰을 얼마나 줄이는지 확인",
        "Check context optimization effectiveness preserving required code while reducing tokens"
    ])
    func naturalIntent(_ query: String) throws {
        var files = [
            "Sources/ContextCore/ContextOptimizer.swift": "struct ContextOptimizer {\n func selectContext() -> String { return \"REQUIRED_OPTIMIZER\" }\n}\n",
            "Sources/ContextApp/Dashboard.swift": "func completeOptimization() { print(\"WRONG_DASHBOARD\") }\n",
            "Sources/ContextApp/TokenUsage.swift": "func checkRequiredTokens() { print(\"WRONG_USAGE\") }\n"
        ]
        for i in 0..<12 { files["Sources/ContextApp/Noise\(i).swift"] = "func unrelated\(i)() {}\n" }
        let root = try project(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: query, projectRoot: root, tokenBudget: 8000)
        #expect(result.selection.included.first?.path == "Sources/ContextCore/ContextOptimizer.swift")
        #expect(result.bundle.contains("REQUIRED_OPTIMIZER"))
    }
}
