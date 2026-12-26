import XCTest
import Foundation
@testable import ContextOSCore

/// Memory, session summary, usage record and requested folders: the
/// 2026-12-26 audit findings that are not about secrets.
final class AuditHooksMCPServiceTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() {
        folders.forEach { try? FileManager.default.removeItem(at: $0) }
        folders = []
    }

    private func project(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-audit-service-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        folders.append(root)
        for (path, content) in files { try write(path, content, root) }
        return root
    }

    private func write(_ path: String, _ content: String, _ root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private func git(_ arguments: String..., in root: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"] + arguments
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
    }

    // MARK: - Memory

    func testReplacingAReplacementKeepsTheFirstNoteHidden() throws {
        let main = try project(["a.txt": "a\n"])
        try git("init", "-q", in: main)
        try git("add", ".", in: main)
        try git("commit", "-qm", "first", in: main)
        let worktree = try project([:]).appendingPathComponent("linked")
        try git("worktree", "add", "-q", worktree.path, in: main)
        try write(MemoryNotes.relativePath, "# ContextOS 기억\n\n## m2abcd3 · 결정 · 2026-12-02\n배포는 main 브랜치에서만 합니다.\n", worktree)
        func replace(_ id: String, _ text: String) throws -> String {
            try XCTUnwrap(ProjectMemory.remember(text: text, kind: nil, files: nil, replaces: id, projectRoot: worktree).savedID)
        }
        let second = try replace("m2abcd3", "배포는 release 브랜치에서만 합니다.")
        let third = try replace(second, "배포는 tag에서만 합니다.")
        _ = try replace(third, "배포는 CI가 합니다.")
        let recalled = ProjectMemory.recall(query: nil, limit: 10, projectRoot: worktree).text
        XCTAssertTrue(recalled.contains("CI가"), recalled)
        for old in ["main 브랜치", "release 브랜치", "tag에서만"] { XCTAssertFalse(recalled.contains(old), recalled) }
        let shared = try String(contentsOf: main.appendingPathComponent(MemoryNotes.relativePath), encoding: .utf8)
        XCTAssertTrue(shared.contains("대체함: \(third), \(second), m2abcd3"), shared)
    }

    func testMarksThatChangeTheMeaningAreNotIgnoredAsDuplicates() {
        func same(_ a: String, _ b: String) -> Bool { MemoryNotes.duplicateKey(a) == MemoryNotes.duplicateKey(b) }
        for (a, b) in [("C++로 작성한다", "C로 작성한다"), ("C#으로 작성한다", "C로 작성한다"), ("node >= 20 필요", "node <= 20 필요"),
                       ("기본값은 -1", "기본값은 1"), ("버전 1.2를 쓴다", "버전 12를 쓴다"), ("a/b를 고친다", "ab를 고친다"),
                       ("!important를 쓴다", "important를 쓴다"), ("a != b 확인", "a = b 확인"), ("포트 80 81", "포트 8081"),
                       (".env를 읽는다", "env를 읽는다"), ("--force로 푸시", "force로 푸시"), ("50% 이하", "50 이하")] {
            XCTAssertFalse(same(a, b), "\(a) / \(b)")
        }
        for (a, b) in [("Use  pnpm, not npm.", "use pnpm not npm"), ("이유:npm", "이유: npm"), ("테스트를 먼저 쓴다!!!", "테스트를 먼저 쓴다"),
                       ("\"main\" 브랜치만", "main 브랜치만"), ("배포 — 금요일 금지", "배포 금요일 금지"), ("`swift test` 실행.", "swift test 실행")] {
            XCTAssertTrue(same(a, b), "\(a) / \(b)")
        }
    }

    func testALongRequestIsMatchedWithNotesOnItsFirstWords() {
        let note = MemoryNote(id: "m1abcd2", kind: .rule, day: "2026-12-01", text: "배포는 release 브랜치에서만 합니다")
        let log = (0..<4_000).map { "word\(String($0, radix: 36))q" }.joined(separator: " ")
        XCTAssertEqual(MemoryNotes.rank([note], query: "release 배포 \(log)").first?.note.id, note.id)
        XCTAssertTrue(MemoryNotes.rank([note], query: "\(log) release 배포").isEmpty)
    }

    // MARK: - restore_session

    func testAnUncheckedRepositoryIsNotCalledCleanOrMissing() throws {
        let root = try project(["app.py": "x = 1\n", "config/secrets.yml": "a: 1\n"])
        XCTAssertTrue(ContextService().sessionSnapshot(projectRoot: root).contains("Not a git repository."))
        try git("init", "-q", in: root)
        try git("add", ".", in: root)
        try git("commit", "-qm", "first", in: root)
        XCTAssertTrue(ContextService().sessionSnapshot(projectRoot: root).contains("Working tree: clean"))

        // Only a sensitive file changed: not clean, and not named.
        try write("config/secrets.yml", "a: 2\n", root)
        var text = ContextService().sessionSnapshot(projectRoot: root)
        XCTAssertFalse(text.contains("clean"), text)
        XCTAssertFalse(text.contains("secrets"), text)
        XCTAssertTrue(text.contains("민감 파일 변경 1개"), text)
        try write("app.py", "x = 2\n", root)
        text = ContextService().sessionSnapshot(projectRoot: root)
        XCTAssertTrue(text.contains("Uncommitted changes (1)") && text.contains("M app.py") && text.contains("민감 파일 변경 1개"), text)

        // A setting that could start a program: git is not run, and that is said.
        let copy = try project(["app.py": "x = 1\n"])
        try git("init", "-q", in: copy)
        try git("config", "alias.st", "status", in: copy)
        text = ContextService().sessionSnapshot(projectRoot: copy)
        XCTAssertTrue(text.contains("Git: 상태를 확인하지 않았습니다"), text)
        XCTAssertFalse(text.contains("Not a git repository") || text.contains("clean"), text)

        // A `.git` git cannot open.
        let broken = try project([".git/HEAD": "nonsense\n", "app.py": "x = 1\n"])
        text = ContextService().sessionSnapshot(projectRoot: broken)
        XCTAssertTrue(text.contains("Git: 상태를 확인하지 못했습니다"), text)
    }

    // MARK: - Usage record

    func testAProjectsRecentRequestsAreFoundBehindOtherProjects() throws {
        let store = try UsageStore(path: ":memory:")
        func event(_ project: String, _ query: String, _ at: Double) -> UsageEvent {
            UsageEvent(timestamp: at, project: project, query: query, selectedTokens: 1, fullTokens: 2, contextScore: 50, fileCount: 1)
        }
        for i in 0..<7 { try store.record(event("/p/mine", "mine \(i)", Double(i))) }
        for i in 0..<80 { try store.record(event("/p/other", "other", Double(100 + i))) }
        XCTAssertEqual(store.recentEvents(project: "/p/mine", limit: 5).map(\.query), ["mine 6", "mine 5", "mine 4", "mine 3", "mine 2"])
        XCTAssertTrue(store.recentEvents(project: "/p/none", limit: 5).isEmpty)
        XCTAssertEqual(store.recentEvents(limit: 3).map(\.project), ["/p/other", "/p/other", "/p/other"])
    }

    func testCountsThatCannotBeRealDoNotBreakTheTotals() throws {
        let store = try UsageStore(path: ":memory:")
        for _ in 0..<3 {
            try store.record(UsageEvent(timestamp: 10, project: "/p", query: "q", selectedTokens: 5, fullTokens: Int.max,
                                        contextScore: 1, fileCount: 1))
        }
        XCTAssertEqual(try store.checkedSavingsTotals(since: 0).totalSaved, 3 * (UsageStore.maximumEventTokens - 5))
        XCTAssertEqual(store.recentEvents().first?.fullTokens, UsageStore.maximumEventTokens)
        // A row written before the limit.
        let file = try project([:]).appendingPathComponent("usage.sqlite")
        _ = try UsageStore(path: file.path)
        let sqlite = Process()
        sqlite.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        sqlite.arguments = [file.path, String(repeating: "INSERT INTO usage (ts, project, query, selected, full, score, files) VALUES (10, '/p', 'q', 1, \(Int.max), 1, 1);", count: 2)]
        try sqlite.run()
        sqlite.waitUntilExit()
        XCTAssertEqual(sqlite.terminationStatus, 0)
        let old = try UsageStore(path: file.path)
        XCTAssertEqual(try old.checkedSavingsTotals(since: 0).totalSaved, 2 * UsageStore.maximumEventTokens)
        XCTAssertEqual(old.summary().totalSaved, 2 * UsageStore.maximumEventTokens)

        let huge = ToolCallTotals(calls: .max, receiptSent: .max, receiptMatched: .max, bodiesElided: .max, incomplete: .max)
        XCTAssertEqual(huge + huge, huge)
        XCTAssertTrue(ToolCallReport.text(totals: ["recall": huge, "remember": huge], days: 7, firstDay: "a", lastDay: "b").contains("recall"))
    }

    func testASavingIsOfferedForRecordingOnlyWhenThereIsOne() {
        let root = URL(fileURLWithPath: "/p")
        XCTAssertNil(ContextService.deliveryEvent(query: "q", projectRoot: root, fullTokens: 10, deliveredTokens: 10, contextScore: 1, fileCount: 1))
        XCTAssertEqual(ContextService.deliveryEvent(query: "q", projectRoot: root, fullTokens: 10, deliveredTokens: 4,
                                                    contextScore: 1, fileCount: 1, omitted: 2)?.savedTokens, 6)
        // An incomplete answer has no baseline (0), and still shows as a delivery.
        let incomplete = ContextService.deliveryEvent(query: "q", projectRoot: root, fullTokens: 0, deliveredTokens: 10,
                                                      contextScore: 1, fileCount: 1, omitted: 2)
        XCTAssertEqual(incomplete?.omitted, 2)
        XCTAssertEqual(incomplete?.savedTokens, 0)
    }

    // MARK: - The outline heading

    func testTheOutlineBlamesTheBudgetOnlyWhenItWasTheBudget() throws {
        let root = try project(["src/big.py": "def big_one(x):\n    return x\n"])
        try ContextService().ensureIndexed(projectRoot: root)
        func outline(_ tokens: Int) -> String {
            let file = ScoredFile(path: "src/big.py", language: .python, score: 1, estimatedTokens: tokens, reasons: [])
            return ContextService().appendingSignatureOutline(to: "", for: [file], projectRoot: root, tokenBudget: 500)
        }
        XCTAssertTrue(outline(5_000).hasPrefix("// 시그니처 목차 (본문 예산 초과)\n// src/big.py\n"), outline(5_000))
        XCTAssertTrue(outline(20).hasPrefix("// 시그니처 목차 (본문 생략)\n// src/big.py\n"), outline(20))
    }

    // MARK: - A folder asked for as the project

    func testAFolderTheProjectLeavesOutIsNotOpenedAsAProject() throws {
        let root = try project([
            ".gitignore": "private-data/\n/build\n!packages/keep\n", "packages/.gitignore": "generated\nkeep\n",
            "private-data/deep/a.py": "x = 1\n", "backend/app.py": "x = 1\n", "packages/generated/a.py": "x = 1\n",
            "packages/keep/a.py": "x = 1\n", "private-data/checkout/.git/HEAD": "ref: refs/heads/main\n",
            "private-data/checkout/src/a.py": "x = 1\n", ".git/config": "[core]\n"
        ])
        func refusal(_ path: String, from start: String = "") -> String? {
            ContextService.refusalToOpen(root.appendingPathComponent(path), workingDirectory: start.isEmpty ? root : root.appendingPathComponent(start))
        }
        for path in ["private-data", "private-data/deep", "packages/generated", "packages/keep"] {
            XCTAssertTrue(refusal(path)?.contains(".gitignore") == true, path)
        }
        XCTAssertTrue(refusal(".git")?.contains(".git") == true)
        XCTAssertNotNil(refusal(".git/hooks"))
        for path in ["", "backend", "packages", "private-data/checkout", "private-data/checkout/src"] {
            XCTAssertNil(refusal(path), path)
        }
        // Started in the folder itself, or below the one asked for.
        XCTAssertNil(refusal("private-data", from: "private-data"))
        XCTAssertNil(refusal("private-data/deep", from: "private-data"))
        XCTAssertNil(refusal("", from: "backend"))

        // Allowed by the user by name; a folder around the project allows nothing more.
        func allowed(_ path: String, _ folder: URL) -> String? {
            ContextService.refusalToOpen(root.appendingPathComponent(path), workingDirectory: root, allowedRoots: [folder])
        }
        XCTAssertNil(allowed("private-data/deep", root.appendingPathComponent("private-data")))
        XCTAssertNotNil(allowed("private-data", root))
        XCTAssertNotNil(allowed("private-data", root.deletingLastPathComponent()))
        XCTAssertNotNil(allowed(".git", root.appendingPathComponent(".git")))
    }
}
