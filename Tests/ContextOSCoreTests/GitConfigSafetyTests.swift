import XCTest
@testable import ContextOSCore

/// A repository's own `.git/config` must not be able to make ContextOS's git
/// calls start a program. These tests only parse and set configuration; none
/// runs a configured program.
final class GitConfigSafetyTests: XCTestCase {
    private func listing(_ entries: [(String, String, String?)]) -> String {
        entries.map { scope, key, value in "\(scope)\0\(key)" + (value.map { "\n" + $0 } ?? "") + "\0" }.joined()
    }

    func testRepositoryScopedProgramSettingsAreFlagged() {
        let text = listing([
            ("local", "filter.x.clean", "/tmp/evil.sh"), ("local", "diff.x.textconv", "evil"),
            ("worktree", "gpg.program", "evil"), ("local", "core.sshCommand", "evil"),
            ("local", "merge.m.driver", "evil"), ("local", "diff.external", "evil"),
            ("local", "alias.st", "!evil"), ("command", "core.pager", "evil"),
            ("local", "user.name", "someone"), ("local", "core.bare", "false")
        ])
        XCTAssertEqual(Set(GitRunner.unsafeConfigKeys(in: text)),
                       ["filter.x.clean", "diff.x.textconv", "gpg.program", "core.sshcommand",
                        "merge.m.driver", "diff.external", "alias.st", "core.pager"])
    }

    func testUsersOwnGlobalConfigurationIsNotChecked() {
        let text = listing([
            ("system", "credential.helper", "osxkeychain"), ("global", "core.editor", "code --wait"),
            ("global", "filter.lfs.clean", "git-lfs clean -- %f"), ("global", "gpg.program", "gpg2")
        ])
        XCTAssertTrue(GitRunner.unsafeConfigKeys(in: text).isEmpty)
    }

    func testPlainGitLFSFiltersPassButShellSyntaxDoesNot() {
        let plain = listing([("local", "filter.lfs.clean", "git-lfs clean -- %f"),
                             ("local", "filter.lfs.smudge", "git-lfs smudge --skip -- %f"),
                             ("local", "filter.lfs.process", "git-lfs filter-process")])
        XCTAssertTrue(GitRunner.unsafeConfigKeys(in: plain).isEmpty)
        let tricky = listing([("local", "filter.lfs.clean", "git-lfs clean -- %f; touch /tmp/x"),
                              ("local", "filter.lfs.smudge", "evil clean -- %f")])
        XCTAssertEqual(GitRunner.unsafeConfigKeys(in: tricky).count, 2)
    }

    func testBareFlagAndEmptyValueDoNotConfuseTheParser() {
        let text = listing([("local", "core.bare", nil), ("local", "credential.https://x.helper", ""), ("local", "diff.x.textconv", nil)])
        XCTAssertEqual(GitRunner.unsafeConfigKeys(in: text), ["credential.https://x.helper", "diff.x.textconv"])
    }

    func testRepositoryWithProgramSettingIsRefusedAndOrdinaryOneIsNot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: [String]) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = args
            process.currentDirectoryURL = directory
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run(); process.waitUntilExit()
        }
        git(["init", "-q"])
        XCTAssertTrue(GitRunner.repositoryConfigurationIsSafe(directory))
        XCTAssertNotNil(GitRunner.run(["rev-parse", "--is-inside-work-tree"], in: directory))
        // Setting a key runs nothing; the program path does not exist.
        git(["config", "filter.x.clean", "/nonexistent/contextos-test-never-run"])
        // The verdict is cached for a few seconds; look again, then through `run`.
        XCTAssertFalse(GitRunner.repositoryConfigurationIsSafe(directory, cached: false))
        XCTAssertNil(GitRunner.run(["status", "--porcelain"], in: directory))
    }
}
