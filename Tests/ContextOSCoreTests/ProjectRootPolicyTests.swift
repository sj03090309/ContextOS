import XCTest
@testable import ContextOSCore

final class ProjectRootPolicyTests: XCTestCase {
    private var created: [URL] = []

    override func tearDown() {
        created.forEach { try? FileManager.default.removeItem(at: $0) }
        created = []
        super.tearDown()
    }

    private func folder(_ name: String = "root", files: [String] = []) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-policy-\(UUID().uuidString)")
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for file in files { try "x".write(to: url.appendingPathComponent(file), atomically: true, encoding: .utf8) }
        created.append(dir)
        return url
    }

    private var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    func testDiskRootHomeAndAncestorsAreTooBroad() {
        XCTAssertTrue(ProjectRootPolicy.isTooBroad(URL(fileURLWithPath: "/")))
        XCTAssertTrue(ProjectRootPolicy.isTooBroad(URL(fileURLWithPath: "/Users")))
        XCTAssertTrue(ProjectRootPolicy.isTooBroad(home))
        XCTAssertTrue(ProjectRootPolicy.isTooBroad(home.deletingLastPathComponent()))
    }

    func testSystemFoldersAndLibraryAreTooBroad() {
        for path in ["/System/Library", "/usr/local", "/etc", "/private/etc", "/Library/Application Support", "/Applications", "/private/var"] {
            XCTAssertTrue(ProjectRootPolicy.isTooBroad(URL(fileURLWithPath: path)), path)
        }
        XCTAssertTrue(ProjectRootPolicy.isTooBroad(home.appendingPathComponent("Library")))
        XCTAssertTrue(ProjectRootPolicy.isTooBroad(home.appendingPathComponent("Library/Application Support/Foo")))
        XCTAssertTrue(ProjectRootPolicy.isTooBroad(home.appendingPathComponent(".claude/projects")))
        XCTAssertTrue(ProjectRootPolicy.isTooBroad(home.appendingPathComponent(".config")))
    }

    func testOrdinaryProjectFoldersAreNotTooBroad() throws {
        // Temporary folders live under /var/folders (or /private/tmp): children are fine.
        XCTAssertFalse(ProjectRootPolicy.isTooBroad(try folder()))
        XCTAssertFalse(ProjectRootPolicy.isTooBroad(home.appendingPathComponent("Desktop/coding/App")))
        XCTAssertFalse(ProjectRootPolicy.isTooBroad(home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/App")))
    }

    func testFileAccessRefusesBroadRoots() {
        XCTAssertThrowsError(try ProjectFileAccess(root: home))
        XCTAssertThrowsError(try ProjectFileAccess(root: URL(fileURLWithPath: "/")))
    }

    func testExplicitPathMustStayInsideWorkingDirectory() throws {
        let cwd = try folder("cwd", files: ["Package.swift"])
        let sibling = try folder("sibling", files: ["Package.swift"])
        let inside = cwd.appendingPathComponent("pkg")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)

        XCTAssertNoThrow(try ProjectRootPolicy.check(requested: cwd, workingDirectory: cwd, explicit: false, allowedRoots: []))
        XCTAssertNoThrow(try ProjectRootPolicy.check(requested: inside, workingDirectory: cwd, explicit: true, allowedRoots: []))
        XCTAssertThrowsError(try ProjectRootPolicy.check(requested: sibling, workingDirectory: cwd, explicit: true, allowedRoots: [])) {
            XCTAssertEqual($0 as? ProjectRootPolicy.Violation, .outsideWorkspace)
        }
    }

    func testDotDotAndLinkCannotEscapeWorkingDirectory() throws {
        let cwd = try folder("cwd", files: ["Package.swift"])
        let outside = try folder("outside", files: ["Package.swift"])
        let escape = cwd.appendingPathComponent("../../" + outside.deletingLastPathComponent().lastPathComponent + "/outside")
        XCTAssertThrowsError(try ProjectRootPolicy.check(requested: escape, workingDirectory: cwd, explicit: true, allowedRoots: []))
        let link = cwd.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertThrowsError(try ProjectRootPolicy.check(requested: link, workingDirectory: cwd, explicit: true, allowedRoots: []))
    }

    func testAllowedRootsAndEnclosingProject() throws {
        let cwd = try folder("cwd", files: ["Package.swift"])
        let other = try folder("other")
        XCTAssertNoThrow(try ProjectRootPolicy.check(requested: other, workingDirectory: cwd, explicit: true, allowedRoots: [other.deletingLastPathComponent()]))
        // A broad allowed root never widens anything.
        XCTAssertThrowsError(try ProjectRootPolicy.check(requested: other, workingDirectory: cwd, explicit: true, allowedRoots: [home]))
        // The project enclosing the folder the server started in.
        let sub = cwd.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        XCTAssertNoThrow(try ProjectRootPolicy.check(requested: cwd, workingDirectory: sub, explicit: true, allowedRoots: []))
        let plainParent = try folder("plain")
        let child = plainParent.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ProjectRootPolicy.check(requested: plainParent, workingDirectory: child, explicit: true, allowedRoots: []))
    }

    func testBroadWorkingDirectoryOnlyAcceptsRecognisableProjects() throws {
        let project = try folder("project", files: [".git"])
        let plain = try folder("plain", files: ["notes.txt"])
        XCTAssertNoThrow(try ProjectRootPolicy.check(requested: project, workingDirectory: URL(fileURLWithPath: "/"), explicit: true, allowedRoots: []))
        XCTAssertThrowsError(try ProjectRootPolicy.check(requested: plain, workingDirectory: URL(fileURLWithPath: "/"), explicit: true, allowedRoots: []))
        // No path at all with a broad working directory: nothing to use.
        XCTAssertThrowsError(try ProjectRootPolicy.check(requested: URL(fileURLWithPath: "/"), workingDirectory: URL(fileURLWithPath: "/"), explicit: false, allowedRoots: [])) {
            XCTAssertEqual($0 as? ProjectRootPolicy.Violation, .tooBroad)
        }
    }

    func testAllowedRootsEnvironmentParsing() {
        let roots = ProjectRootPolicy.allowedRootsFromEnvironment([ProjectRootPolicy.allowedRootsKey: "/a/b::/c"])
        XCTAssertEqual(roots.map(\.path), ["/a/b", "/c"])
        XCTAssertTrue(ProjectRootPolicy.allowedRootsFromEnvironment([:]).isEmpty)
    }
}
