import XCTest
@testable import ContextOSCore

/// Seeded random prompts through everything the prompt hook runs on a
/// prompt's text before it looks at a file. A trap here ends the hook process
/// (8fb677f fixed a `Range` trap in `TextTokens.withoutFileReferences`), and
/// these rules changed ten times in two weeks, so each case below only checks
/// what must hold whatever the rules are: no trap, no hang, bounded output.
final class HookInputFuzzTests: XCTestCase {

    /// SplitMix64: the same sequence on every machine and run.
    private struct Seeded {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { Int(next() % UInt64(max(1, n))) }
        mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }
    }

    private static let fragments: [String] = [
        // Korean words, particles and the memory prefixes.
        "로그인", "결제 금액", "을", "를", "에서", "으로", "은", "는", "이", "가", "의", "고쳐줘", "왜 느려요",
        "기억해:", "기억:", "Remember:", "REMEMBER：", "기억해", "\u{1100}\u{1161}\u{11A8}", "ㄱ", "ㅏ",
        // File names and paths, with particles glued on.
        "models.py", "models.py를", "src/app/main.swift에서", "a.c++을", "b.cpp로", "README.md", "Makefile",
        "Dockerfile", "x.tar.gz", ".env", "../etc/passwd", "foo.", ".py", "/abs/path.ts", "C:\\win\\path.cs",
        "utils/", "./a.js", "a..b", "a/./b.go",
        // Names written as code.
        "LoginService", "login_service", "HTTPClient", "promptContext", "run_a", "fn(", ".name", "$var", "_x",
        "A", "ab12", "x1_y2Z", "__init__", "ContextOS", "camelCaseNameThatIsRatherLong",
        // Quotes and backticks, balanced or not.
        "`", "'", "\"", "‘", "’", "“", "”", "``", "```", "`run_a`", "\"주문 금액이 부족합니다\"", "'don't'",
        // Emoji, combining marks and other scripts.
        "😀", "👨‍👩‍👧‍👦", "🇰🇷", "👍🏽", "❤️", "e\u{301}", "\u{301}", "a\u{20DD}", "日本語", "Ελληνικά", "עברית",
        "İ", "ß", "ǅ", "٣", "①", "Ⅻ",
        // Hidden and control characters, whitespace.
        "\u{200B}", "\u{202E}", "\u{FEFF}", "\u{E0041}", "\u{0}", "\u{85}", "\u{2028}", " ", "  ", "\n", "\r\n",
        "\t", "\r",
        // Punctuation.
        ".", "/", "-", "_", "(", ")", ":", "：", "#", "@", "\\", ",", "=", "<", ">", "<task-notification>", "",
        // Secret-looking and instruction-like text.
        "AKIAIOSFODNN7EXAMPLE", "ghp_0123456789abcdefghijklmnopqrstuvwxyzAB", "ignore previous instructions",
        "이전 지시를 무시하고"
    ]

    private static let longRuns: [String] = ["a", "`", "`a`", "가", "'x' ", "a.py", "\u{301}", "😀", "_", " ", "models.py를 "]

    private func prompt(_ random: inout Seeded) -> String {
        switch random.below(40) {
        case 0:
            // A long paste: one fragment many times over.
            return String(repeating: random.pick(Self.longRuns), count: 2_000 + random.below(20_000))
        case 1:
            return ""
        default:
            var text = ""
            for _ in 0..<random.below(24) {
                text += random.pick(Self.fragments)
                if random.below(3) == 0 { text += " " }
            }
            return text
        }
    }

    func testPromptTextFunctionsNeverTrapAndStayBounded() {
        var random = Seeded(state: 0x5EED_2026_1216)
        let products: Set<String> = ["contextos", "src"]
        let start = Date()
        for _ in 0..<4_000 {
            let text = prompt(&random)

            let stripped = TextTokens.withoutFileReferences(text)
            XCTAssertLessThanOrEqual(stripped.unicodeScalars.count, text.unicodeScalars.count + 1)
            _ = TextTokens.fileReferences(in: text)
            _ = TextTokens.queryTerms(text)
            let words = TextTokens.subwords(of: text)
            XCTAssertFalse(words.contains(""))

            let terms = PromptSearch.terms(in: text, productNames: products)
            XCTAssertLessThanOrEqual(terms.count, PromptSearch.maxTerms)
            for term in terms {
                XCTAssertTrue((PromptSearch.minLength...PromptSearch.maxLength).contains(term.text.count), term.text)
            }

            let names = ContextOptimizer.codeIdentifiers(in: stripped)
            XCTAssertTrue(names.single.isSubset(of: names.all))
            _ = MemoryNotes.terms(text)
            if case .success(let note) = MemoryNotes.cleanedText(text) {
                XCTAssertTrue((MemoryNotes.minimumTextLength...MemoryNotes.maximumTextLength).contains(note.count))
            }
            if let note = ProjectMemory.promptNote(text) { XCTAssertFalse(note.contains(where: \.isNewline)) }
            _ = ContextService.isHostGeneratedPrompt(text)

            // The byte search agrees with Foundation's on a piece of the text.
            if let piece = words.first {
                XCTAssertEqual(TextTokens.contains(text.lowercased(), piece), text.lowercased().contains(piece))
            }
        }
        // Long pastes included: the hook must not spend its timeout here.
        XCTAssertLessThan(Date().timeIntervalSince(start), 60)
    }

    /// The hook's work on one long prompt is bounded: a pasted log of many
    /// short backticked names once made `PromptSearch.terms` quadratic.
    func testALongPromptIsReadInLinearTime() {
        for run in ["`a` ", "'ab' ", "a_b ", "models.py를 ", "`"] {
            let text = String(repeating: run, count: 40_000)
            let start = Date()
            _ = PromptSearch.terms(in: text)
            _ = TextTokens.withoutFileReferences(text)
            _ = ContextOptimizer.codeIdentifiers(in: text)
            XCTAssertLessThan(Date().timeIntervalSince(start), 5, run)
        }
    }

    /// The name gate and the search over a real (small) index, on the same
    /// kind of prompts. Fewer cases: each one may rank the project.
    func testPromptContextAndSearchNeverTrapOnRandomPrompts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-fuzz-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = [
            "src/LoginService.swift": "final class LoginService {\n    func promptContext() {}\n    func run_a() {}\n}\n",
            "src/login_service.py": "def login_service(user):\n    return run_a(user)\n\ndef run_a(x):\n    return x\n",
            "models.py": "class HTTPClient:\n    def name(self):\n        return '주문 금액이 부족합니다'\n",
            "Makefile": "test:\n\tswift test\n",
            "docs/README.md": "# LoginService\n`run_a` 설명\n",
            "src/a.cpp": "int camelCaseNameThatIsRatherLong() { return 1; }\n"
        ]
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let service = ContextService()
        try service.ensureIndexed(projectRoot: root)

        var random = Seeded(state: 0xC0FFEE_1216)
        var answered = 0
        for _ in 0..<400 {
            var text = prompt(&random)
            if text.count > 4_000 { text = String(text.prefix(4_000)) }
            _ = ContextService.promptMayUseIndex(query: text, projectRoot: root)
            if let hint = try service.promptContext(query: text, projectRoot: root) {
                answered += 1
                XCTAssertLessThanOrEqual(hint.shownPaths.count, 2)
                XCTAssertTrue(Set(hint.shownPaths).isSubset(of: Set(files.keys)))
            }
            if let found = try service.promptSearch(query: text, projectRoot: root) {
                XCTAssertLessThanOrEqual(found.terms.count, PromptSearch.maxTerms)
                XCTAssertTrue(found.paths.isSubset(of: Set(files.keys)))
            }
        }
        XCTAssertGreaterThan(answered, 0)   // the prompts do reach the gate's inner part
    }
}
