import XCTest
@testable import ContextOSCore

final class PromptContextTests: XCTestCase {

    private func makeProject() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("contextos-hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        try """
        def login(user, password):
            return check(user, password)
        def check(user, password):
            return True
        """.write(to: root.appendingPathComponent("src/login.py"), atomically: true, encoding: .utf8)
        try "def charge(amount):\n    return amount\n"
            .write(to: root.appendingPathComponent("src/billing.py"), atomically: true, encoding: .utf8)
        return root
    }

    func testHintListsOnlyTheFileThePromptNames() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }

        let result = try ContextService().promptContext(query: "login.py 에서 check 가 항상 True 를 돌려줘요", projectRoot: root)
        let hint = try XCTUnwrap(result).text
        // One short heading, then one line per file: the path and where the
        // words of the prompt are defined in it.
        XCTAssertEqual(hint, "[ContextOS] 요청에 나온 이름이 있는 파일:\n- src/login.py  L3 check\n")
        XCTAssertFalse(hint.contains("read_optimized"))   // no run ever followed that advice
        XCTAssertFalse(hint.contains("src/billing.py"))   // unrelated file omitted
    }

    func testPromptContextNilWhenNothingRelevant() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        // A query with no lexical/graph signal in this project.
        let result = try ContextService().promptContext(query: "quantum chromodynamics", projectRoot: root)
        XCTAssertNil(result)
    }

    func testPlainWordsAndPartialMatchesGiveNoHint() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try "def login_user_session(user):\n    return user\n\ndef optimize(plan):\n    return plan\n"
            .write(to: root.appendingPathComponent("src/session.py"), atomically: true, encoding: .utf8)
        let service = ContextService(useGitSignals: false)
        // `login` and `optimize` are whole symbol names here, but the prompts
        // write them as ordinary words; "test" and "로그인" only match by term.
        for prompt in ["fix login", "로그인 테스트가 왜 느린지 최적화 방법 알려줘", "optimize 방법 알려줘", "run the test for billing"] {
            XCTAssertNil(try service.promptContext(query: prompt, projectRoot: root), prompt)
        }
        // A name written as code that is only part of a symbol's name (`~`).
        XCTAssertNil(try service.promptContext(query: "login_user 가 None 을 돌려줘요", projectRoot: root))
        // The same words written as code do point at their files.
        XCTAssertEqual(listedPaths(try XCTUnwrap(service.promptContext(query: "`optimize` 방법 알려줘", projectRoot: root)).text),
                       ["src/session.py"])
        XCTAssertEqual(listedPaths(try XCTUnwrap(service.promptContext(query: "login_user_session 고쳐줘", projectRoot: root)).text),
                       ["src/session.py"])
    }

    func testPromptContextExcludesPreviouslyInjectedFiles() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService()

        let first = try XCTUnwrap(service.promptContext(query: "fix `login`", projectRoot: root))
        XCTAssertTrue(first.text.contains("src/login.py"))

        // Feeding the previous turn's files as `excluding` drops them — nothing
        // new to inject, so a repeat prompt injects nothing.
        let second = try service.promptContext(
            query: "fix `login`", projectRoot: root, excluding: Set(first.allPaths))
        XCTAssertNil(second)
    }

    private func listedPaths(_ hint: String) -> [String] {
        hint.split(separator: "\n").filter { $0.hasPrefix("- ") }.map { String($0.dropFirst(2).prefix { $0 != " " }) }
    }

    func testHintListsTheNamedFileNotWhatItImports() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        // The named function alone is ~3,500 tokens: more than the 2,500 the
        // hint's bundle once held, which then listed only what it imports.
        let body = (0..<500).map { "    total += lines[\($0)] * 1\n" }.joined()
        try ("from money import round_cents\n\ndef invoice_total(lines):\n    total = 0\n" + body + "    return round_cents(total)\n")
            .write(to: root.appendingPathComponent("src/invoice.py"), atomically: true, encoding: .utf8)
        try "def round_cents(value):\n    return round(value, 2)\n"
            .write(to: root.appendingPathComponent("src/money.py"), atomically: true, encoding: .utf8)

        let hint = try XCTUnwrap(ContextService(useGitSignals: false)
            .promptContext(query: "invoice_total is wrong", projectRoot: root)).text
        XCTAssertEqual(listedPaths(hint), ["src/invoice.py"])   // not money.py, reached only by import
        XCTAssertTrue(hint.contains("- src/invoice.py  L3 invoice_total\n"), hint)
        XCTAssertFalse(hint.contains("미포함"))
    }

    func testHintListsImplementationBeforeTests() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tests"), withIntermediateDirectories: true)
        try "def slugify(text):\n    return text.lower()\n"
            .write(to: root.appendingPathComponent("src/slugify.py"), atomically: true, encoding: .utf8)
        // The test matches more of the request's words, so it ranks higher.
        try ("from src.slugify import slugify\n\ndef test_slugify_unicode_spaces():\n    assert slugify('a b')\n\n"
             + "def test_slugify_unicode_dashes():\n    assert slugify('a-b')\n")
            .write(to: root.appendingPathComponent("tests/test_slugify.py"), atomically: true, encoding: .utf8)

        let hint = try XCTUnwrap(ContextService(useGitSignals: false).promptContext(
            query: "`slugify` should keep unicode spaces; test_slugify_unicode_spaces fails", projectRoot: root)).text
        XCTAssertEqual(listedPaths(hint), ["src/slugify.py", "tests/test_slugify.py"])
    }

    func testSimilarSymbolInAnotherLanguageIsNotListed() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let files: [String: String] = [
            "web/format.ts": "export function formatDuration(ms: number): string {\n  return String(ms)\n}\n",
            // The same name in another case, and longer names that contain it.
            "server/format.go": "package server\n\nfunc FormatDuration(ms int) string {\n\treturn \"\"\n}\n\nfunc formatDurationShort(ms int) string {\n\treturn \"\"\n}\n\nfunc ParseConfig(path string) string {\n\treturn path\n}\n",
            "ios/Format.swift": "func formatDurationText(_ ms: Int) -> String {\n    return \"\"\n}\n"
        ]
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let service = ContextService(useGitSignals: false)
        let hint = try XCTUnwrap(service.promptContext(query: "formatDuration 이 0초일 때 빈 문자열을 돌려줘요", projectRoot: root)).text
        XCTAssertEqual(listedPaths(hint), ["web/format.ts"])
        XCTAssertTrue(hint.contains("- web/format.ts  L1 formatDuration\n"), hint)
        // With no file spelling it as written, a name that differs only in case is the one meant.
        let other = try XCTUnwrap(service.promptContext(query: "parseConfig 가 빈 경로에서 죽어요", projectRoot: root)).text
        XCTAssertEqual(listedPaths(other), ["server/format.go"])
    }

    func testNameDefinedInManyFilesIsNotAPointer() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        for screen in ["Home", "Detail", "Settings", "Profile"] {
            try "class \(screen)Screen {\n    func viewDidLoad() {\n    }\n}\n"
                .write(to: root.appendingPathComponent("src/\(screen)Screen.swift"), atomically: true, encoding: .utf8)
        }
        let service = ContextService(useGitSignals: false)
        XCTAssertNil(try service.promptContext(query: "viewDidLoad 에서 가끔 멈춰요", projectRoot: root))
        // A file named beside it still is.
        let hint = try XCTUnwrap(service.promptContext(query: "HomeScreen 의 viewDidLoad 에서 가끔 멈춰요", projectRoot: root)).text
        XCTAssertEqual(listedPaths(hint), ["src/HomeScreen.swift"])
    }

    func testHostGeneratedPromptsAreRecognised() {
        let generated: [String] = [
            "<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>",
            "  \n<agent-message from=\"a1\">report</agent-message>",
            "<cross-session-message from-session=\"s1\">hello</cross-session-message>",
            "<system-reminder>context</system-reminder>",
            "<ci-monitor-event>failed</ci-monitor-event>",
            "<side-sessions-event>done</side-sessions-event>",
            "<local-command-stdout>ok</local-command-stdout>",
            "<bash-input>ls</bash-input>",
            "<heartbeat/>",
            "[Request interrupted by user]",
            "[SYSTEM NOTIFICATION - NOT USER INPUT]\nbackground task finished",
            "Another Claude session sent a message while you were working:"
        ]
        for prompt in generated {
            XCTAssertTrue(ContextService.isHostGeneratedPrompt(prompt), prompt)
        }
        // A person may mention the same words, paste markup, or start a list.
        let typed: [String] = [
            "로그인 함수 고쳐줘",
            "fix the <task-notification> parsing in the hook",
            "<div> 태그 닫는 부분 수정해줘",
            "Another approach: rename the session reader",
            "[x] 체크박스 렌더링 수정",
            "/code-review",
            ""
        ]
        for prompt in typed {
            XCTAssertFalse(ContextService.isHostGeneratedPrompt(prompt), prompt)
        }
    }
}

final class PromptHookInstallTests: XCTestCase {

    private func tempSettings() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("contextos-settings-\(UUID().uuidString)")
            .appendingPathComponent("settings.json")
    }

    func testInstallCreatesUserPromptSubmitHook() throws {
        let url = tempSettings()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let hadPrior = try ClaudeIntegration.installPromptHook(at: url, contextosBinaryPath: "/opt/ctx/contextos")
        XCTAssertFalse(hadPrior)

        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let hooks = root?["hooks"] as? [String: Any]
        for event in ["UserPromptSubmit", "Stop"] {   // both are installed
            let groups = hooks?[event] as? [[String: Any]]
            let entry = ((groups?.first?["hooks"]) as? [[String: Any]])?.first
            XCTAssertEqual(entry?["command"] as? String, "/opt/ctx/contextos hook", "\(event) hook")
            XCTAssertNil(entry?["args"], "Claude Code may drop args; the subcommand must be in the command")
        }
    }

    func testInstallPreservesOtherSettingsAndHooks() throws {
        let url = tempSettings()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"""
        {"model":"opus","hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"/other/tool"}]}],"Stop":[{"hooks":[{"type":"command","command":"/beep"}]}]}}
        """#.write(to: url, atomically: true, encoding: .utf8)

        try ClaudeIntegration.installPromptHook(at: url, contextosBinaryPath: "/opt/ctx/contextos")

        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertEqual(root?["model"] as? String, "opus")
        let hooks = root?["hooks"] as? [String: Any]
        XCTAssertNotNil(hooks?["Stop"], "other hook events must survive")
        let ups = hooks?["UserPromptSubmit"] as? [[String: Any]]
        XCTAssertEqual(ups?.count, 2, "existing UserPromptSubmit hook preserved + ours appended")
        let commands = ups?.compactMap { (($0["hooks"] as? [[String: Any]])?.first)?["command"] as? String }
        XCTAssertEqual(Set(commands ?? []), ["/other/tool", "/opt/ctx/contextos hook"])
    }

    func testReinstallIsIdempotent() throws {
        let url = tempSettings()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        try ClaudeIntegration.installPromptHook(at: url, contextosBinaryPath: "/opt/ctx/contextos")
        let hadPrior = try ClaudeIntegration.installPromptHook(at: url, contextosBinaryPath: "/new/path/contextos")
        XCTAssertTrue(hadPrior, "second run should report it replaced an existing entry")

        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let ups = ((root?["hooks"] as? [String: Any])?["UserPromptSubmit"]) as? [[String: Any]]
        XCTAssertEqual(ups?.count, 1, "must update in place, not stack duplicate ContextOS hooks")
        let cmd = (((ups?.first?["hooks"]) as? [[String: Any]])?.first)?["command"] as? String
        XCTAssertEqual(cmd, "/new/path/contextos hook")
    }
}

final class PromptHintCapTests: XCTestCase {
    func testHintListsAtMostTwoFilesOneLineEachAndTheRestNextTime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-hintcap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "".write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        let words: [String] = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf"]
        for word in words {
            let source = "struct \(word.capitalized)Store {\n    var items: [Int] = []\n}\n"
            try source.write(to: root.appendingPathComponent(word.capitalized + ".swift"), atomically: true, encoding: .utf8)
        }
        let service = ContextService(useGitSignals: false)
        let query: String = "AlphaStore BravoStore CharlieStore DeltaStore 를 하나로 합쳐줘"
        let first = try XCTUnwrap(service.promptContext(query: query, projectRoot: root))
        let lines = first.text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        // The heading and two files, one line each: nothing else.
        XCTAssertEqual(lines.count, 3, first.text)
        XCTAssertEqual(lines.first, "[ContextOS] 요청에 나온 이름이 있는 파일:")
        let listed = lines.dropFirst()
        XCTAssertTrue(listed.allSatisfy { $0.hasPrefix("- ") && $0.contains("  L1 ") }, first.text)
        // Only the four named files count, not the three the prompt left out.
        XCTAssertEqual(Set(first.allPaths), ["Alpha.swift", "Bravo.swift", "Charlie.swift", "Delta.swift"])
        // Files not shown this time are still offered on the next prompt.
        let shown = Set(listed.map { String($0.dropFirst(2).prefix { $0 != " " }) })
        let second = try XCTUnwrap(service.promptContext(query: query, projectRoot: root, excluding: shown))
        let next = second.text.split(separator: "\n").filter { $0.hasPrefix("- ") }
        XCTAssertEqual(next.count, 2)
        XCTAssertTrue(next.allSatisfy { line in !shown.contains(String(line.dropFirst(2).prefix { $0 != " " })) })
    }
}

final class TestRunnerHintTests: XCTestCase {
    private func makeProject(environment: String? = ".venv") throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".contextos"), withIntermediateDirectories: true)
        try "[project]\nname = \"demo\"\n".write(to: root.appendingPathComponent("pyproject.toml"), atomically: true, encoding: .utf8)
        if let environment { try addPytest(to: root.appendingPathComponent(environment)) }
        return root
    }

    private func addPytest(to environment: URL) throws {
        let bin = environment.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: bin.appendingPathComponent("pytest"), atomically: true, encoding: .utf8)
        // As in a real environment, `python` is a link; it is never followed.
        try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent("python").path, withDestinationPath: "/nonexistent/python3")
    }

    func testLineOnlyWhenTheProjectHasItsOwnPytest() throws {
        let plain = try makeProject(environment: nil)
        let dotted = try makeProject()
        let undotted = try makeProject(environment: "venv")
        defer { for root in [plain, dotted, undotted] { try? FileManager.default.removeItem(at: root) } }
        XCTAssertNil(TestRunnerHint.line(projectRoot: plain))
        XCTAssertEqual(TestRunnerHint.line(projectRoot: dotted), "테스트 실행: .venv/bin/python -m pytest -q")
        XCTAssertEqual(TestRunnerHint.line(projectRoot: undotted), "테스트 실행: venv/bin/python -m pytest -q")
        // An environment without pytest installed says nothing about the runner.
        try FileManager.default.removeItem(at: dotted.appendingPathComponent(".venv/bin/pytest"))
        XCTAssertNil(TestRunnerHint.line(projectRoot: dotted))
    }

    func testEnvironmentLinkedFromOutsideTheProjectIsNotUsed() throws {
        let root = try makeProject(environment: nil)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-runner-outside-\(UUID().uuidString)")
        defer { for url in [root, outside] { try? FileManager.default.removeItem(at: url) } }
        try addPytest(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".venv"), withDestinationURL: outside)
        XCTAssertNil(TestRunnerHint.line(projectRoot: root))
    }

    func testLineIsLeftOutWhenARuleFileAlreadyGivesIt() throws {
        for (file, text) in [("CLAUDE.md", "테스트는 `.venv/bin/python -m pytest -q`로 돌립니다.\n"), ("AGENTS.md", "Run .venv/bin/pytest before committing.\n")] {
            let root = try makeProject()
            defer { try? FileManager.default.removeItem(at: root) }
            try "# 규칙\n- pytest를 씁니다.\n".write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
            XCTAssertNotNil(TestRunnerHint.line(projectRoot: root), file)   // naming pytest is not the command
            try text.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
            XCTAssertNil(TestRunnerHint.line(projectRoot: root), file)
        }
    }

    func testLineGoesOutOncePerSession() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent(".contextos/.hook-session-1.runner.json")
        let second = root.appendingPathComponent(".contextos/.hook-session-2.runner.json")
        XCTAssertEqual(TestRunnerHint.lineOnce(projectRoot: root, marker: first), "테스트 실행: .venv/bin/python -m pytest -q")
        XCTAssertNil(TestRunnerHint.lineOnce(projectRoot: root, marker: first))
        XCTAssertNil(TestRunnerHint.lineOnce(projectRoot: root, marker: first))
        XCTAssertNotNil(TestRunnerHint.lineOnce(projectRoot: root, marker: second))   // another session

        // A project that is not indexed yet gets no folder made for the marker.
        let fresh = try makeProject()
        defer { try? FileManager.default.removeItem(at: fresh) }
        try FileManager.default.removeItem(at: fresh.appendingPathComponent(".contextos"))
        XCTAssertNil(TestRunnerHint.lineOnce(projectRoot: fresh, marker: fresh.appendingPathComponent(".contextos/.hook-s.runner.json")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.appendingPathComponent(".contextos").path))
        // A project without pytest leaves no marker behind.
        let plain = try makeProject(environment: nil)
        defer { try? FileManager.default.removeItem(at: plain) }
        let marker = plain.appendingPathComponent(".contextos/.hook-s.runner.json")
        XCTAssertNil(TestRunnerHint.lineOnce(projectRoot: plain, marker: marker))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
}
