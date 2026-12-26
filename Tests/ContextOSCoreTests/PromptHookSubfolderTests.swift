import Foundation
import XCTest
@testable import ContextOSCore

#if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
/// Hook answers for an agent standing below the project root: after
/// `cd backend`, or in a session started there. The project is still the
/// indexed folder above; only how its paths are written changes.
final class PromptHookSubfolderTests: XCTestCase {
    private var root: URL!
    private var absolute: String { root.standardizedFileURL.path }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-subfolder-\(UUID().uuidString)")
        try write("package.json", "{\"name\": \"shop\"}\n")
        try write("backend/app/orders.py", """
        def build_order(items, discount):
            total = sum(items)
            if discount:
                total = total - discount
            return {"total": total, "count": len(items)}


        def ship_order(order):
            return order
        """)
        try write("backend/app/api.py", "from app.orders import build_order\n\n\ndef create(items):\n    return build_order(items, 0)\n")
        try write("frontend/src/cart.ts", "export function cartTotal(items: number[]): number {\n  return items.length;\n}\n")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// As the hook builds it from an event's `cwd`.
    private func standing(in folder: String) -> AgentPaths {
        AgentPaths(projectRoot: root, workingDirectory: folder.isEmpty ? root : root.appendingPathComponent(folder))
    }

    private func addPytest(to environment: String) throws {
        let bin = root.appendingPathComponent(environment).appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: bin.appendingPathComponent("pytest"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent("python").path, withDestinationPath: "/nonexistent/python3")
    }

    // MARK: Paths

    func testAPathIsRelativeToTheAgentsFolderOrAbsolute() {
        let backend = standing(in: "backend")
        XCTAssertEqual(backend.shown("backend/app/orders.py"), "app/orders.py")
        XCTAssertEqual(standing(in: "backend/app").shown("backend/app/orders.py"), "orders.py")
        // Not under the agent's folder: `../frontend/…` would break at the next `cd`.
        XCTAssertEqual(backend.shown("frontend/src/cart.ts"), absolute + "/frontend/src/cart.ts")
        XCTAssertEqual(backend.shown("package.json"), absolute + "/package.json")
        // A name that only begins like the folder is not under it.
        XCTAssertEqual(backend.shown("backend.md"), absolute + "/backend.md")
        XCTAssertEqual(backend.shown("backend2/app.py"), absolute + "/backend2/app.py")
        // At the root, and for a folder outside the project, paths stay as the index holds them.
        XCTAssertEqual(standing(in: ""), .atRoot)
        XCTAssertEqual(AgentPaths(projectRoot: root, workingDirectory: root.deletingLastPathComponent()), .atRoot)
        XCTAssertEqual(AgentPaths.atRoot.shown("backend/app/orders.py"), "backend/app/orders.py")
        // The shell may spell a Korean folder decomposed; the index holds it composed.
        let composed = "문서", decomposed = composed.decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(Array(composed.unicodeScalars), Array(decomposed.unicodeScalars))
        XCTAssertEqual(standing(in: decomposed).shown(composed + "/설계.py"), "설계.py")
    }

    func testAFolderToEnterIsNamedOnlyWhenTheAgentIsNotInIt() {
        XCTAssertNil(AgentPaths.atRoot.entering(""))
        XCTAssertEqual(AgentPaths.atRoot.entering("backend"), "backend")
        XCTAssertNil(standing(in: "backend").entering("backend"))
        XCTAssertEqual(standing(in: "backend").entering("backend/app"), "app")
        XCTAssertEqual(standing(in: "backend/app").entering("backend"), absolute + "/backend")
        XCTAssertEqual(standing(in: "frontend").entering("backend"), absolute + "/backend")
        XCTAssertEqual(standing(in: "frontend").entering(""), absolute)
        XCTAssertEqual(standing(in: "backend/app").foldersBelowRoot, ["backend/app", "backend"])
        XCTAssertEqual(AgentPaths.atRoot.foldersBelowRoot, [])
    }

    // MARK: Prompt hints

