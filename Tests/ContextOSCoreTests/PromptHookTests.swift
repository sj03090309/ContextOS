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

        // Feeding back what the hook stored (`sentPaths`) as `excluding` drops
        // them — nothing new to inject, so a repeat prompt injects nothing.
        XCTAssertEqual(first.sentPaths, ["src/login.py"])
        let second = try service.promptContext(
            query: "fix `login`", projectRoot: root, excluding: Set(first.sentPaths))
        XCTAssertNil(second)
    }

    private func write(_ files: [String: String], to root: URL) throws {
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    func testFileNameWithAKoreanParticleIsStillAFileReference() throws {
        // The particle is written against the name; it is not the extension.
        XCTAssertEqual(TextTokens.fileReferences(in: "models.py를 고쳐줘"), ["models.py"])
        XCTAssertEqual(TextTokens.fileReferences(in: "README.md에 추가"), ["README.md"])
        XCTAssertEqual(TextTokens.fileReferences(in: "models.py에서 버그"), ["models.py"])
        XCTAssertEqual(TextTokens.fileReferences(in: "utils/models.py에서 버그가 나요"), ["utils/models.py"])
        XCTAssertEqual(TextTokens.fileReferences(in: "문서/설계.md는 그대로 두고 src/app.ts만"), ["문서/설계.md", "src/app.ts"])
        // A dotted symbol name is still not a file, with or without a particle.
        XCTAssertEqual(TextTokens.fileReferences(in: "SessionMemory.isUnchanged가 틀려요"), [])
        // The particle goes with the reference instead of becoming a query term.
        XCTAssertEqual(TextTokens.queryTerms(TextTokens.withoutFileReferences("utils/models.py에서 버그가 나요")), ["버그가", "나요"])
        XCTAssertEqual(TextTokens.withoutFileReferences("fix data.py and a.py now"), "fix   and   now")

        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(["utils/models.py": "def save(record):\n    return record\n",
                   "api/models.py": "def load(key):\n    return key\n",
                   "README.md": "# Demo\n\nInstall with pip.\n"], to: root)
        let service = ContextService(useGitSignals: false)
        func listed(_ prompt: String) throws -> Set<String> {
            Set(listedPaths(try XCTUnwrap(service.promptContext(query: prompt, projectRoot: root), prompt).text))
        }
        XCTAssertEqual(try listed("models.py를 고쳐줘"), ["api/models.py", "utils/models.py"])
        XCTAssertEqual(try listed("models.py에서 버그가 나요"), ["api/models.py", "utils/models.py"])
        XCTAssertEqual(try listed("README.md에 설치 방법을 추가해줘"), ["README.md"])
        // With its folder, only that one.
        XCTAssertEqual(try listed("utils/models.py에서 버그가 나요"), ["utils/models.py"])
        XCTAssertEqual(try listed("utils/models.py의 save가 None을 돌려줘요"), ["utils/models.py"])
    }

    func testAReferenceStartingInsideASkippedParticleDoesNotTrap() throws {
        // The second match begins at the `을` already skipped after the first;
        // the range between them ran backwards and ended the process.
        let prompt = "src/main.c++을src/main.cpp로 바꿔줘"
        XCTAssertEqual(TextTokens.fileReferences(in: prompt), ["src/main.c++", "을src/main.cpp"])
        XCTAssertEqual(TextTokens.withoutFileReferences(prompt), " src/main.cpp로 바꿔줘")

        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(["src/main.cpp": "int main() {\n    return 0;\n}\n"], to: root)
        let service = ContextService(useGitSignals: false)
        // The hook's path, then the ranking `get_relevant_context` and `read_optimized` use.
        XCTAssertNoThrow(try service.promptContext(query: prompt, projectRoot: root))
        XCTAssertEqual(try service.relevantContext(query: prompt, projectRoot: root, tokenBudget: 4_000).query, prompt)
    }

    func testAPromptNamingNothingAnswersBeforeTheIndexIsOpened() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService(useGitSignals: false)
        let state = root.appendingPathComponent(".contextos")
        let index = state.appendingPathComponent("index.sqlite")
        let plain = ["로그인이 왜 느린지 알려줘", "결제 금액 계산을 다시 확인해줘", "tests are slow, why?", "naturaltime을 고쳐줘"]

        // No `.contextos` yet: indexed as before, which makes the folder the
        // hook's once-per-session files go in.
        XCTAssertNil(try service.promptContext(query: plain[0], projectRoot: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: index.path))

        // With the folder there, a prompt with no file reference, code name
        // or capitalised word does not open or build the index.
        try FileManager.default.removeItem(at: state)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        for prompt in plain { XCTAssertNil(try service.promptContext(query: prompt, projectRoot: root), prompt) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))

        // Anything that could name a file still goes the whole way.
        XCTAssertEqual(listedPaths(try XCTUnwrap(service.promptContext(query: "login.py를 고쳐줘", projectRoot: root)).text), ["src/login.py"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: index.path))
        XCTAssertEqual(listedPaths(try XCTUnwrap(service.promptContext(query: "`charge` 가 틀려요", projectRoot: root)).text), ["src/billing.py"])
        try write(["Makefile": "test:\n\tpytest\n"], to: root)
        XCTAssertEqual(listedPaths(try XCTUnwrap(service.promptContext(query: "Makefile 좀 봐줘", projectRoot: root)).text), ["Makefile"])
        let absolute = root.standardizedFileURL.path + "/src/login.py"
        XCTAssertEqual(listedPaths(try XCTUnwrap(service.promptContext(query: absolute + " 열어줘", projectRoot: root)).text), ["src/login.py"])
    }

    func testBacktickedStemAndExtensionlessFileNameAreNamedFiles() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        // No symbol is called `optimizer`: only the file is.
        try write(["src/optimizer.py": "def run_passes(plan):\n    return plan\n",
                   "Makefile": "test:\n\tpytest -q\n",
                   "docker/Dockerfile": "FROM python:3.12\n"], to: root)
        let service = ContextService(useGitSignals: false)
        func listed(_ prompt: String) throws -> [String] {
            listedPaths(try XCTUnwrap(service.promptContext(query: prompt, projectRoot: root), prompt).text)
        }
        XCTAssertEqual(try listed("`optimizer`가 너무 느려요"), ["src/optimizer.py"])
        XCTAssertEqual(try listed("Makefile에 lint 타깃을 추가해줘"), ["Makefile"])
        XCTAssertEqual(try listed("the Dockerfile should pin its base image"), ["docker/Dockerfile"])
        // The same words as ordinary prose point at nothing.
        XCTAssertNil(try service.promptContext(query: "optimizer가 너무 느려요", projectRoot: root))
        XCTAssertNil(try service.promptContext(query: "makefile 문법이 헷갈려요", projectRoot: root))
    }

    func testProjectOrTargetNameInProseIsNotACodeName() throws {
        // The root folder carries the product's name, as does a type in it.
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-product-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: parent) }
        let flat = parent.appendingPathComponent("PhotoKit")
        try write(["Package.swift": "",
                   "PhotoKit.swift": "struct PhotoKit {\n    var albums: [String] = []\n}\n",
                   "AlbumStore.swift": "struct AlbumStore {\n    var items: [Int] = []\n}\n"], to: flat)
        // Another folder name, but a target of that name (case aside).
        let nested = parent.appendingPathComponent("checkout")
        try write(["Package.swift": "",
                   "Sources/photokit/PhotoKit.swift": "struct PhotoKit {\n    var albums: [String] = []\n}\n",
                   "Sources/photokit/AlbumStore.swift": "struct AlbumStore {\n    var items: [Int] = []\n}\n"], to: nested)
        let service = ContextService(useGitSignals: false)
        for (root, folder) in [(flat, ""), (nested, "Sources/photokit/")] {
            XCTAssertNil(try service.promptContext(query: "PhotoKit이 느려요", projectRoot: root), root.path)
            XCTAssertNil(try service.promptContext(query: "PhotoKit is slow on first launch", projectRoot: root), root.path)
            // Marked as code it is the type; any other CamelCase name still is one.
            for prompt in ["`PhotoKit` 구조체가 느려요", "PhotoKit() 초기화가 느려요", "self.PhotoKit 을 못 찾아요"] {
                XCTAssertEqual(listedPaths(try XCTUnwrap(service.promptContext(query: prompt, projectRoot: root), prompt).text),
                               [folder + "PhotoKit.swift"], prompt)
            }
            XCTAssertEqual(listedPaths(try XCTUnwrap(service.promptContext(query: "AlbumStore가 느려요", projectRoot: root)).text),
                           [folder + "AlbumStore.swift"])
            // Named as a file, it is a file.
            XCTAssertEqual(listedPaths(try XCTUnwrap(service.promptContext(query: "PhotoKit.swift가 느려요", projectRoot: root)).text),
                           [folder + "PhotoKit.swift"])
        }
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

    /// What the hook does with one prompt: the name gate first, then the
    /// search, told which lines the gate's body already carries.
    private func hookTexts(_ query: String, root: URL, shownFiles: Set<String> = []) throws -> (search: String, body: String?) {
        let service = ContextService(useGitSignals: false)
        let files = try service.promptContext(query: query, projectRoot: root, excluding: shownFiles)
        let search = try XCTUnwrap(service.promptSearch(query: query, projectRoot: root,
                                                        shown: [files?.snippetLines].compactMap { $0 }))
        return (search.text, files?.snippet)
    }

    func testAPointerIsWrittenOnlyWhenTheBodyGoesOutWithIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-hook-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(["src/page.py": "def render_page(user):\n    title = user.name\n    return title\n",
                   "src/site.py": "from page import render_page\n\nhome = render_page(None)\n"], to: root)
        let query = "render_page() 가 빈 사용자에서 실패합니다"
        let first = try hookTexts(query, root: root)
        XCTAssertTrue(first.search.contains("`render_page` 3곳(파일 2개):\n  src/page.py:1 (아래 본문)\n  src/site.py:3: home = render_page(None)\n"),
                      first.search)
        XCTAssertEqual(first.body, "\nsrc/page.py L1-3 `render_page`:\n1: def render_page(user):\n2:     title = user.name\n3:     return title\n")
        // The file was shown on an earlier prompt, so no body goes out: the
        // list must not point at one.
        let later = try hookTexts(query, root: root, shownFiles: ["src/page.py"])
        XCTAssertNil(later.body)
        XCTAssertTrue(later.search.contains("  src/page.py:1: def render_page(user):\n"), later.search)
        XCTAssertFalse(later.search.contains("아래 본문"), later.search)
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

    /// Shapes seen on this Mac (2026-12), with made-up content.
    func testHostWrappersInFrontAreDroppedAndTheTypedTextKept() {
        let artifact = "<artifact-view-context artifact=\"00000000-0000-0000-0000-000000000000\">\n"
            + "{\"context\":{\"files\":[\"src/login.py\"]}}\n(the artifact is open)\n</artifact-view-context>\n\n"
        let moved = "[Codex에서 옮겨온 대화 · 원래 제목: login.py 정리 · 시작일 2026-11-25 · 도구 실행 기록은 빠지고 대화 글만 담김]"
        let pr = "<create-pr-command>\n## Steps\n1. push `src/login.py`\n</create-pr-command>"
        let cases: [(String, String)] = [
            (artifact + "색을 바꿔줘", "색을 바꿔줘"),
            ("\n " + artifact + artifact + "두 번째", "두 번째"),
            (moved + "\n\nQ: 이전 대화", "Q: 이전 대화"),
            (moved + "\r\n질문", "질문"),
            // Decomposed Hangul in the header is the same header.
            (moved.decomposedStringWithCanonicalMapping + "\n본문", "본문"),
            (pr, ""),
            // No end: where the typed text starts is unknown, so nothing is read.
            ("<artifact-view-context artifact=\"x\">\n{\"files\":[\"src/login.py\"]}", ""),
            (artifact + moved + "\n남은 글", "남은 글")
        ]
        for (prompt, expected) in cases {
            XCTAssertEqual(ContextService.userText(of: prompt).trimmingCharacters(in: .whitespacesAndNewlines), expected, prompt)
        }
        // Typed text is returned untouched, wrapper-like words and all.
        for typed in ["login.py 고쳐줘", "fix <artifact-view-context> parsing", "<artifact-view-contextual> 태그",
                      "[Codex에서 옮겨온 대화 · 제목만 있고 닫히지 않음\n다음 줄]", "<pasted_content lines=\"3\">\nlog\n", "  앞 공백 그대로"] {
            XCTAssertEqual(ContextService.userText(of: typed), typed)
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
    private func makeProject() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-hintcap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "".write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        let words: [String] = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf"]
        for word in words {
            let source = "struct \(word.capitalized)Store {\n    var items: [Int] = []\n}\n"
            try source.write(to: root.appendingPathComponent(word.capitalized + ".swift"), atomically: true, encoding: .utf8)
        }
        return root
    }

    // Both tests do what the hook does between prompts: store the hint's
    // `sentPaths` and pass them back as `excluding`.

    func testHintListsAtMostTwoFilesOneLineEachAndTheRestNextTime() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService(useGitSignals: false)
        let query: String = "AlphaStore BravoStore CharlieStore DeltaStore 를 하나로 합쳐줘"
        let first = try XCTUnwrap(service.promptContext(query: query, projectRoot: root))
        let lines = first.text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        // The heading and two files, one line each: nothing else.
        XCTAssertEqual(lines.count, 3, first.text)
        XCTAssertEqual(lines.first, "[ContextOS] 요청에 나온 이름이 있는 파일:")
        let listed = lines.dropFirst()
        XCTAssertTrue(listed.allSatisfy { $0.hasPrefix("- ") && $0.contains("  L1 ") }, first.text)
        // What is remembered as sent is what the hint lists, not the two
        // named files the cap left out.
        XCTAssertEqual(first.shownPaths, listed.map { String($0.dropFirst(2).prefix { $0 != " " }) })
        XCTAssertEqual(first.sentPaths, first.shownPaths)
        // So those two are offered on the next prompt, and then nothing is left.
        let second = try XCTUnwrap(service.promptContext(query: query, projectRoot: root, excluding: Set(first.sentPaths)))
        XCTAssertEqual(second.shownPaths.count, 2)
        XCTAssertEqual(second.text.split(separator: "\n").filter { $0.hasPrefix("- ") }.count, 2)
        XCTAssertTrue(Set(second.shownPaths).isDisjoint(with: first.shownPaths))
        // Only the four named files count, not the three the prompt left out.
        XCTAssertEqual(Set(second.sentPaths), ["Alpha.swift", "Bravo.swift", "Charlie.swift", "Delta.swift"])
        XCTAssertNil(try service.promptContext(query: query, projectRoot: root, excluding: Set(second.sentPaths)))
    }

    func testThirdNamedFileIsShownOnTheNextPrompt() throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ContextService(useGitSignals: false)
        let query: String = "AlphaStore BravoStore CharlieStore 를 하나로 합쳐줘"
        let named: Set<String> = ["Alpha.swift", "Bravo.swift", "Charlie.swift"]
        let first = try XCTUnwrap(service.promptContext(query: query, projectRoot: root))
        XCTAssertEqual(first.shownPaths.count, 2)
        XCTAssertEqual(first.sentPaths, first.shownPaths)
        let left = named.subtracting(first.shownPaths)
        XCTAssertEqual(left.count, 1)
        // The file that did not fit was never sent, so it comes now.
        let second = try XCTUnwrap(service.promptContext(query: query, projectRoot: root, excluding: Set(first.sentPaths)))
        XCTAssertEqual(Set(second.shownPaths), left)
        XCTAssertEqual(Set(second.sentPaths), named)
        // The earlier two stay remembered: the third prompt repeats nothing.
        XCTAssertNil(try service.promptContext(query: query, projectRoot: root, excluding: Set(second.sentPaths)))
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

    func testLineIsLeftOutWhenARuleFileSpeaksOfRunningTests() throws {
        // The user's own rule wins when it already gives the environment's
        // path or tells of another way to run tests.
        let rules = [
            "테스트는 `.venv/bin/python -m pytest -q`로 돌립니다.\n", "Run .venv/bin/pytest before committing.\n",
            "Tests: `venv/bin/python -m pytest`\n", "Tests: `uv run pytest`\n", "- 테스트: uv run python -m unittest\n",
            "poetry run python -m unittest 로 확인합니다.\n", "Run tox before pushing.\n", "테스트는 `make test`로 돌립니다.\n",
            "nox -s tests\n", "Use Hatch: `hatch test`.\n"
        ]
        // Naming pytest without saying where it is leaves the agent to try
        // `python3 -m pytest` first: the line still goes out.
        let mentions = [
            "`pytest -q` cover the complete local suite.\n", "# 규칙\n- pytest를 씁니다.\n",
            "Run `python -m pytest tests/` before committing.\n"
        ]
        for file in ["CLAUDE.md", "AGENTS.md", ".claude/CLAUDE.md", "CLAUDE.local.md"] {
            for text in rules {
                let root = try makeProject()
                defer { try? FileManager.default.removeItem(at: root) }
                try FileManager.default.createDirectory(at: root.appendingPathComponent(".claude"), withIntermediateDirectories: true)
                try text.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
                XCTAssertNil(TestRunnerHint.line(projectRoot: root), "\(file): \(text)")
            }
            // Rules that say nothing about running tests leave the line in,
            // as do words that only contain a runner's name.
            for text in mentions + ["# 규칙\n- 커밋 메시지는 영어로 씁니다.\n- toxic 표현, equinox, hatchling, makefile 은 무관합니다.\n"] {
                let root = try makeProject()
                defer { try? FileManager.default.removeItem(at: root) }
                try FileManager.default.createDirectory(at: root.appendingPathComponent(".claude"), withIntermediateDirectories: true)
                try text.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
                XCTAssertEqual(TestRunnerHint.line(projectRoot: root), "테스트 실행: .venv/bin/python -m pytest -q", "\(file): \(text)")
            }
        }
        // Only those four: a rule file somewhere else in the project is not read,
        // and a linked `.claude` is not followed.
        let root = try makeProject()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-runner-rules-\(UUID().uuidString)")
        defer { for url in [root, outside] { try? FileManager.default.removeItem(at: url) } }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try rules[0].write(to: root.appendingPathComponent("docs/CLAUDE.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try rules[0].write(to: outside.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".claude"), withDestinationURL: outside)
        XCTAssertEqual(TestRunnerHint.line(projectRoot: root), "테스트 실행: .venv/bin/python -m pytest -q")
    }

    func testEnvironmentInTheOneFolderUnderTheRootIsEnteredFirst() throws {
        let root = try makeProject(environment: nil)
        defer { try? FileManager.default.removeItem(at: root) }
        try addPytest(to: root.appendingPathComponent("backend/.venv"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("frontend/src"), withIntermediateDirectories: true)
        XCTAssertEqual(TestRunnerHint.line(projectRoot: root), "테스트 실행: cd backend && .venv/bin/python -m pytest -q")
        // Naming pytest alone, at the root or in the folder, keeps the line.
        try "`pytest -q` cover the complete local suite.\n".write(to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try "# backend\n- pytest 로 확인합니다.\n".write(to: root.appendingPathComponent("backend/CLAUDE.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(TestRunnerHint.line(projectRoot: root), "테스트 실행: cd backend && .venv/bin/python -m pytest -q")
        // The folder's own rule file giving the path, or the root's, leaves it out.
        try "Run `.venv/bin/python -m pytest` here.\n".write(to: root.appendingPathComponent("backend/AGENTS.md"), atomically: true, encoding: .utf8)
        XCTAssertNil(TestRunnerHint.line(projectRoot: root))
        try FileManager.default.removeItem(at: root.appendingPathComponent("backend/AGENTS.md"))
        try "테스트: `cd backend && uv run pytest`\n".write(to: root.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
        XCTAssertNil(TestRunnerHint.line(projectRoot: root))
        // Another folder's rule file is not this environment's.
        try FileManager.default.removeItem(at: root.appendingPathComponent("CLAUDE.md"))
        try "Run `.venv/bin/python -m pytest`.\n".write(to: root.appendingPathComponent("frontend/AGENTS.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(TestRunnerHint.line(projectRoot: root), "테스트 실행: cd backend && .venv/bin/python -m pytest -q")

        // `venv` is named as it is; an environment at the root still comes first.
        let undotted = try makeProject(environment: nil)
        defer { try? FileManager.default.removeItem(at: undotted) }
        try addPytest(to: undotted.appendingPathComponent("api-server_v2.1/venv"))
        XCTAssertEqual(TestRunnerHint.line(projectRoot: undotted), "테스트 실행: cd api-server_v2.1 && venv/bin/python -m pytest -q")
        try addPytest(to: undotted.appendingPathComponent(".venv"))
        XCTAssertEqual(TestRunnerHint.line(projectRoot: undotted), "테스트 실행: .venv/bin/python -m pytest -q")
    }

    func testTwoFoldersOrAnOddFolderNameAreNotGuessed() throws {
        let two = try makeProject(environment: nil)
        defer { try? FileManager.default.removeItem(at: two) }
        try addPytest(to: two.appendingPathComponent("backend/.venv"))
        try addPytest(to: two.appendingPathComponent("worker/venv"))
        XCTAssertNil(TestRunnerHint.line(projectRoot: two))
        try FileManager.default.removeItem(at: two.appendingPathComponent("worker"))
        XCTAssertEqual(TestRunnerHint.line(projectRoot: two), "테스트 실행: cd backend && .venv/bin/python -m pytest -q")

        // A name that would need quoting in a shell command is not written.
        for name in ["my backend", "백엔드", "back;end", "$(x)", "-backend"] {
            let root = try makeProject(environment: nil)
            defer { try? FileManager.default.removeItem(at: root) }
            try addPytest(to: root.appendingPathComponent(name).appendingPathComponent(".venv"))
            XCTAssertNil(TestRunnerHint.line(projectRoot: root), name)
            // Nor does a plain-named second one make it a single choice.
            try addPytest(to: root.appendingPathComponent("backend/.venv"))
            XCTAssertNil(TestRunnerHint.line(projectRoot: root), name)
        }

        // Hidden folders, `node_modules`, linked folders and deeper levels are not looked into.
        let root = try makeProject(environment: nil)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-runner-folder-\(UUID().uuidString)")
        defer { for url in [root, outside] { try? FileManager.default.removeItem(at: url) } }
        for folder in [".cache/.venv", "node_modules/.venv", "services/api/.venv"] { try addPytest(to: root.appendingPathComponent(folder)) }
        try addPytest(to: outside.appendingPathComponent(".venv"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)
        XCTAssertNil(TestRunnerHint.line(projectRoot: root))
        // An environment without pytest in it is not one.
        try addPytest(to: root.appendingPathComponent("backend/.venv"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("backend/.venv/bin/pytest"))
        XCTAssertNil(TestRunnerHint.line(projectRoot: root))
    }

    func testOnlyTheFirstSixtyFourFoldersAreLookedAt() throws {
        let root = try makeProject(environment: nil)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<TestRunnerHint.maximumFolders {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(String(format: "a%03d", index)), withIntermediateDirectories: true)
        }
        try addPytest(to: root.appendingPathComponent("zz-last/.venv"))
        XCTAssertNil(TestRunnerHint.line(projectRoot: root))
        try FileManager.default.removeItem(at: root.appendingPathComponent("a000"))
        XCTAssertEqual(TestRunnerHint.line(projectRoot: root), "테스트 실행: cd zz-last && .venv/bin/python -m pytest -q")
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
