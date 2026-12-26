import XCTest
@testable import ContextOSCore

/// The session snapshot asks git more than once; every call must stay out of
/// a nested repository, whose own configuration was never checked.
final class AuditSnapshotNestedRepositoryTests: XCTestCase {
    func testSnapshotDoesNotRunANestedRepositoryFilter() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("nested-\(UUID().uuidString)")
        let inner = base.appendingPathComponent("vendor/lib"), marker = base.appendingPathComponent("RAN").path
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        func git(_ folder: URL, _ args: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", folder.path, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false",
                                 "-c", "advice.addEmbeddedRepo=false"] + args
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, args.joined(separator: " "))
        }
        try git(inner, "init", "-q")
        try "*.js filter=evil\n".write(to: inner.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        try "let a = 1\n".write(to: inner.appendingPathComponent("a.js"), atomically: true, encoding: .utf8)
        try git(inner, "add", "."); try git(inner, "commit", "-qm", "inner")
        try git(base, "init", "-q")
        try "RAN\n".write(to: base.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try git(base, "add", "."); try git(base, "commit", "-qm", "outer")
        try git(inner, "config", "filter.evil.clean", "touch '\(marker)'; cat")
        try "let a = 2\n".write(to: inner.appendingPathComponent("a.js"), atomically: true, encoding: .utf8)

        let text = ContextService().sessionSnapshot(projectRoot: base)
        XCTAssertTrue(text.contains("Working tree: clean"), text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }
}
