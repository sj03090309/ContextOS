import XCTest
@testable import ContextOSCore

final class PromptSearchTests: XCTestCase {

    private func texts(_ prompt: String, products: Set<String> = []) -> [String] {
        PromptSearch.terms(in: prompt, productNames: products).map(\.text)
    }

    func testTermsAreTheLiteralsAPromptWroteAsCodeOrInQuotes() {
        XCTAssertEqual(texts("판단 문구가 늘 \"현금 보유·거래당 위험 한도를 지킬 수 있는 주문 금액이 부족합니다\"로 나옵니다"),
                       ["현금 보유·거래당 위험 한도를 지킬 수 있는 주문 금액이 부족합니다"])
        XCTAssertEqual(texts("장식용 번호(AI_NUMBERED_MARKERS) 검사가 `padStart(2, '0')`를 셉니다"),
                       ["AI_NUMBERED_MARKERS", "padStart(2, '0')"])
        // A quote inside backticks belongs to the code; a particle after a name is fine.
        XCTAssertEqual(texts("trustedGatewayUrl을 쓰는 곳과 `{\"available\": False}`"),
                       ["trustedGatewayUrl", "{\"available\": False}"])
        XCTAssertEqual(texts("render_page() 를 고쳐줘"), ["render_page"])
    }

    func testPlainWordsPathsAndProductNamesAreNotTerms() {
        // Plain words, short quotes, a file name, a dotted name, a one-word quote.
        XCTAssertEqual(texts("login 함수가 'ok'를 돌려주고 models.py 의 user.name 과 \"label\"이 이상해요"), [])
        // The project's own name said in passing; with an underscore it is code.
        XCTAssertEqual(texts("ContextOS가 느려요", products: ["contextos"]), [])
        XCTAssertEqual(texts("`ContextOS`가 느려요", products: ["contextos"]), ["ContextOS"])
        // An apostrophe inside an English word does not open a quote.
        XCTAssertEqual(texts("it don't work, see 'retry later now'"), ["retry later now"])
    }

    func testAtMostSixTermsInTheOrderWritten() {
        let prompt = (1...9).map { "name_\($0)" }.joined(separator: " ")
        XCTAssertEqual(texts(prompt), (1...6).map { "name_\($0)" })
    }

    private func makeProject() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-search-\(UUID().uuidString)")
        let fm = FileManager.default
        for dir in ["src", "tests", "docs"] {
            try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try """
        from .risk import guarded_budget

        def guarded_budget(cash):
            if cash <= 0:
                return 0, "주문 금액이 부족합니다"
            return cash, "통과"
        """.write(to: root.appendingPathComponent("src/risk.py"), atomically: true, encoding: .utf8)
        try "from src.risk import guarded_budget\n\nresult = guarded_budget(10)\n"
            .write(to: root.appendingPathComponent("src/engine.py"), atomically: true, encoding: .utf8)
        try "from src.risk import guarded_budget\n\ndef test_budget():\n    assert guarded_budget(0)[1] == \"주문 금액이 부족합니다\"\n"
            .write(to: root.appendingPathComponent("tests/test_risk.py"), atomically: true, encoding: .utf8)
        try "# 위험\n`guarded_budget`은 주문 금액이 부족합니다 를 돌려준다.\n"
            .write(to: root.appendingPathComponent("docs/risk.md"), atomically: true, encoding: .utf8)
        return root
    }

