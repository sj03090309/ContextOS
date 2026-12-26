import XCTest
import Foundation
@testable import ContextOSCore

/// The prompt, search and read hooks: the 2026-12-26 audit findings that are
/// not about secrets.
final class AuditHooksMCPHookTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() {
        folders.forEach { try? FileManager.default.removeItem(at: $0) }
        folders = []
    }

    private func project(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-audit-hook-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        folders.append(root)
        for (path, content) in files { try write(path, Data(content.utf8), root) }
        return root
    }

    private func write(_ path: String, _ data: Data, _ root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private let orders = "def place_order(cart, user):\n    total = sum(cart)\n    return total\n\n\ndef cancel_order(order):\n    return None\n"

    // MARK: - Long prompts

    /// Every word was compared with every file and symbol: 18 seconds for
    /// 10,000 characters in 3,000 files, and the hook is ended at 20.
    func testALongPromptFindsItsNamesWithoutRankingEveryWord() throws {
        var files = ["src/orders.py": orders, "Makefile": "all:\n\techo ok\n", "src/late_module.py": "def late_function(value):\n    return value\n"]
        for i in 0..<400 {
            files["pkg/module\(i).py"] = (0..<12).map { "def handler_\(i)_step\($0)(request):\n    return request\n" }.joined()
        }
        let root = try project(files)
        try ContextService().ensureIndexed(projectRoot: root)
        // Distinct words, as a pasted log has, with the names at both ends.
        let log = (0..<2_500).map { "entry\(String($0, radix: 36))x" }.joined(separator: " ")
        let started = Date()
        let hint = try XCTUnwrap(ContextService().promptContext(
            query: "`place_order` 가 이상해요\n\(log)\n그리고 src/late_module.py 도 봐 주세요", projectRoot: root))
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(Set(hint.shownPaths), ["src/orders.py", "src/late_module.py"], hint.text)
        // Unbounded, this takes tens of seconds in a debug build.
        XCTAssertLessThan(elapsed, 8)
        // A name written after the paste, and a file with no extension.
        let last = try XCTUnwrap(ContextService().promptContext(query: "\(log)\n`late_function` 고쳐줘", projectRoot: root))
        XCTAssertEqual(last.shownPaths, ["src/late_module.py"], last.text)
        XCTAssertNotNil(last.snippet)
        XCTAssertEqual(try ContextService().promptContext(query: "\(log)\nMakefile 고쳐줘", projectRoot: root)?.shownPaths, ["Makefile"])
    }

    func testAFileNamedWithItsFunctionStillGetsTheBody() throws {
        let root = try project(["app/orders.py": orders, "app/cart.py": "def empty_cart():\n    return []\n"])
        for query in ["`place_order` 에 로그 추가해줘", "orders.py 의 `place_order` 에 로그 추가해줘", "app/orders.py 의 place_order() 에 로그 추가"] {
            let hint = try XCTUnwrap(ContextService().promptContext(query: query, projectRoot: root), query)
            XCTAssertEqual(hint.snippetName, "place_order", query)
            XCTAssertTrue(hint.text.contains("2:     total = sum(cart)"), hint.text)
        }
        // Only the file: no function was asked for.
        XCTAssertNil(try ContextService().promptContext(query: "orders.py 를 봐줘", projectRoot: root)?.snippet)
    }

    func testAnAbsolutePathIsReadInEitherSpellingOfTheRoot() throws {
        let root = try project(["app/orders.py": orders, "lib/orders.py": "def other():\n    return 1\n"])
        let real = ProjectRootPolicy.resolved(root)
        let plain = root.standardizedFileURL.path
        XCTAssertNotEqual(real, plain, "the temporary folder has two spellings")
        for spelling in [real, plain] {
            XCTAssertEqual(ContextService.relativeToRoot("\(spelling)/app/orders.py 고쳐줘", projectRoot: root), "app/orders.py 고쳐줘")
            let hint = try XCTUnwrap(ContextService().promptContext(query: "\(spelling)/app/orders.py 고쳐줘", projectRoot: root), spelling)
            XCTAssertEqual(hint.shownPaths, ["app/orders.py"], spelling)
        }
    }

    // MARK: - Names searched for

    func testOnlyAnsweredNamesAreRemembered() throws {
        let names = ["alpha_one", "bravo_two", "charlie_three", "delta_four", "echo_five"]
        var files: [String: String] = [:]
        for name in names {
            for i in 0..<9 { files["src/\(name)_\(i).py"] = "value = \(name)\nother = \(name)\n" }
        }
        let root = try project(files)
        let prompt = names.map { "`\($0)`" }.joined(separator: " ") + " 정리해줘"
        let first = try XCTUnwrap(ContextService().promptSearch(query: prompt, projectRoot: root))
        XCTAssertTrue(first.text.contains("길이 상한으로 나머지 이름은 생략"), first.text)
        let missing = names.filter { !first.text.contains("`\($0)`") }
        XCTAssertFalse(missing.isEmpty)
        XCTAssertEqual(Set(first.keys), Set(names.filter { !missing.contains($0) }.map(PromptSearch.key)))
        // Asked for again, the name left out is answered.
        let again = try XCTUnwrap(ContextService().promptSearch(query: "`\(missing[0])` 는 어디서 쓰나요", projectRoot: root,
                                                                excluding: Set(first.keys)))
        XCTAssertTrue(again.text.contains("`\(missing[0])` 18곳"), again.text)
    }

    func testANameInAFileThatIsNotUTF8IsNotSimplyAbsent() throws {
        let root = try project(["src/app.py": "value = 1\n", "src/caller.py": "from legacy import *\nprint(shared_total(1))\n"])
        // "합계" in CP949, as an older Windows editor writes it.
        try write("src/legacy.py", Data([0x23, 0x20, 0xC7, 0xD5, 0xB0, 0xE8, 0x0A]) + Data("def legacy_total(items):\n    return 1\n\ndef shared_total(x):\n    return x\n".utf8), root)
        for _ in 0..<2 { // the second time from an index already made
            let found = try XCTUnwrap(ContextService().promptSearch(query: "`legacy_total` 과 `shared_total` 고쳐줘", projectRoot: root))
            XCTAssertTrue(found.text.contains("읽지 못한 파일 1개는 빼고 찾음"), found.text)
            XCTAssertFalse(found.text.contains("같음"), "not what grep would print: " + found.text)
            XCTAssertFalse(found.text.contains("없음\n"), found.text)
        }
        try write("src/legacy.py", Data("def legacy_total(items):\n    return 1\n".utf8), root)
        let whole = try XCTUnwrap(ContextService().promptSearch(query: "`legacy_total` 과 `missing_total` 고쳐줘", projectRoot: root))
        XCTAssertTrue(whole.text.contains("grep -rnw와 같음") && whole.text.contains("`missing_total`: 색인된 파일에 없음\n"), whole.text)
    }

    // MARK: - After a search

    private func bash(_ command: String, _ stdout: String = "", input: [String: Any] = [:], response: [String: Any] = [:],
                      root: URL) -> SearchFollowUp.Search? {
        SearchFollowUp.search(toolName: "Bash", toolInput: input.merging(["command": command]) { $1 },
                              toolResponse: response.merging(["stdout": stdout, "stderr": "", "interrupted": false]) { $1 }, projectRoot: root)
    }

    func testAnEmptySearchNamesOnlyDefinitionsThatAreStillThere() throws {
        let root = try project(["src/orders.py": orders, "src/gone.py": "def dropped_call():\n    return 1\n"])
        try ContextService().ensureIndexed(projectRoot: root)
        // Within the turn: one function moved down, one renamed, one file deleted.
        try write("src/orders.py", Data(("import os\n\n" + orders.replacingOccurrences(of: "cancel_order", with: "void_order")).utf8), root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("src/gone.py"))
        for name in ["cancel_order", "dropped_call"] {
            let search = try XCTUnwrap(bash("grep -rn \"\(name)\" src", root: root))
            XCTAssertTrue(search.isEmpty)
            XCTAssertNil(ContextService().searchFollowUp(search, projectRoot: root), name)
        }
        let search = try XCTUnwrap(bash("grep -rn \"place_order\" lib", root: root))
        XCTAssertEqual(ContextService().searchFollowUp(search, projectRoot: root)?.text,
                       "[ContextOS] 검색 결과는 0건이지만 색인에는 이 이름의 정의가 있습니다(검색 조건을 확인하세요):\n  src/orders.py:3 function `place_order`\n")
    }

    func testOutputSentElsewhereIsNotAnEmptySearch() throws {
        let root = try project([:])
        for command in ["grep -rn \"place_order\" src > hits.txt", "grep -rn \"place_order\" src >> hits.txt",
                        "grep -rn \"place_order\" src >/dev/null 2>&1", "grep -rn \"place_order\" src 1>hits.txt",
                        "grep -rn \"place_order\" src | sort > hits.txt"] {
            XCTAssertNil(bash(command, root: root), command)
        }
        XCTAssertNil(bash("grep -rn \"place_order\" src", input: ["run_in_background": true], root: root))
        XCTAssertNil(bash("grep -rn \"place_order\" src", response: ["backgroundTaskId": "b1"], root: root))
        // Errors sent away, or nothing in the background: read as before.
        XCTAssertEqual(bash("grep -rn \"place_order\" src 2>/dev/null", root: root)?.isEmpty, true)
        XCTAssertEqual(bash("grep -rn \"place_order\" src 2>&1", response: ["backgroundTaskId": NSNull()], root: root)?.isEmpty, true)
        // One search to a file beside one that printed: its names are not followed.
        let mixed = bash("grep -rn \"place_order\" src > a.txt; grep -rn \"cancel_order\" src", "src/a.py:1: cancel_order\n", root: root)
        XCTAssertEqual(mixed?.names, ["cancel_order"])
        XCTAssertEqual(mixed?.compound, true)
    }

    func testAVeryLargeFileIsNotParsedAfterASearch() throws {
        let filler = String(repeating: "# filler line for a large generated file\n", count: SearchFollowUp.maxFileBytes / 40)
        let root = try project(["src/huge.py": orders + filler, "src/small.py": "def small_call(x):\n    return x + 1\n"])
        try ContextService().ensureIndexed(projectRoot: root)
        let search = try XCTUnwrap(bash("grep -rnE \"place_order|small_call\" src", "src/z.py:1: x\n", root: root))
        let found = try XCTUnwrap(ContextService().searchFollowUp(search, projectRoot: root))
        XCTAssertEqual(found.keys, [SearchFollowUp.bodyKey("small_call")])
    }

    // MARK: - The outline before a large read

    func testAnyReadRuleShapeTurnsTheOutlineOff() throws {
        let root = try project([:])
        let home = try project([:])
        func rules(_ settings: String) throws -> Bool {
            try write(".claude/settings.json", Data(settings.utf8), root)
            return ReadOutline.hasReadRules(projectRoot: root, home: home, configDirectory: nil)
        }
        try XCTSkipIf(try rules("{}"), "this Mac has managed Read rules")
        XCTAssertTrue(try rules(#"{"permissions":{"deny":["Read(./x)", 5]}}"#))
        XCTAssertTrue(try rules(#"{"permissions":{"ask":"Read(./x)"}}"#))
        XCTAssertTrue(try rules(#"{"permissions":["Read"]}"#))
        XCTAssertFalse(try rules(#"{"permissions":{"deny":["Bash(rm:*)", 5],"ask":null}}"#))
        XCTAssertFalse(try rules(#"{"permissions":null}"#))
    }

    func testACRLFFileHasNoExtraLineInItsOutline() throws {
        let body = (0..<900).map { "def function_number_\($0)(value):\r\n    return value + \($0)  # a line long enough to count\r\n" }.joined()
        let root = try project(["src/big.py": body])
        let message = try XCTUnwrap(ReadOutline.message(path: "src/big.py", projectRoot: root))
        XCTAssertTrue(message.contains("1800줄"), String(message.prefix(200)))
    }

    // MARK: - The long-conversation notice

    func testACompactionStartsTheNoticeOverWhateverTheSizeIsNow() throws {
        let folder = try project([:])
        let transcript = folder.appendingPathComponent("session.jsonl"), state = folder.appendingPathComponent("notices.json")
        let flag = folder.appendingPathComponent("off")
        func time(_ minute: Int) -> String { String(format: "2026-12-20T10:%02d:00.000Z", minute) }
        func date(_ minute: Int) -> Date { Date(timeIntervalSince1970: TimeKeys.epoch(fromISO8601: time(minute))!) }
        for codex in [false, true] {
            var lines: [String] = []
            func request(_ tokens: Int) {
                lines.append(codex
                    ? #"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":\#(tokens)}}}}"#
                    : #"{"type":"assistant","message":{"usage":{"input_tokens":2,"cache_read_input_tokens":\#(tokens)}}}"#)
            }
            func compaction(_ minute: Int?) {
                let stamp = minute.map { #","timestamp":"\#(time($0))""# } ?? ""
                lines.append(codex ? #"{"type":"compacted","payload":{"message":""}\#(stamp)}"#
                                   : #"{"type":"system","subtype":"compact_boundary"\#(stamp)}"#)
            }
            func notice(_ minute: Int) throws -> String? {
                try (lines.joined(separator: "\n") + "\n").write(to: transcript, atomically: true, encoding: .utf8)
                var input: [String: Any] = ["hook_event_name": "UserPromptSubmit", "session_id": "s-\(codex)",
                                            "transcript_path": transcript.path, "cwd": folder.path, "prompt": "다음"]
                if codex { input["turn_id"] = "t1"; input["model"] = "gpt-6.2-sol" }
                return LongSessionNotice.lineOnce(hookInput: input, state: state, flag: flag, now: date(minute))
            }
            request(210_000)
            XCTAssertNotNil(try notice(1))
            compaction(2); request(160_000)
            XCTAssertNil(try notice(3), "\(codex)")
            request(230_000)
            XCTAssertNotNil(try notice(4), "\(codex)")
            XCTAssertNil(try notice(5))
            // The same compaction, still in view, is not counted again.
            request(235_000)
            XCTAssertNil(try notice(6))
            // The prompt right after a compaction, and one whose line holds no time.
            compaction(nil)
            XCTAssertNil(try notice(7))
            request(220_000)
            XCTAssertNotNil(try notice(8), "\(codex)")
            // A word in a message is not a compaction.
            lines.append(#"{"type":"user","message":{"content":"compact_boundary"},"timestamp":"\#(time(9))"}"#)
            request(221_000)
            XCTAssertNil(try notice(10))
            // No prompt between the compaction and the size growing back.
            compaction(11); request(225_000)
            XCTAssertNotNil(try notice(12), "\(codex)")
            XCTAssertNil(try notice(13))
        }
    }
}
