import XCTest
import Darwin
@testable import ContextOSCore

/// The prompt hook's first index: what it sees, and how long it waits.
final class IndexWarmupTests: XCTestCase {

    private var roots: [URL] = []

    override func tearDown() {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        roots = []
        super.tearDown()
    }

    private func makeProject() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-warmup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "def total(items):\n    return sum(items)\n".write(to: root.appendingPathComponent("app.py"), atomically: true, encoding: .utf8)
        try "[project]\nname = \"x\"\n".write(to: root.appendingPathComponent("pyproject.toml"), atomically: true, encoding: .utf8)
        roots.append(root)
        return root
    }

    /// Holds the indexer's lock as a running build would.
    private func holdLock(_ root: URL) throws -> Int32 {
        IndexWarmup.prepareFolder(projectRoot: root)
        let lock = open(root.appendingPathComponent(".contextos/index.lock").path, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(lock, 0)
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        return lock
    }

    func testStateFollowsTheIndexAndItsLock() throws {
        let root = try makeProject()
        XCTAssertEqual(IndexWarmup.state(projectRoot: root), .missing)
        // A lock with no index yet is a first build.
        let first = try holdLock(root)
        XCTAssertEqual(IndexWarmup.state(projectRoot: root), .building)
        close(first)
        try ContextService().ensureIndexed(projectRoot: root)
        XCTAssertEqual(IndexWarmup.state(projectRoot: root), .ready)
        // A lock on an existing index is a refresh: still ready, so the query
        // waits on the indexer's own lock instead of skipping the hint.
        let lock = try holdLock(root)
        XCTAssertEqual(IndexWarmup.state(projectRoot: root), .ready)
        close(lock)
        XCTAssertEqual(IndexWarmup.state(projectRoot: root), .ready)
    }

    func testTheFolderIsPreparedWithoutFollowingALink() throws {
        let root = try makeProject()
        XCTAssertTrue(IndexWarmup.prepareFolder(projectRoot: root))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(".contextos/.gitignore"), encoding: .utf8), "*\n")
        XCTAssertEqual(IndexWarmup.state(projectRoot: root), .missing)

        let linked = try makeProject(), elsewhere = try makeProject()
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent(".contextos"), withDestinationURL: elsewhere)
        XCTAssertFalse(IndexWarmup.prepareFolder(projectRoot: linked))
        XCTAssertEqual(IndexWarmup.state(projectRoot: linked), .unusable)
        XCTAssertFalse(IndexWarmup.ensureForPrompt(projectRoot: linked, executable: nil, wantsIndex: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent(".gitignore").path))
    }

    func testAPromptWaitsForARunningBuildOnlyUpToItsDeadline() throws {
        let root = try makeProject()
        // A first build in progress: the lock is held and no index exists yet.
        // The index is made here and set aside, to appear when the "build" ends.
        try ContextService().ensureIndexed(projectRoot: root)
        let index = root.appendingPathComponent(".contextos/index.sqlite")
        let aside = root.appendingPathComponent(".contextos/index.sqlite.aside")
        try FileManager.default.moveItem(at: index, to: aside)
        let lock = try holdLock(root)
        XCTAssertEqual(IndexWarmup.state(projectRoot: root), .building)

        var start = Date()
        XCTAssertFalse(IndexWarmup.ensureForPrompt(projectRoot: root, executable: nil, wantsIndex: true, waitSeconds: 0.3))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        // A prompt that names nothing does not wait at all.
        start = Date()
        XCTAssertFalse(IndexWarmup.ensureForPrompt(projectRoot: root, executable: nil, wantsIndex: false, waitSeconds: 5))
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)

        // The build finishing within the wait lets the prompt use the index.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            try? FileManager.default.moveItem(at: aside, to: index)
            close(lock)
        }
        start = Date()
        XCTAssertTrue(IndexWarmup.ensureForPrompt(projectRoot: root, executable: nil, wantsIndex: true, waitSeconds: 5))
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testAMissingIndexIsNotBuiltInsideTheHook() throws {
        let root = try makeProject()
        // No executable to start: nothing is built here, and the answer is "not now".
        XCTAssertFalse(IndexWarmup.ensureForPrompt(projectRoot: root, executable: nil, wantsIndex: true, waitSeconds: 0.2))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".contextos/.gitignore").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".contextos/index.sqlite").path))
    }

    func testOnlyPromptsThatNameSomethingWaitForTheIndex() throws {
        let root = try makeProject()
        for prompt in ["로그인이 왜 느린지 알려줘", "결제 금액 계산을 다시 확인해줘", "fix the login flow please"] {
            XCTAssertFalse(ContextService.promptMayUseIndex(query: prompt, projectRoot: root), prompt)
        }
        for prompt in ["app.py 의 total 을 고쳐줘", "`total` 이 틀려요", "\"주문 금액이 부족합니다\" 문구를 바꿔줘",
                       "computeTotal 이 이상해요", "Makefile 을 봐줘"] {
            XCTAssertTrue(ContextService.promptMayUseIndex(query: prompt, projectRoot: root), prompt)
        }
    }
}
