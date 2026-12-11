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

    func testPromptContextListsRelevantFilesWithSymbols() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }

        let result = try ContextService().promptContext(query: "fix login", projectRoot: root)
        let hint = try XCTUnwrap(result).text
        XCTAssertTrue(hint.contains("[ContextOS]"))
        XCTAssertTrue(hint.contains("src/login.py"))
        XCTAssertTrue(hint.contains("login"))            // a key symbol is listed
        XCTAssertTrue(hint.contains("read_optimized"))   // points at the body tool
        XCTAssertFalse(hint.contains("src/billing.py"))  // unrelated file omitted
    }

    func testPromptContextNilWhenNothingRelevant() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        // A query with no lexical/graph signal in this project.
        let result = try ContextService().promptContext(query: "quantum chromodynamics", projectRoot: root)
        XCTAssertNil(result)
    }

    func testPromptContextExcludesPreviouslyInjectedFiles() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService()

        let first = try XCTUnwrap(service.promptContext(query: "fix login", projectRoot: root))
        XCTAssertTrue(first.text.contains("src/login.py"))

        // Feeding the previous turn's files as `excluding` drops them — nothing
        // new to inject, so a repeat prompt injects nothing.
        let second = try service.promptContext(
            query: "fix login", projectRoot: root, excluding: Set(first.allPaths))
        XCTAssertNil(second)
    }

    private func listedPaths(_ hint: String) -> [String] {
        hint.split(separator: "\n").filter { $0.hasPrefix("- ") }.map { String($0.dropFirst(2).prefix { $0 != " " }) }
    }

    func testHintListsTheMatchedFileEvenWhenItIsLargerThanABundle() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        // The matched function alone is ~3,500 tokens: more than the 2,500 the
        // hint's bundle used to hold, which then listed only what it imports.
        let body = (0..<500).map { "    total += lines[\($0)] * 1\n" }.joined()
        try ("from money import round_cents\n\ndef invoice_total(lines):\n    total = 0\n" + body + "    return round_cents(total)\n")
            .write(to: root.appendingPathComponent("src/invoice.py"), atomically: true, encoding: .utf8)
        try "def round_cents(value):\n    return round(value, 2)\n"
            .write(to: root.appendingPathComponent("src/money.py"), atomically: true, encoding: .utf8)

        let hint = try XCTUnwrap(ContextService(useGitSignals: false)
            .promptContext(query: "invoice total is wrong", projectRoot: root)).text
        XCTAssertEqual(listedPaths(hint).first, "src/invoice.py")
        XCTAssertTrue(hint.contains("invoice_total"))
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
            query: "slugify should keep unicode spaces; run the tests", projectRoot: root)).text
        let listed = listedPaths(hint)
        XCTAssertEqual(listed.first, "src/slugify.py")
        XCTAssertTrue(listed.contains("tests/test_slugify.py"))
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
    func testHintListsAtMostFourFilesAndTheRestNextTime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-hintcap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "".write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        let words: [String] = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf"]
        for word in words {
            let source = "func \(word)Handler() -> Int {\n    return 1\n}\n"
            try source.write(to: root.appendingPathComponent(word.capitalized + ".swift"), atomically: true, encoding: .utf8)
        }
        let service = ContextService(useGitSignals: false)
        let query: String = words.joined(separator: " ") + " handlers"
        let first = try XCTUnwrap(service.promptContext(query: query, projectRoot: root))
        let listed = first.text.split(separator: "\n").filter { $0.hasPrefix("- ") }
        XCTAssertEqual(listed.count, 4)
        XCTAssertGreaterThan(first.allPaths.count, 4)
        // Files not shown this time are still offered on the next prompt.
        let shown = Set(listed.map { String($0.dropFirst(2).prefix { $0 != " " }) })
        let second = try XCTUnwrap(service.promptContext(query: query, projectRoot: root, excluding: shown))
        let next = second.text.split(separator: "\n").filter { $0.hasPrefix("- ") }
        XCTAssertFalse(next.isEmpty)
        XCTAssertTrue(next.allSatisfy { line in !shown.contains(String(line.dropFirst(2).prefix { $0 != " " })) })
    }
}
