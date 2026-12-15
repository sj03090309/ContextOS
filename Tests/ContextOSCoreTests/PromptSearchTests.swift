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
