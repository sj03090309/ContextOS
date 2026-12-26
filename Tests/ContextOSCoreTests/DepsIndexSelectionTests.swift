import Foundation
import Testing
@testable import ContextOSCore

/// What is chosen for a request, and what the answer says about the rest.
@Suite("Selection: names, links, limits and notices")
struct DepsIndexSelectionTests {
    private let service = ContextService(useGitSignals: false)

    private func deliver(_ query: String, _ files: [String: String], budget: Int = 4000) throws -> (bundle: String, selection: ContextSelection) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-select-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, body) in files {
            let target = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: target, atomically: true, encoding: .utf8)
        }
        let result = try service.optimizedBundle(query: query, projectRoot: root, tokenBudget: budget)
        return (result.bundle, result.selection)
    }
    private func snapshot(_ files: [(path: String, symbols: [String], imports: [String])]) -> IndexSnapshot {
        var symbols: [Int64: [Symbol]] = [:], imports: [Int64: [ImportEdge]] = [:]
        let indexed = files.enumerated().map { index, file in
            symbols[Int64(index)] = file.symbols.map { Symbol(name: $0, kind: .function, line: 1) }
            imports[Int64(index)] = file.imports.map { ImportEdge(module: $0, line: 1) }
            return IndexedFile(id: Int64(index), relativePath: file.path, language: .python, byteSize: 100, lineCount: 5, contentHash: "", modifiedAt: 0)
        }
        return IndexSnapshot(files: indexed, symbolsByFile: symbols, importsByFile: imports)
    }

    @Test("a name made only of common words is found when it is written as code", arguments: ["`addFile`", "addFile(url) 을 고쳐줘"])
    func commonWords(query: String) throws {
        let noise = (0..<60).map { "\nfunction other\($0)() {\n  return 'NOISE';\n}\n" }.joined()
        let result = try deliver(query, ["src/store.js": "function addFile(url) { return 'REQUIRED_ADD'; }\n" + noise, "src/b.js": "function render() { return 1; }\n"])
        #expect(result.bundle.contains("REQUIRED_ADD") && !result.bundle.contains("NOISE"))
        #expect(result.selection.included.first?.path == "src/store.js")
    }

    @Test("a word inside a project name is not corrected into another one; a typo still is")
    func stems() {
        let vocabulary = ["ConnectionManager", "isConnected", "login"]
        let kept = QueryRefiner().refine("connect 문제", vocabulary: vocabulary)
        #expect(kept.corrections.isEmpty && kept.terms.contains("connect"))
        #expect(QueryRefiner().refine("logn", vocabulary: vocabulary).corrections == [.init(from: "logn", to: "login")])
    }

    @Test("around a file everything imports, ranking stays fast and names at most two links per file")
    func hub() throws {
        var files: [(path: String, symbols: [String], imports: [String])] = [("hub.py", ["shared"], [])]
        for i in 0..<3000 { files.append(("mod\(i).py", ["handler_\(i)"], ["hub"])) }
        let started = Date()
        let result = ContextOptimizer().selectContext(query: "handler", from: snapshot(files), tokenBudget: Int.max)
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(result.included.count == 3001)
        #expect(result.included.allSatisfy { $0.reasons.filter { $0.hasPrefix("linked via ") }.count <= 2 })
    }

    @Test("a long paste is ranked on a bounded number of words, code names first")
    func longQueries() {
        let paste = (0..<500).map { "word\(Character(UnicodeScalar(97 + $0 % 26)!))\(Character(UnicodeScalar(97 + $0 / 26)!))" }.joined(separator: " ")
        let result = ContextOptimizer().selectContext(query: paste + " `settle_invoice`", from: snapshot([("billing.py", ["settle_invoice"], [])]), tokenBudget: 1000)
        #expect(result.terms.count == ContextOptimizer.maxTerms)
        #expect(result.included.first?.path == "billing.py")
    }

    @Test("a file skipped as an alternative does not lower the score or ask for a larger budget")
    func alternatives() throws {
        var files: [String: String] = [:]
        for name in ["alpha", "beta", "gamma", "delta"] { files["src/\(name).py"] = "def invoice_\(name)():\n    return 1\n" }
        let selection = try deliver("invoice", files, budget: 200_000).selection
        #expect(selection.excluded.contains { $0.reasons.contains(ContextOptimizer.alternativeReason) })
        #expect(ContextOptimizer.scoreGuidance(included: selection.included, excluded: selection.excluded)?.contains("token_budget") != true)
        #expect(selection.contextScore == ContextOptimizer.contextScore(included: selection.included, excluded: []))
        // A file that did not fit still does.
        let missed = ScoredFile(path: "x", language: .python, score: 50, estimatedTokens: 1, reasons: [])
        #expect(ContextOptimizer.scoreGuidance(included: selection.included, excluded: [missed])?.contains("token_budget") == true)
    }

    @Test("an incomplete answer names what is missing, not what it delivered, and does not score 100")
    func missingNotice() throws {
        let result = try deliver("place_order", ["shop/order.py": "from .ghost import charge\n\ndef place_order():\n    return charge()\n", "shop/__init__.py": ""])
        let notice = try #require(result.bundle.split(separator: "\n").first { $0.contains("탐색 미완료") })
        #expect(notice.contains(".ghost") && !notice.contains("토큰 필요"))
        #expect(!result.selection.omissions.isEmpty && result.selection.contextScore < 100)
        let small = try deliver("place_order", [
            "shop/__init__.py": "", "shop/order.py": "from .ghost import haunt\nfrom .pay import charge\n\ndef place_order():\n    return charge()\n",
            "shop/pay.py": "def charge():\n    return '" + String(repeating: "LARGE", count: 600) + "'\n"
        ], budget: 200)
        let shortage = try #require(small.bundle.split(separator: "\n").first { $0.contains("예산 부족") })
        #expect(shortage.contains("토큰 필요): shop/pay.py") && !shortage.contains("shop/order.py"))
        #expect(small.selection.contextScore < 100)
    }

    @Test("a second implementation of the same name is not called a requirement of the first")
    func sameNames() throws {
        let selection = try deliver("compute_tax", [
            "billing/invoice.py": "def compute_tax(x):\n    return x\n", "shipping/customs.py": "def compute_tax(x):\n    return x * 2\n"
        ]).selection
        #expect(selection.included.count == 2)
        #expect(!selection.included.flatMap(\.reasons).contains { $0.hasPrefix("required implementation from") })
    }

    @Test("a line break in a file name stays inside its heading")
    func brokenNames() throws {
        let result = try deliver("compute_tax", ["src/new\nline.py": "def compute_tax(x):\n    return x\n"])
        #expect(result.bundle.contains("FILE: src/new\\u{A}line.py"))
        #expect(!result.bundle.contains("src/new\n"))
    }
}
