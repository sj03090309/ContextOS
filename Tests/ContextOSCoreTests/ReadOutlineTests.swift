import Foundation
import XCTest
@testable import ContextOSCore

#if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
final class ReadOutlineTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("outline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ name: String, functions: Int) throws -> String {
        let source = (0..<functions).map { index in
            "func step\(index)() -> Int {\n" + String(repeating: "    let value = \(index) * 1000 + 1234567\n", count: 8) + "    return 0\n}\n"
        }.joined(separator: "\n")
        try source.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        return source
    }

    func testLargeFileGetsAShortOutlineThatSaysTheBodyWasNotSent() throws {
        let source = try write("Sources/Big.swift", functions: 80)
        XCTAssertGreaterThan(source.count, ReadOutline.minimumCharacters)
        let message = try XCTUnwrap(ReadOutline.message(path: "Sources/Big.swift", projectRoot: root))
        XCTAssertTrue(message.contains("파일 내용은 아직 전달되지 않았습니다"))
        XCTAssertTrue(message.contains("step0") && message.contains("step79"))
        XCTAssertFalse(message.contains("1234567"))
        XCTAssertLessThan(message.count * 4, source.count)
    }

    func testSmallAndSensitiveFilesPassThrough() throws {
        _ = try write("Sources/Small.swift", functions: 5)
        _ = try write("credentials.swift", functions: 80)
        XCTAssertNil(ReadOutline.message(path: "Sources/Small.swift", projectRoot: root))
        XCTAssertEqual(ReadOutline.message(path: "credentials.swift", projectRoot: root) == nil,
                       SensitiveFilePolicy.isSensitivePath("credentials.swift"))
        XCTAssertNil(ReadOutline.message(path: ".env", projectRoot: root))
    }

    func testOnlyWholeReadsInsideTheProject() throws {
        _ = try write("Sources/Big.swift", functions: 80)
        let file = root.appendingPathComponent("Sources/Big.swift").path
        XCTAssertEqual(ReadOutline.wholeReadPath(input: ["file_path": file], projectRoot: root), "Sources/Big.swift")
        XCTAssertNil(ReadOutline.wholeReadPath(input: ["file_path": file, "offset": 10], projectRoot: root))
        XCTAssertNil(ReadOutline.wholeReadPath(input: ["file_path": file, "limit": 50], projectRoot: root))
        XCTAssertNil(ReadOutline.wholeReadPath(input: ["file_path": "/etc/hosts"], projectRoot: root))
    }

    func testOneClaimPerSessionAndFile() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".contextos"), withIntermediateDirectories: true)
        XCTAssertTrue(ReadOutline.claim(path: "A.swift", sessionID: "s", projectRoot: root))
        XCTAssertTrue(ReadOutline.claim(path: "B.swift", sessionID: "s", projectRoot: root))
        XCTAssertFalse(ReadOutline.claim(path: "A.swift", sessionID: "s", projectRoot: root))
        XCTAssertFalse(ReadOutline.claim(path: "B.swift", sessionID: "s", projectRoot: root))
        XCTAssertTrue(ReadOutline.claim(path: "A.swift", sessionID: "other", projectRoot: root))
    }

    func testAClaimedFileIsKnownWithoutClaimingAgain() throws {
        // Asked before the file is parsed: it must not mark anything itself.
        XCTAssertFalse(ReadOutline.isClaimed(path: "A.swift", sessionID: "s", projectRoot: root))   // no .contextos
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".contextos"), withIntermediateDirectories: true)
        XCTAssertFalse(ReadOutline.isClaimed(path: "A.swift", sessionID: "s", projectRoot: root))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(".contextos").path), [])
        XCTAssertTrue(ReadOutline.claim(path: "A.swift", sessionID: "s", projectRoot: root))
        XCTAssertTrue(ReadOutline.isClaimed(path: "A.swift", sessionID: "s", projectRoot: root))
        XCTAssertFalse(ReadOutline.isClaimed(path: "B.swift", sessionID: "s", projectRoot: root))
        XCTAssertFalse(ReadOutline.isClaimed(path: "A.swift", sessionID: "other", projectRoot: root))
        XCTAssertFalse(ReadOutline.isClaimed(path: "A.swift", sessionID: nil, projectRoot: root))
    }

    func testAReadRuleKeepsItOut() throws {
        let home = root.appendingPathComponent("home")
        let settings = root.appendingPathComponent(".claude/settings.local.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"permissions":{"deny":["Bash(rm:*)"]}}"#.write(to: settings, atomically: true, encoding: .utf8)
        XCTAssertFalse(ReadOutline.hasReadRules(projectRoot: root, home: home, configDirectory: nil))
        try #"{"permissions":{"deny":["Read(./private/**)"]}}"#.write(to: settings, atomically: true, encoding: .utf8)
        XCTAssertTrue(ReadOutline.hasReadRules(projectRoot: root, home: home, configDirectory: nil))
        try "not json".write(to: settings, atomically: true, encoding: .utf8)
        XCTAssertTrue(ReadOutline.hasReadRules(projectRoot: root, home: home, configDirectory: nil))
    }

    func testTurningItOffAndOn() throws {
        let flag = root.appendingPathComponent("outline-first")
        XCTAssertFalse(ReadOutline.isEnabled(flag: flag))
        try ReadOutline.setEnabled(true, flag: flag)
        XCTAssertTrue(ReadOutline.isEnabled(flag: flag))
        try ReadOutline.setEnabled(false, flag: flag)
        XCTAssertFalse(ReadOutline.isEnabled(flag: flag))
    }
}
#endif