    func testFileHintAndFunctionBodyNameTheFileFromTheAgentsFolder() throws {
        let service = ContextService(useGitSignals: false)
        let prompt = "orders.py 의 ship_order 를 고쳐줘"
        func body(_ path: String) -> String {
            "\n\(path) L8-9 `ship_order`:\n8: def ship_order(order):\n9:     return order\n"
        }
        let atRoot = try XCTUnwrap(service.promptContext(query: prompt, projectRoot: root))
        XCTAssertEqual(atRoot.text, "[ContextOS] 요청에 나온 이름이 있는 파일:\n- backend/app/orders.py  L8 ship_order\n" + body("backend/app/orders.py"))
        let inside = try XCTUnwrap(service.promptContext(query: prompt, projectRoot: root, paths: standing(in: "backend")))
        XCTAssertEqual(inside.text, "[ContextOS] 요청에 나온 이름이 있는 파일:\n- app/orders.py  L8 ship_order\n" + body("app/orders.py"))
        let outside = try XCTUnwrap(service.promptContext(query: prompt, projectRoot: root, paths: standing(in: "frontend")))
        XCTAssertEqual(outside.text, "[ContextOS] 요청에 나온 이름이 있는 파일:\n- \(absolute)/backend/app/orders.py  L8 ship_order\n" + body("\(absolute)/backend/app/orders.py"))
        // What the session is remembered to have been shown stays project-relative.
        for result in [atRoot, inside, outside] {
            XCTAssertEqual(result.shownPaths, ["backend/app/orders.py"])
            XCTAssertEqual(result.sentPaths, ["backend/app/orders.py"])
        }

        let body = try XCTUnwrap(service.promptContext(query: "`ship_order()` 가 주문을 그대로 돌려줘요", projectRoot: root,
                                                       paths: standing(in: "backend/app")))
        XCTAssertEqual(body.snippet, "\norders.py L8-9 `ship_order`:\n8: def ship_order(order):\n9:     return order\n")
        XCTAssertEqual(body.snippetName, "ship_order")
    }

    func testAWrittenPathIsAlsoReadFromTheAgentsFolder() throws {
        try write("src/util.py", "def root_helper():\n    return 1\n")
        try write("backend/src/util.py", "def backend_helper():\n    return 2\n")
        try write("frontend/src/util.py", "def frontend_helper():\n    return 3\n")
        try write("tools/src/util.py", "def tools_helper():\n    return 4\n")
        let service = ContextService(useGitSignals: false)
        let head = "[ContextOS] 요청에 나온 이름이 있는 파일:\n"
        // At the root the path is the root's file, as before.
        let atRoot = try XCTUnwrap(service.promptContext(query: "src/util.py 를 고쳐줘", projectRoot: root))
        XCTAssertEqual(atRoot.text, head + "- src/util.py\n")
        // In `backend` it may be either: the one under the agent's folder first, the root's too.
        let inside = try XCTUnwrap(service.promptContext(query: "src/util.py 를 고쳐줘", projectRoot: root, paths: standing(in: "backend")))
        XCTAssertEqual(inside.text, head + "- src/util.py\n- \(absolute)/src/util.py\n")
        XCTAssertEqual(inside.shownPaths, ["backend/src/util.py", "src/util.py"])
        // A bare file name four files answer to names none of them at the root …
        XCTAssertNil(try service.promptContext(query: "util.py 를 고쳐줘", projectRoot: root, paths: standing(in: "backend")))
        // … but the one in the folder the agent stands in is that file.
        let standingInIt = try XCTUnwrap(service.promptContext(query: "util.py 를 고쳐줘", projectRoot: root,
                                                               paths: standing(in: "frontend/src")))
        XCTAssertEqual(standingInIt.text, head + "- util.py\n")
        // With three, all are named, and the two-file cap keeps the one under the agent's folder.
        try FileManager.default.removeItem(at: root.appendingPathComponent("src/util.py"))
        let capped = try XCTUnwrap(service.promptContext(query: "util.py 를 고쳐줘", projectRoot: root, paths: standing(in: "frontend")))
        XCTAssertEqual(capped.shownPaths.first, "frontend/src/util.py")
        XCTAssertEqual(capped.shownPaths.count, 2)
        // A path that leaves the folder, a folder, or a file that is not there adds nothing.
        XCTAssertEqual(standing(in: "backend").filesNamedFromHere(in: "../src/util.py src missing/x.py /etc/hosts.txt", projectRoot: root), [])
        XCTAssertEqual(standing(in: "backend").filesNamedFromHere(in: "./src/util.py 와 app/orders.py", projectRoot: root),
                       ["backend/src/util.py", "backend/app/orders.py"])
        XCTAssertEqual(AgentPaths.atRoot.filesNamedFromHere(in: "src/util.py", projectRoot: root), [])
    }

