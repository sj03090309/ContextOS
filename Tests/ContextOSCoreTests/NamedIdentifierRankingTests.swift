import Foundation
import Testing
@testable import ContextOSCore

@Suite("Named identifiers and hub links")
struct NamedIdentifierRankingTests {

    private func add(_ store: IndexStore, _ path: String, symbols: [String], imports: [String] = []) throws {
        let id = try store.insertFile(IndexedFile(
            relativePath: path, language: .python, byteSize: 400, lineCount: 20, contentHash: "h", modifiedAt: 0))
        for (i, name) in symbols.enumerated() {
            try store.insertSymbol(Symbol(name: name, kind: .function, line: i + 1), fileID: id)
        }
        for (i, module) in imports.enumerated() { try store.insertImport(ImportEdge(module: module, line: i + 1), fileID: id) }
    }

    /// `naturaltime` is defined once; a hub file matches the broad words "time" and "filter"
    /// and is imported by many matched files.
    private func makeStore() throws -> IndexStore {
        let store = try IndexStore(path: ":memory:")
        try add(store, "app/humanize.py", symbols: ["naturaltime", "intcomma"])
        try add(store, "app/core.py", symbols: ["time_filter", "filter_time", "date_time"])
        for i in 0..<6 { try add(store, "app/views\(i).py", symbols: ["time_view\(i)", "filter\(i)"], imports: ["app.core"]) }
        return store
    }

    @Test("a one-word name written inside a Korean sentence ranks its defining file first")
    func koreanSentenceNamesFunction() throws {
        let selection = try ContextOptimizer().selectContext(
            query: "humanize의 naturaltime을 고쳐서 시간 필터 time filter 동작을 바꿔 주세요", from: makeStore(),
            tokenBudget: 100_000)
        #expect(selection.included.first?.path == "app/humanize.py")
        // Unmarked words in a Korean sentence rank the file without making it a bundle root.
        #expect(selection.included.first?.reasons.first == "code name naturaltime")
    }

    @Test("a marked name in a Korean sentence is a named implementation")
    func markedNameInKoreanSentence() throws {
        let selection = try ContextOptimizer().selectContext(
            query: "`naturaltime`을 고쳐서 시간 필터 time filter 동작을 바꿔 주세요", from: makeStore(), tokenBudget: 100_000)
        #expect(selection.included.first?.reasons.first == "named implementation naturaltime")
    }

    @Test("ASCII pieces of words with other letters are not identifiers")
    func gluedPiecesAreNotIdentifiers() {
        let names = ContextOptimizer.codeIdentifiers(in: "naïve_x 와 ÀBCD_EF, 그리고 rsolve를 보세요")
        #expect(names.single == ["rsolve"])
        #expect(!names.all.contains("ve_x") && !names.all.contains("bcd_ef"))
    }

    @Test("a plain English word is not treated as a named function")
    func plainEnglishWordIsNotNamed() throws {
        let selection = try ContextOptimizer().selectContext(
            query: "naturaltime time filter", from: makeStore(), tokenBudget: 100_000)
        #expect(!(selection.included.first { $0.path == "app/humanize.py" }?.reasons.contains { $0.hasPrefix("named") } ?? false))
    }

    @Test("backticks mark a one-word name as code in an English prompt")
    func backticksNameFunction() throws {
        let selection = try ContextOptimizer().selectContext(
            query: "make `naturaltime` accept a depth for time filter output", from: makeStore(), tokenBudget: 100_000)
        #expect(selection.included.first?.path == "app/humanize.py")
    }

    @Test("a one-word name defined in many files is not a named implementation")
    func commonNameIsNotNamed() throws {
        let store = try IndexStore(path: ":memory:")
        for i in 0..<5 { try add(store, "app/m\(i).py", symbols: ["render"]) }
        let selection = try ContextOptimizer().selectContext(query: "`render`를 고쳐 주세요", from: store, tokenBudget: 100_000)
        #expect(selection.included.allSatisfy { !$0.reasons.contains { $0.hasPrefix("named") } })
    }

    @Test("a file imported by many matched files keeps only its strongest link")
    func hubKeepsStrongestLinkOnly() throws {
        let store = try IndexStore(path: ":memory:")
        try add(store, "app/hub.py", symbols: ["setup"])
        for i in 0..<6 { try add(store, "app/report\(i).py", symbols: ["report_total\(i)"], imports: ["app.hub"]) }
        let selection = try ContextOptimizer().selectContext(query: "report total", from: store, tokenBudget: 100_000)
        let hub = try #require(selection.included.first { $0.path == "app/hub.py" })
        let strongest = try #require(selection.included.filter { $0.path != "app/hub.py" }.map(\.score).max())
        #expect(hub.score <= strongest * 0.4 + 0.01)
    }

    @Test("Python module-level UPPER_CASE constants are indexed as symbols")
    func pythonConstantsAreSymbols() throws {
        let source = """
        import re

        AI_NUMBERED_MARKERS = re.compile(r"0[1-9]")
        retries = 3

        def audit(text):
            LOCAL_VALUE = 1
            return AI_NUMBERED_MARKERS.findall(text)
        """
        let symbols = HeuristicParser().parse(source: source, language: .python).symbols
        let constant = try #require(symbols.first { $0.name == "AI_NUMBERED_MARKERS" })
        #expect(constant.kind == .variable && constant.line == 3 && constant.endLine == 3)
        #expect(!symbols.contains { $0.name == "LOCAL_VALUE" || $0.name == "retries" })
        let multiLine = HeuristicParser().parse(source: "BLOCKED_NAMES = [\n    \"a\",\n    \"b\",\n]\n\ndef f():\n    return 1\n",
                                                language: .python).symbols
        #expect(multiLine.first { $0.name == "BLOCKED_NAMES" }?.endLine == 4)
    }

    @Test("an UPPER_CASE require binding keeps its import edge")
    func requireConstantKeepsImport() {
        let parsed = HeuristicParser().parse(source: "const PATH_UTILS = require(\"./path_utils\");\n", language: .javascript)
        #expect(parsed.symbols.contains { $0.name == "PATH_UTILS" && $0.kind == .variable })
        #expect(parsed.imports.map(\.module) == ["./path_utils"])
    }
}
