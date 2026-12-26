import Foundation
import Testing
@testable import ContextOSCore

/// Programs named by a repository must never start, whichever way its
/// configuration is broken, nested or spelled. The programs here only create a
/// marker file inside the test's own temporary folder.
@Suite("Audit git-filter: git safety")
struct AuditGitFilterGitSafetyTests {
    private let base: URL
    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-gfsafe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    @discardableResult
    private func git(_ args: [String], in root: URL) throws -> Int32 {
        let process = Process()
        process.executableURL = GitRunner.executable
        process.arguments = ["-c", "user.name=t", "-c", "user.email=t@t.dev", "-c", "protocol.file.allow=always"] + args
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        return process.terminationStatus
    }

    private func write(_ path: String, _ text: String, in root: URL) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func repository(_ name: String, in parent: URL? = nil) throws -> URL {
        let root = (parent ?? base).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: root)
        try write(".gitattributes", "*.txt filter=x\n", in: root)
        try write("a.txt", "one\n", in: root)
        try git(["add", "."], in: root)
        try git(["commit", "-q", "-m", "first"], in: root)
        return root
    }

    private var marker: URL { base.appendingPathComponent("marker") }
    private var ran: Bool { FileManager.default.fileExists(atPath: marker.path) }
    private func program(_ name: String) throws -> String {
        let script = base.appendingPathComponent(name)
        try "#!/bin/sh\ntouch '\(marker.path)'\ncat\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }

    private func readEverything(_ root: URL) {
        let analyzer = GitAnalyzer()
        _ = analyzer.signals(root)
        _ = analyzer.changedFiles(root)
        _ = analyzer.recentCommits(root)
        _ = BuildLogReader.uncommitted(in: root)
        _ = BuildLogReader.commits(in: root, since: 1_000_000_000, usage: .init())
        _ = CodeDebtReader.blameTimes(root: root, path: "a.txt")
    }

    @Test("bytes that are not UTF-8 in .git/config do not open the check")
    func invalidBytesStayClosed() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try repository("r")
        try git(["config", "filter.x.clean", try program("clean.sh")], in: root)
        let config = root.appendingPathComponent(".git/config")
        var data = try Data(contentsOf: config)
        data.append(Data("[user]\n\tname = ".utf8) + Data([0xFF, 0xFE, 0x0A]))
        try data.write(to: config)
        try write("a.txt", "two\n", in: root)
        readEverything(root)
        #expect(!ran)
        #expect(GitRunner.configurationVerdict(root) == .refused)
        #expect(GitAnalyzer().access(root) == .refused)
        #expect(!GitAnalyzer().isRepository(root))
        #expect(GitAnalyzer().changedFilesIfKnown(root) == nil)
        try git(["status"], in: root)
        #expect(ran, "the setup must run the program when git is called without the check")
    }

    @Test("stray bytes alone do not cost an ordinary repository its signals")
    func invalidBytesInOrdinaryRepository() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try repository("r")
        let config = root.appendingPathComponent(".git/config")
        try (Data(contentsOf: config) + Data("[user]\n\tname = ".utf8) + Data([0xFF, 0x0A])).write(to: config)
        try write("a.txt", "two\n", in: root)
        #expect(GitAnalyzer().access(root) == .repository)
        #expect(GitAnalyzer().signals(root).changedPaths == ["a.txt"])
    }

    @Test("a configuration that cannot be read is unavailable, not safe and not 'no repository'")
    func unreadableConfiguration() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try repository("r")
        let config = root.appendingPathComponent(".git/config")
        try (Data(contentsOf: config) + Data("[broken\n".utf8)).write(to: config)
        #expect(GitRunner.configurationVerdict(root) == .unreadable)
        #expect(!GitRunner.repositoryConfigurationIsSafe(root))
        #expect(GitAnalyzer().access(root) == .unavailable)

        // Running out of time is the same.
        let slow = try repository("slow")
        #expect(GitRunner.configurationVerdict(slow, timeout: 0, cached: false) == .unreadable)

        let plain = base.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        #expect(GitAnalyzer().access(plain) == .notRepository)
        #expect(GitRunner.repositoryConfigurationIsSafe(plain))
    }

    @Test("a nested repository's filter does not run, and the outer changes are still reported")
    func nestedRepository() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try repository("outer")
        let inner = try repository("sub", in: root)
        try git(["add", "sub"], in: root) // a gitlink without .gitmodules
        try git(["commit", "-q", "-m", "link"], in: root)
        try git(["config", "filter.x.clean", try program("clean.sh")], in: inner)
        try write("a.txt", "two\n", in: inner)
        try write("a.txt", "two\n", in: root)
        readEverything(root)
        #expect(!ran)
        #expect(GitAnalyzer().signals(root).changedPaths == ["a.txt"])
        #expect(GitAnalyzer().changedFiles(root) == ["a.txt"])
        #expect(BuildLogReader.uncommitted(in: root)?.added == 1)
        try git(["status"], in: root)
        #expect(ran, "the setup must run the program when git looks inside")
    }

    @Test("a submodule's filter does not run, and the submodule itself still works as a project")
    func submodule() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let source = try repository("source")
        let root = try repository("outer")
        #expect(try git(["submodule", "add", "-q", source.path, "sub"], in: root) == 0)
        try git(["commit", "-q", "-m", "module"], in: root)
        let sub = root.appendingPathComponent("sub")
        try write("a.txt", "two\n", in: sub)
        #expect(GitAnalyzer().access(sub) == .repository)
        #expect(GitAnalyzer().signals(sub).changedPaths == ["a.txt"])

        try git(["config", "filter.x.clean", try program("clean.sh")], in: sub)
        try write("a.txt", "changed\n", in: root)
        try write("a.txt", "six\n", in: sub)
        readEverything(root)
        #expect(!ran)
        #expect(GitAnalyzer().signals(root).changedPaths == ["a.txt"])
        try git(["status"], in: root)
        #expect(ran, "the setup must run the program when git looks inside")
    }

    @Test("configured hooks and git-lfs extensions are refused")
    func hooksAndExtensions() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let listing = ["hook.x.command", "hook.x.event", "lfs.extension.x.clean", "lfs.extension.x.smudge",
                       "lfs.extension.x.priority", "lfs.customtransfer.x.path", "lfs.url"]
            .map { "local\0\($0)\nvalue\0" }.joined()
        #expect(GitRunner.unsafeConfigKeys(in: listing)
            == ["hook.x.command", "lfs.extension.x.clean", "lfs.extension.x.smudge", "lfs.customtransfer.x.path"])

        let root = try repository("r")
        try git(["config", "hook.x.command", try program("hook.sh")], in: root)
        try git(["config", "hook.x.event", "post-index-change"], in: root)
        try write("a.txt", "two\n", in: root)
        readEverything(root)
        #expect(!ran)
        #expect(GitAnalyzer().access(root) == .refused)
    }

    @Test("a git directory or work tree outside the project is refused; linked worktrees pass")
    func foreignRepository() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let victim = try repository("victim")
        let pointer = base.appendingPathComponent("pointer")
        try write(".git", "gitdir: \(victim.path)/.git\n", in: pointer)
        #expect(GitAnalyzer().access(pointer) == .refused)
        #expect(GitAnalyzer().recentCommits(pointer).isEmpty)

        let linked = base.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent(".git"),
                                                   withDestinationURL: victim.appendingPathComponent(".git"))
        #expect(GitAnalyzer().access(linked) == .refused)

        let moved = try repository("moved")
        try git(["config", "core.worktree", base.path], in: moved)
        #expect(GitAnalyzer().access(moved) == .refused)
        #expect(GitAnalyzer().signals(moved).isEmpty)

        let worktree = base.appendingPathComponent("worktree")
        #expect(try git(["worktree", "add", "-q", worktree.path, "-b", "side"], in: victim) == 0)
        try write("new.txt", "x\n", in: worktree)
        #expect(GitAnalyzer().access(worktree) == .repository)
        #expect(GitAnalyzer().signals(worktree).changedPaths == ["new.txt"])
    }

    @Test("a project inside a repository gets its own paths and nothing from beside it")
    func subfolderPaths() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try repository("mono")
        try write("backend/app.js", "1\n", in: root)
        try write("app.js", "1\n", in: root)
        try git(["add", "."], in: root)
        try git(["commit", "-q", "-m", "second"], in: root)
        let backend = root.appendingPathComponent("backend")
        try write("app.js", "changed\n", in: root)
        try write("other/plan.py", "1\n", in: root)
        #expect(GitAnalyzer().signals(backend).changedPaths.isEmpty)
        #expect(GitAnalyzer().changedFiles(backend).isEmpty)
        try write("backend/new folder/한글.js", "1\n", in: root)
        #expect(GitAnalyzer().signals(backend).changedPaths == ["new folder/한글.js"])
        #expect(GitAnalyzer().changedFiles(backend) == ["new folder/한글.js"])
        #expect(GitAnalyzer().signals(backend).recentPaths == ["app.js"])
        #expect(GitAnalyzer().signals(root).changedPaths == ["app.js", "other/plan.py", "backend/new folder/한글.js"])
    }

    @Test("reading uncommitted lines leaves the index file alone")
    func indexIsNotRewritten() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try repository("r")
        let index = root.appendingPathComponent(".git/index").path
        func inode() throws -> Int? { try FileManager.default.attributesOfItem(atPath: index)[.systemFileNumber] as? Int }
        let before = try inode()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -5000)],
                                              ofItemAtPath: root.appendingPathComponent("a.txt").path)
        _ = BuildLogReader.uncommitted(in: root)
        #expect(try inode() == before)
    }
}
