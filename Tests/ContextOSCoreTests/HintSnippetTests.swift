import XCTest
@testable import ContextOSCore

final class HintSnippetTests: XCTestCase {

    private func makeProject(extra: [String: String] = [:]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-snippet-\(UUID().uuidString)")
        let files: [String: String] = [
            "src/humanize.py": """
            def ordinal(value):
                return value

            def naturaltime(value):
                \"\"\"Show how long ago.\"\"\"
                return format_ago(value)

            def format_ago(value):
                return str(value)
            """,
            "src/views.py": "def page():\n    return 1\n"
        ].merging(extra) { _, new in new }
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    func testHintShowsTheNamedFunctionBodyWithLineNumbers() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let hint = try XCTUnwrap(ContextService().promptContext(query: "`naturaltime`에 depth 인자를 추가해 주세요", projectRoot: root)).text
        XCTAssertTrue(hint.contains("src/humanize.py L4-6 `naturaltime`:\n"), hint)
        XCTAssertTrue(hint.contains("4: def naturaltime(value):\n5:     \"\"\"Show how long ago.\"\"\"\n6:     return format_ago(value)\n"), hint)
        XCTAssertFalse(hint.contains("def format_ago"), hint)   // only the named block
    }

    func testUnmarkedWordInKoreanSentenceGetsNoHint() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        // An ASCII word in a Korean sentence may be prose: without backticks,
        // `(`, `.`, `_` or inner capitals it names neither a body nor a file.
        XCTAssertNil(try ContextService().promptContext(query: "naturaltime에 depth 인자를 추가해 주세요", projectRoot: root))
        let called = try XCTUnwrap(ContextService().promptContext(query: "naturaltime()에 depth 인자를 추가해 주세요", projectRoot: root)).text
        XCTAssertTrue(called.hasPrefix("[ContextOS] 요청에 나온 이름이 있는 파일:\n- src/humanize.py  L4 naturaltime\n"), called)
        XCTAssertTrue(called.contains("4: def naturaltime(value):\n"), called)
    }

    func testLongFunctionIsCutAndSaysSo() throws {
        let body = (1...100).map { "    total_\($0) = \($0)" }.joined(separator: "\n")
        let root = try makeProject(extra: ["src/report.py": "def build_report(rows):\n\(body)\n    return rows\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try XCTUnwrap(ContextService().promptContext(query: "build_report가 빈 행에서 실패합니다", projectRoot: root))
        let hint = result.text
        // The lines really shown, not the whole block.
        XCTAssertEqual(result.snippetLines, PromptSearch.Block(path: "src/report.py", lines: 1...60))
        XCTAssertTrue(hint.contains("src/report.py L1-102 `build_report` (102줄 중 60줄):"), hint)
        XCTAssertTrue(hint.contains("60:     total_59 = 59\n"), hint)
        XCTAssertFalse(hint.contains("61:"), hint)
    }

    func testTheSearchListPointsAtTheBodyInsteadOfRepeatingItsLines() throws {
        let root = try makeProject(extra: ["src/views.py": "def page(value):\n    return naturaltime(value)\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService()
        let query = "`naturaltime`에 depth 인자를 추가해 주세요"
        let hint = try XCTUnwrap(service.promptContext(query: query, projectRoot: root))
        XCTAssertEqual(hint.snippetLines, PromptSearch.Block(path: "src/humanize.py", lines: 4...6))
        let found = try XCTUnwrap(service.promptSearch(query: query, projectRoot: root, shown: [hint.snippetLines].compactMap { $0 }))
        XCTAssertTrue(found.text.hasSuffix("""
        `naturaltime` 2곳(파일 2개):
          src/humanize.py:4 (아래 본문)
          src/views.py:2: return naturaltime(value)

        """), found.text)
        // Search list and body together hold the definition line once.
        let sent = found.text + (hint.snippet ?? "")
        XCTAssertEqual(sent.components(separatedBy: "def naturaltime(value):").count - 1, 1, sent)
        // Without the body (the file was shown on an earlier prompt) the line is listed with its text.
        let alone = try XCTUnwrap(service.promptSearch(query: query, projectRoot: root))
        XCTAssertTrue(alone.text.contains("  src/humanize.py:4: def naturaltime(value):\n"), alone.text)
    }

    func testSecretsInTheBodyAreMasked() throws {
        let root = try makeProject(extra: ["src/client.py": "def make_client():\n    api_key = \"sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGH\"\n    return api_key\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let hint = try XCTUnwrap(ContextService().promptContext(query: "`make_client`를 고쳐 주세요", projectRoot: root)).text
        XCTAssertTrue(hint.contains("make_client"), hint)
        XCTAssertFalse(hint.contains("abcdefghijklmnopqrstuvwxyz0123456789"), hint)
    }
}