    func testSearchListsDefinitionFirstAndCountsImportsAndDocuments() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let found = try XCTUnwrap(ContextService().promptSearch(
            query: "`guarded_budget`이 \"주문 금액이 부족합니다\"를 돌려줄 때 GATEWAY_TIMEOUT_MS 를 써 주세요", projectRoot: root))
        XCTAssertEqual(found.terms, ["guarded_budget", "주문 금액이 부족합니다", "GATEWAY_TIMEOUT_MS"])
        let lines = found.text.split(separator: "\n").map(String.init)
        XCTAssertTrue(lines[0].hasPrefix("[ContextOS] 요청에 나온 이름·문구를 색인된 파일 "), lines[0])
        // Names and a phrase: the header says which grep each one equals.
        XCTAssertTrue(lines[0].hasSuffix("개에서 찾은 결과(이름은 grep -rnw, 문구는 grep -rn과 같음):"), lines[0])
        // The definition before the other code lines, tests after; import lines only counted.
        let budget = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("`guarded_budget` ") })
        XCTAssertEqual(lines[budget + 1], "  src/risk.py:3: def guarded_budget(cash):")
        XCTAssertEqual(lines[budget + 2], "  src/engine.py:3: result = guarded_budget(10)")
        XCTAssertEqual(lines[budget + 3], "  tests/test_risk.py:4: assert guarded_budget(0)[1] == \"주문 금액이 부족합니다\"")
        // Every importing file is already listed; the document is only counted.
        XCTAssertEqual(lines[budget + 4], "  (그 밖: 문서 1곳)")
        XCTAssertFalse(found.text.contains("src/risk.py:1:"))       // the import line is not listed
        XCTAssertTrue(found.text.contains("\"주문 금액이 부족합니다\" "))
        // A name the project does not have yet is worth one line.
        XCTAssertTrue(lines.contains("`GATEWAY_TIMEOUT_MS`: 색인된 파일에 없음"), found.text)
        XCTAssertEqual(found.paths, ["src/risk.py", "src/engine.py", "tests/test_risk.py"])
    }

    func testAlreadySearchedTermsAndPromptsWithoutLiteralsGiveNothing() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService()
        XCTAssertNil(try service.promptSearch(query: "위험 계산이 이상해요", projectRoot: root))
        XCTAssertNil(try service.promptSearch(query: "`guarded_budget` 고쳐줘", projectRoot: root, excluding: [PromptSearch.key("guarded_budget")]))
        // A phrase found only in documents is not listed, and not called absent.
        XCTAssertNil(try service.promptSearch(query: "\"위험 문서 제목 없음\" 확인", projectRoot: root))
    }

    func testATermOnTooManyCodeLinesIsNotListed() {
        let hits = (1...130).map { PromptSearch.Hit(path: "src/a\($0 % 7).py", line: $0, text: "x = ValueError()") }
        let result = PromptSearch.Result(hits: [hits], counts: [130], searched: 7, total: 7)
        let made = PromptSearch.text(terms: [.init(text: "ValueError", isCode: true)], result: result, definitions: [])
        XCTAssertEqual(made?.text.split(separator: "\n").last.map(String.init), "`ValueError` 130곳(파일 7개): 너무 흔해 목록 생략")
    }

    private func write(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-search-\(UUID().uuidString)")
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    func testACodeNameIsMatchedAsAWholeNameNotInsideALongerOne() throws {
        let root = try write([
            "src/cost.py": """
            def estimate(rows):
                return len(rows)  # 토큰 수를 어림한다

            def estimateTokens(rows):
                estimated = estimate(rows)
                return estimated * 4
            """,
            // As a substring `estimate` is on 134 lines: over the cut-off, and the hint was lost.
            "src/many.py": (1...130).map { "estimated_total_\($0) = \($0)" }.joined(separator: "\n") + "\n",
            "docs/notes.md": "Tokens are counted per row.\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService()
        let found = try XCTUnwrap(service.promptSearch(query: "`estimate` 가 틀린 값을 돌려줘요", projectRoot: root))
        XCTAssertEqual(found.text, """
        [ContextOS] 요청에 나온 이름·문구를 색인된 파일 3개에서 찾은 결과(grep -rnw와 같음):
        `estimate` 2곳:
          src/cost.py:1: def estimate(rows):
          src/cost.py:5: estimated = estimate(rows)

        """)
        // In code only inside a longer name (a document has the word itself):
        // listed as before, and said to be so — never "없음", never silence.
        let inside = try XCTUnwrap(service.promptSearch(query: "`Tokens` 는 어디서 쓰나요", projectRoot: root))
        XCTAssertTrue(inside.text.hasSuffix("""
        `Tokens` 2곳(파일 2개, 코드에서는 더 긴 이름의 일부로만):
          src/cost.py:4: def estimateTokens(rows):
          (그 밖: 문서 1곳)

        """), inside.text)
        let common = try XCTUnwrap(service.promptSearch(query: "`estimated_total` 을 지워 주세요", projectRoot: root))
        XCTAssertTrue(common.text.hasSuffix("`estimated_total` 130곳(코드에서는 더 긴 이름의 일부로만): 너무 흔해 목록 생략\n"), common.text)
        // A quoted phrase is still found anywhere in a line, as `grep -rn` finds it.
        let phrase = try XCTUnwrap(service.promptSearch(query: "\"토큰 수를 어림\" 이라는 설명을 고쳐 주세요", projectRoot: root))
        XCTAssertEqual(phrase.text, """
        [ContextOS] 요청에 나온 이름·문구를 색인된 파일 3개에서 찾은 결과(grep -rn과 같음):
        "토큰 수를 어림" 1곳:
          src/cost.py:2: return len(rows)  # 토큰 수를 어림한다

        """)
    }

    func testALongDocumentDoesNotHideTheCodeThatUsesTheName() throws {
        let root = try write([
            // Sorts before `src/`, and holds each name on more lines than are kept for one kind.
            "docs/api.md": (1...250).map { "sync_token \($0) and page_cursor_next" }.joined(separator: "\n") + "\n",
            "src/z.py": "def refresh(sync_token):\n    return sync_token\n\nsync_token_v2 = page_cursor_next(1)\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService()
        // The code's whole-name lines were once past the cap, and the name was
        // said to be in code "only inside a longer name" with `sync_token_v2` listed.
        let whole = try XCTUnwrap(service.promptSearch(query: "`sync_token` 을 바꿔 주세요", projectRoot: root))
        XCTAssertTrue(whole.text.hasSuffix("""
        `sync_token` 252곳(파일 2개):
          src/z.py:1: def refresh(sync_token):
          src/z.py:2: return sync_token
          (그 밖: 문서 250곳)

        """), whole.text)
        // And a name the code has inside a longer one was said to be absent.
        let longer = try XCTUnwrap(service.promptSearch(query: "`page_cursor` 를 찾아 주세요", projectRoot: root))
        XCTAssertTrue(longer.text.hasSuffix("""
        `page_cursor` 251곳(파일 2개, 코드에서는 더 긴 이름의 일부로만):
          src/z.py:4: sync_token_v2 = page_cursor_next(1)
          (그 밖: 문서 250곳)

        """), longer.text)
    }

    func testLinesAreSplitAtLineFeedsWithTheCarriageReturnLeftOut() {
        XCTAssertEqual("a\r\nb\r\n".sourceLines().map(String.init), ["a", "b", ""])
        XCTAssertEqual("a\nb".sourceLines().map(String.init), ["a", "b"])
        XCTAssertEqual("".sourceLines().map(String.init), [""])
        XCTAssertEqual("한\r\n글\n".sourceLines().map(String.init), ["한", "글", ""])
        // A carriage return on its own ends no line.
        XCTAssertEqual("a\rb\n".sourceLines().map(String.init), ["a\rb", ""])
        // The split by Character this replaced read a CRLF text as one line …
        XCTAssertEqual("a\r\nb\r\n".split(separator: "\n", omittingEmptySubsequences: false).count, 1)
        // … and gave the same lines for a text with line feeds only.
        let text = "x\n\ny  \n"
        XCTAssertEqual(text.sourceLines(), text.split(separator: "\n", omittingEmptySubsequences: false))
    }

    func testAFileSavedWithCRLFEndingsIsReadLineByLine() throws {
        let root = try write([
            "src/win.py": "import os\r\n\r\ndef ship_order(order):\r\n    checked = order\r\n    return checked\r\n\r\nsent = ship_order(1)\r\n",
            "src/caller.py": "from win import ship_order\n\nresult = ship_order(2)\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService()
        // The name search: the whole file was one hit, its text every line run together.
        let found = try XCTUnwrap(service.promptSearch(query: "`ship_order` 가 주문을 그대로 돌려줘요", projectRoot: root))
        XCTAssertEqual(found.text, """
        [ContextOS] 요청에 나온 이름·문구를 색인된 파일 2개에서 찾은 결과(grep -rnw와 같음):
        `ship_order` 4곳(파일 2개):
          src/win.py:3: def ship_order(order):
          src/caller.py:3: result = ship_order(2)
          src/win.py:7: sent = ship_order(1)

        """)
        // The named function's body, taken by the index's line numbers.
        let body = try XCTUnwrap(service.promptContext(query: "`ship_order()` 가 주문을 그대로 돌려줘요", projectRoot: root))
        XCTAssertEqual(body.snippet, "\nsrc/win.py L3-5 `ship_order`:\n3: def ship_order(order):\n4:     checked = order\n5:     return checked\n")
        // The definition after a search, with the search's own output in CRLF too.
        let search = try XCTUnwrap(SearchFollowUp.search(
            toolName: "Bash", toolInput: ["command": #"grep -rn "ship_order" src/caller.py"#],
            toolResponse: ["stdout": "src/caller.py:1:from win import ship_order\r\nsrc/caller.py:3:result = ship_order(2)\r\n",
                           "stderr": "", "interrupted": false],
            projectRoot: root))
        XCTAssertEqual(search.hitLines, 2)
        let followed = try XCTUnwrap(service.searchFollowUp(search, projectRoot: root))
        XCTAssertEqual(followed.text, "[ContextOS] 정의: src/win.py:3 `ship_order`\n3: def ship_order(order):\n4:     checked = order\n5:     return checked\n")
    }

    func testOnlyLettersDigitsAndUnderscoreContinueAName() {
        func alone(_ term: String, _ line: String) -> Bool { PromptSearch.standsAlone(term, in: Substring(line)) }
        XCTAssertTrue(alone("estimate", "x = estimate(1)"))
        XCTAssertFalse(alone("estimate", "estimateTokens(1) + re_estimate + estimate2"))
        XCTAssertTrue(alone("estimate", "estimated = estimate"))                  // one whole use on the line is enough
        XCTAssertTrue(alone("usd_krw()", "rate = float(self.toss.usd_krw())"))    // an edge that is no letter is not checked
        XCTAssertFalse(alone("/static/research.js", "getJson(\"/static/research.json\")"))
        XCTAssertTrue(alone("estimate", "값estimate은"))
    }

    func testLinesThatAreOnlyACommentAreListedAfterCodeAndTests() {
        let comments = (1...6).map {
            PromptSearch.Hit(path: "Sources/App/Hook.swift", line: $0, text: "    /// `promptContext` gives the files, part \($0)")
        }
        let call = PromptSearch.Hit(path: "Sources/App/Hook.swift", line: 227, text: "        let files = service.promptContext(query: prompt)")
        let test = PromptSearch.Hit(path: "Tests/HookTests.swift", line: 9, text: "        _ = service.promptContext(query: \"x\")")
        let result = PromptSearch.Result(hits: [comments + [call, test]], counts: [8], searched: 2, total: 2)
        let made = PromptSearch.text(terms: [.init(text: "promptContext", isCode: true)], result: result, definitions: [])
        let lines = (made?.text ?? "").split(separator: "\n").map(String.init)
        // Six comment lines once took all six places and left the call as `L227`.
        XCTAssertEqual(Array(lines.dropFirst().prefix(4)), [
            "`promptContext` 8곳(파일 2개):",
            "  Sources/App/Hook.swift:227: let files = service.promptContext(query: prompt)",
            "  Tests/HookTests.swift:9: _ = service.promptContext(query: \"x\")",
            "  Sources/App/Hook.swift:1: /// `promptContext` gives the files, part 1"
        ], made?.text ?? "")
        // Demoted, not dropped: the two that did not fit keep their line numbers.
        XCTAssertEqual(lines.last, "  Sources/App/Hook.swift: L5 L6")

        XCTAssertTrue(PromptSearch.isComment("  # total of the rows", path: "a.py"))
        XCTAssertFalse(PromptSearch.isComment("total = 1  # set once", path: "a.py"))
        XCTAssertFalse(PromptSearch.isComment("#include <total.h>", path: "a.c"))
        XCTAssertTrue(PromptSearch.isComment("   * total of the rows", path: "a.ts"))
        XCTAssertTrue(PromptSearch.isComment("-- total of the rows", path: "a.sql"))
        XCTAssertFalse(PromptSearch.isComment("--total", path: "a.py"))
    }

    func testLinesInsideTheBodyShownBelowArePointedAtNotRepeated() {
        let hits = [PromptSearch.Hit(path: "src/risk.py", line: 3, text: "def guarded_budget(cash):"),
                    PromptSearch.Hit(path: "src/risk.py", line: 5, text: "    return guarded_budget(cash - 1)"),
                    PromptSearch.Hit(path: "src/engine.py", line: 3, text: "result = guarded_budget(10)")]
        let result = PromptSearch.Result(hits: [hits], counts: [3], searched: 2, total: 2)
        let term = PromptSearch.Term(text: "guarded_budget", isCode: true)
        let made = PromptSearch.text(terms: [term], result: result, definitions: ["src/risk.py:3"],
                                     blocks: [.init(path: "src/risk.py", lines: 3...6)])
        // One pointer for the body; its two lines are not printed twice, and the count stays 3.
        XCTAssertEqual(made?.text, """
        [ContextOS] 요청에 나온 이름·문구를 색인된 파일 2개에서 찾은 결과(grep -rnw와 같음):
        `guarded_budget` 3곳(파일 2개):
          src/risk.py:3 (아래 본문)
          src/engine.py:3: result = guarded_budget(10)

        """)
        XCTAssertEqual(made?.paths, ["src/risk.py", "src/engine.py"])
        // No body below: the lines are listed with their text.
        let plain = PromptSearch.text(terms: [term], result: result, definitions: ["src/risk.py:3"])?.text ?? ""
        XCTAssertTrue(plain.contains("  src/risk.py:3: def guarded_budget(cash):\n  src/engine.py:3: result = guarded_budget(10)\n"), plain)
        XCTAssertFalse(plain.contains("아래 본문"), plain)
    }

    func testOneLineAnswersAreKeptPastTheLengthCap() {
        func listable(_ name: String) -> [PromptSearch.Hit] {
            (1...7).map { PromptSearch.Hit(path: "src/\(name).py", line: $0, text: "\(name) = \($0)") }
        }
        let names = ["alpha_one", "bravo_two", "charlie_three", "delta_four"]
        let terms = (names + ["late_name", "new_name"]).map { PromptSearch.Term(text: $0, isCode: true) }
        // Four names of eight lines each pass the 24-line cap; then one more list, then a name found nowhere.
        let cut = PromptSearch.Result(hits: (names + ["late_name"]).map(listable) + [[]], counts: [7, 7, 7, 7, 7, 0], searched: 5, total: 5)
        let lines = (PromptSearch.text(terms: terms, result: cut, definitions: [])?.text ?? "").split(separator: "\n").map(String.init)
        XCTAssertEqual(Array(lines.suffix(3)), ["  src/delta_four.py: L7", "`new_name`: 색인된 파일에 없음", "(길이 상한으로 나머지 이름은 생략)"])
        XCTAssertFalse(lines.contains { $0.hasPrefix("`late_name`") })
        // Nothing with lines was left out: the cap is not mentioned.
        let whole = PromptSearch.Result(hits: names.map(listable) + [[]], counts: [7, 7, 7, 7, 0], searched: 4, total: 4)
        let text = PromptSearch.text(terms: (names + ["new_name"]).map { .init(text: $0, isCode: true) }, result: whole, definitions: [])?.text ?? ""
        XCTAssertTrue(text.hasSuffix("`new_name`: 색인된 파일에 없음\n"), text)
        XCTAssertFalse(text.contains("길이 상한"), text)
    }

    func testAnUnfinishedSearchSaysSoAndClaimsNothingAbsent() {
        let result = PromptSearch.Result(hits: [[]], counts: [0], searched: 3, total: 10)
        XCTAssertNil(PromptSearch.text(terms: [.init(text: "new_name", isCode: true)], result: result, definitions: []))
        // Every file searched, but one could not be read: absence is not claimed either.
        XCTAssertNil(PromptSearch.text(terms: [.init(text: "new_name", isCode: true)],
                                       result: .init(hits: [[]], counts: [0], searched: 10, total: 10, unread: 1), definitions: []))
        let partial = PromptSearch.Result(hits: [[.init(path: "a.py", line: 1, text: "new_name = 1")]], counts: [1], searched: 3, total: 10)
        let text = PromptSearch.text(terms: [.init(text: "new_name", isCode: true)], result: partial, definitions: [])?.text ?? ""
        XCTAssertTrue(text.contains("10개 중 3개에서만 찾은 결과(시간 상한, 불완전)"), text)
    }

    func testSecretsOnAListedLineAreMasked() {
        let key = "AKIA" + "ABCDEFGHIJKLMNOP"
        let result = PromptSearch.Result(hits: [[.init(path: "a.py", line: 2, text: "aws_key = '\(key)'")]], counts: [1], searched: 1, total: 1)
        let text = PromptSearch.text(terms: [.init(text: "aws_key", isCode: true)], result: result, definitions: [])?.text ?? ""
        XCTAssertFalse(text.contains(key))
    }
}