    func testPromptSearchListsHitsFromTheAgentsFolder() throws {
        let service = ContextService(useGitSignals: false)
        let prompt = "`build_order` 가 할인을 두 번 빼고 cartTotal 은 개수를 돌려줘요"
        let atRoot = try XCTUnwrap(service.promptSearch(query: prompt, projectRoot: root))
        XCTAssertTrue(atRoot.text.contains("  backend/app/orders.py:1: def build_order(items, discount):\n"), atRoot.text)
        let inside = try XCTUnwrap(service.promptSearch(query: prompt, projectRoot: root, paths: standing(in: "backend")))
        XCTAssertTrue(inside.text.contains("  app/orders.py:1: def build_order(items, discount):\n"), inside.text)
        XCTAssertTrue(inside.text.contains("  app/api.py:5: return build_order(items, 0)\n"), inside.text)
        XCTAssertTrue(inside.text.contains("  \(absolute)/frontend/src/cart.ts:1: export function cartTotal"), inside.text)
        XCTAssertFalse(inside.text.contains("backend/app"), inside.text)
        // The hook compares these with the file hint's paths: both project-relative.
        XCTAssertEqual(inside.paths, atRoot.paths)
        XCTAssertEqual(inside.paths, ["backend/app/orders.py", "backend/app/api.py", "frontend/src/cart.ts"])
        XCTAssertEqual(inside.keys, atRoot.keys)

        // Lines past the listed six are grouped by file, named the same way.
        try write("backend/app/many.py", (1...9).map { "value_\($0) = build_order([\($0)], 0)\n" }.joined())
        let grouped = try XCTUnwrap(service.promptSearch(query: "`build_order` 를 쓰는 곳", projectRoot: root, paths: standing(in: "backend")))
        XCTAssertTrue(grouped.text.contains("\n  app/many.py: L"), grouped.text)
        XCTAssertFalse(grouped.text.contains("backend/app"), grouped.text)
    }

    // MARK: After a search

