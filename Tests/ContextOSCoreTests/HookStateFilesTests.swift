import Foundation
import XCTest
import Darwin
@testable import ContextOSCore

#if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
final class HookStateFilesTests: XCTestCase {
    private var root: URL!
    private var state: URL { root.appendingPathComponent(".contextos") }
    private let now = Date()
    private let day: TimeInterval = 24 * 60 * 60

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hook-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// A file in `.contextos` last written `days` before `now`.
    @discardableResult
    private func make(_ name: String, daysOld days: Double, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? state).appendingPathComponent(name)
        try Data("[]".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * day)], ofItemAtPath: url.path)
        return url
    }

    private func names() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: state.path)) }

    func testOnlyStateFilesOlderThanThirtyDaysAreRemoved() throws {
        let stale = [".hook-a.json", ".hook-a.model.json", ".hook-a.notes.json", ".hook-a.runner.json", ".outline-0123456789abcdef"]
        let recent = [".hook-b.json", ".hook-b.model.json", ".outline-fedcba9876543210"]
        // As old as the stale ones, but not the hook's per-session files.
        let others = ["index.sqlite", "index.sqlite-wal", "memory.md", ".gitignore", "rules.md",
                      ".hook-a.model.json.123.tmp", "hook-a.json", ".hooks.json", "outline-abc", ".hook-a.txt"]
        for name in stale + others { try make(name, daysOld: 31) }
        for name in recent { try make(name, daysOld: 29) }
        // A folder and a link under a state file's name stay, as does the link's target.
        let folder = state.appendingPathComponent(".outline-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = try make("outside.json", daysOld: 31, in: root)
        let link = state.appendingPathComponent(".hook-linked.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let old = timeval(tv_sec: Int(now.timeIntervalSince1970 - 31 * day), tv_usec: 0)
        XCTAssertEqual(lutimes(link.path, [old, old]), 0)
        XCTAssertEqual(lutimes(folder.path, [old, old]), 0)

        XCTAssertEqual(HookStateFiles.removeStale(in: state, now: now), stale.count)
        XCTAssertEqual(try names(), Set(recent + others + [".outline-folder", ".hook-linked.json"]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(HookStateFiles.removeStale(in: state, now: now), 0)
    }

    func testAtMostTwoHundredAtATime() throws {
        for index in 0..<(HookStateFiles.maximumRemovals + 5) { try make(".outline-\(index)", daysOld: 40) }
        XCTAssertEqual(HookStateFiles.removeStale(in: state, now: now), HookStateFiles.maximumRemovals)
        XCTAssertEqual(try names().count, 5)
        XCTAssertEqual(HookStateFiles.removeStale(in: state, now: now), 5)
    }

    func testALinkedOrMissingFolderIsLeftAlone() throws {
        let real = root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let file = try make(".hook-a.json", daysOld: 60, in: real)
        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)
        XCTAssertEqual(HookStateFiles.removeStale(in: linked, now: now), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(HookStateFiles.removeStale(in: root.appendingPathComponent("missing"), now: now), 0)
    }

    func testASessionsFirstModelRecordClearsStaleFilesAndLaterOnesDoNot() throws {
        try make(".hook-old.json", daysOld: 45)
        let record = state.appendingPathComponent(SessionModel.fileName(sessionID: "new"))
        XCTAssertTrue(SessionModel.record(model: "claude-opus-5-5", contextWindow: nil, at: record))
        XCTAssertEqual(try names(), [record.lastPathComponent])

        // The same session again, unchanged or with another model: no sweep.
        try make(".hook-older.json", daysOld: 45)
        XCTAssertFalse(SessionModel.record(model: "claude-opus-5-5", contextWindow: nil, at: record))
        XCTAssertTrue(SessionModel.record(model: "claude-sonnet-5-5", contextWindow: nil, at: record))
        XCTAssertTrue(try names().contains(".hook-older.json"))
        // Another session's first record does.
        let other = state.appendingPathComponent(SessionModel.fileName(sessionID: "other"))
        XCTAssertTrue(SessionModel.record(model: "claude-opus-5-5", contextWindow: nil, at: other))
        XCTAssertEqual(try names(), [record.lastPathComponent, other.lastPathComponent])
    }

    func testTheTestCommandMarkerClearsStaleFilesWhenItIsCreated() throws {
        try "[project]\nname = \"demo\"\n".write(to: root.appendingPathComponent("pyproject.toml"), atomically: true, encoding: .utf8)
        let bin = root.appendingPathComponent(".venv/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for tool in ["pytest", "python"] { try "#!/bin/sh\n".write(to: bin.appendingPathComponent(tool), atomically: true, encoding: .utf8) }
        // Really older than thirty days: this path uses the clock.
        func makeOld(_ name: String) throws {
            let url = state.appendingPathComponent(name)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-45 * day)], ofItemAtPath: url.path)
        }
        try makeOld(".outline-old")
        try makeOld("memory.md")
        let marker = state.appendingPathComponent(".hook-s.runner.json")
        XCTAssertNotNil(TestRunnerHint.lineOnce(projectRoot: root, marker: marker))
        XCTAssertEqual(try names(), [".hook-s.runner.json", "memory.md"])
        // Already sent this session: nothing is created, so nothing is swept.
        try makeOld(".outline-older")
        XCTAssertNil(TestRunnerHint.lineOnce(projectRoot: root, marker: marker))
        XCTAssertTrue(try names().contains(".outline-older"))
    }
}
#endif