    func testSearchFollowUpNamesTheDefinitionFromTheAgentsFolder() throws {
        try ContextService().ensureIndexed(projectRoot: root)
        // As run in `backend`: grep's own paths are relative to that folder.
        let search = try XCTUnwrap(SearchFollowUp.search(
            toolName: "Bash", toolInput: ["command": #"grep -rn "build_order" app/api.py"#],
            toolResponse: ["stdout": "app/api.py:1:from app.orders import build_order\napp/api.py:5:    return build_order(items, 0)\n",
                           "stderr": "", "interrupted": false],
            projectRoot: root.appendingPathComponent("backend")))
        let atRoot = try XCTUnwrap(ContextService().searchFollowUp(search, projectRoot: root))
        XCTAssertTrue(atRoot.text.hasPrefix("[ContextOS] 정의: backend/app/orders.py:1 `build_order`\n1: def build_order"), atRoot.text)
        let inside = try XCTUnwrap(ContextService().searchFollowUp(search, projectRoot: root, paths: standing(in: "backend")))
        XCTAssertTrue(inside.text.hasPrefix("[ContextOS] 정의: app/orders.py:1 `build_order`\n1: def build_order"), inside.text)
        let outside = try XCTUnwrap(ContextService().searchFollowUp(search, projectRoot: root, paths: standing(in: "frontend")))
        XCTAssertTrue(outside.text.hasPrefix("[ContextOS] 정의: \(absolute)/backend/app/orders.py:1 `build_order`\n"), outside.text)
        XCTAssertEqual(inside.keys, atRoot.keys)

        // A body the search already printed is skipped by its lines, whatever
        // folder the paths in front of them are relative to.
        let printed = try XCTUnwrap(SearchFollowUp.search(
            toolName: "Bash", toolInput: ["command": #"grep -rn -A4 "def build_order" app"#],
            toolResponse: ["stdout": """
            app/orders.py:1:def build_order(items, discount):
            app/orders.py-2-    total = sum(items)
            app/orders.py-3-    if discount:
            app/orders.py-4-        total = total - discount
            app/orders.py-5-    return {"total": total, "count": len(items)}
            """, "stderr": "", "interrupted": false],
            projectRoot: root.appendingPathComponent("backend")))
        XCTAssertNil(ContextService().searchFollowUp(printed, projectRoot: root, paths: standing(in: "backend")))

        // Nothing found in the folder searched: where the project defines the name.
        let empty = try XCTUnwrap(SearchFollowUp.search(
            toolName: "Bash", toolInput: ["command": #"grep -rn "ship_order" src"#],
            toolResponse: ["stdout": "", "stderr": "", "interrupted": false], projectRoot: root.appendingPathComponent("frontend")))
        let found = try XCTUnwrap(ContextService().searchFollowUp(empty, projectRoot: root, paths: standing(in: "frontend")))
        XCTAssertTrue(found.text.hasSuffix("\n  \(absolute)/backend/app/orders.py:8 function `ship_order`\n"), found.text)
        let near = try XCTUnwrap(ContextService().searchFollowUp(empty, projectRoot: root, paths: standing(in: "backend")))
        XCTAssertTrue(near.text.hasSuffix("\n  app/orders.py:8 function `ship_order`\n"), near.text)
    }

    // MARK: Outline

    func testOutlineNamesTheFileFromTheAgentsFolder() throws {
        let source = (0..<80).map { index in
            "def step_\(index)(value):\n" + String(repeating: "    value = value * 1000 + 1234567\n", count: 8) + "    return value\n"
        }.joined(separator: "\n")
        try write("backend/app/big.py", source)
        let atRoot = try XCTUnwrap(ReadOutline.message(path: "backend/app/big.py", projectRoot: root))
        XCTAssertTrue(atRoot.contains("전달되지 않았습니다. backend/app/big.py는 "), atRoot)
        let inside = try XCTUnwrap(ReadOutline.message(path: "backend/app/big.py", projectRoot: root, paths: standing(in: "backend")))
        XCTAssertTrue(inside.contains("전달되지 않았습니다. app/big.py는 "), inside)
        XCTAssertEqual(inside, atRoot.replacingOccurrences(of: "backend/app/big.py", with: "app/big.py"))
        // The Read names the file by its absolute path, so the project-relative
        // path, and with it the once-per-session marker, does not depend on the folder.
        XCTAssertEqual(ReadOutline.wholeReadPath(input: ["file_path": root.appendingPathComponent("backend/app/big.py").path],
                                                 projectRoot: root), "backend/app/big.py")
    }

    // MARK: Test command

    func testTestCommandIsWrittenForTheFolderTheAgentStandsIn() throws {
        try addPytest(to: "backend/.venv")
        XCTAssertEqual(TestRunnerHint.line(projectRoot: root), "테스트 실행: cd backend && .venv/bin/python -m pytest -q")
        // In the environment's folder there is nothing to enter.
        XCTAssertEqual(TestRunnerHint.line(projectRoot: root, paths: standing(in: "backend")), "테스트 실행: .venv/bin/python -m pytest -q")
        // Below it or beside it, `cd backend` would fail: the absolute path.
        for folder in ["backend/app", "frontend", "frontend/src"] {
            XCTAssertEqual(TestRunnerHint.line(projectRoot: root, paths: standing(in: folder)),
                           "테스트 실행: cd \(absolute)/backend && .venv/bin/python -m pytest -q", folder)
        }
        // An environment at the root, from below it.
        try addPytest(to: ".venv")
        XCTAssertEqual(TestRunnerHint.line(projectRoot: root), "테스트 실행: .venv/bin/python -m pytest -q")
        XCTAssertEqual(TestRunnerHint.line(projectRoot: root, paths: standing(in: "backend/app")),
                       "테스트 실행: cd \(absolute) && .venv/bin/python -m pytest -q")

        // The rule files of the folder the agent stands in, and of those between
        // it and the root, are the user's instruction too.
        try write("backend/CLAUDE.md", "테스트는 `uv run pytest`로 돌립니다.\n")
        XCTAssertNil(TestRunnerHint.line(projectRoot: root, paths: standing(in: "backend")))
        XCTAssertNil(TestRunnerHint.line(projectRoot: root, paths: standing(in: "backend/app")))
        XCTAssertNotNil(TestRunnerHint.line(projectRoot: root, paths: standing(in: "frontend")))
        XCTAssertEqual(TestRunnerHint.line(projectRoot: root), "테스트 실행: .venv/bin/python -m pytest -q")   // at the root: as before
    }

    func testAnAbsolutePathThatNeedsQuotingIsNotWrittenIntoACommand() throws {
        let odd = root.appendingPathComponent("my project")
        try FileManager.default.createDirectory(at: odd.appendingPathComponent("src"), withIntermediateDirectories: true)
        let bin = odd.appendingPathComponent(".venv/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for tool in ["pytest", "python"] { try "#!/bin/sh\n".write(to: bin.appendingPathComponent(tool), atomically: true, encoding: .utf8) }
        // At the root nothing absolute is written, so the folder's name does not matter.
        XCTAssertEqual(TestRunnerHint.line(projectRoot: odd), "테스트 실행: .venv/bin/python -m pytest -q")
        XCTAssertNil(TestRunnerHint.line(projectRoot: odd, paths: AgentPaths(projectRoot: odd, workingDirectory: odd.appendingPathComponent("src"))))
    }

    func testTestCommandMarkerStaysInTheProjectRoot() throws {
        try addPytest(to: "backend/.venv")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".contextos"), withIntermediateDirectories: true)
        let marker = root.appendingPathComponent(".contextos/.hook-s.runner.json")
        XCTAssertEqual(TestRunnerHint.lineOnce(projectRoot: root, marker: marker, paths: standing(in: "backend")),
                       "테스트 실행: .venv/bin/python -m pytest -q")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        // Once per session, wherever the agent goes next.
        XCTAssertNil(TestRunnerHint.lineOnce(projectRoot: root, marker: marker))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("backend/.contextos").path))
    }

    // MARK: Notes

    func testANotesFilesAreNamedFromTheAgentsFolder() throws {
        let reply = ProjectMemory.remember(text: "주문 합계는 build_order 에서만 계산한다", kind: "rule",
                                           files: "backend/app/orders.py, frontend/src/cart.ts", replaces: nil, projectRoot: root)
        XCTAssertFalse(reply.isError, reply.text)
        let prompt = "주문 합계 계산을 고쳐줘"
        let atRoot = try XCTUnwrap(ProjectMemory.promptHint(prompt: prompt, projectRoot: root, excluding: []))
        XCTAssertTrue(atRoot.text.contains("(파일: backend/app/orders.py, frontend/src/cart.ts)"), atRoot.text)
        let inside = try XCTUnwrap(ProjectMemory.promptHint(prompt: prompt, projectRoot: root, excluding: [], paths: standing(in: "backend")))
        XCTAssertTrue(inside.text.contains("(파일: app/orders.py, \(absolute)/frontend/src/cart.ts)"), inside.text)
        XCTAssertEqual(inside.ids, atRoot.ids)
    }
}
#endif
