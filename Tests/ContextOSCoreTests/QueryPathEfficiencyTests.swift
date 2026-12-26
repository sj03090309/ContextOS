import Foundation
import Darwin
import Testing
@testable import ContextOSCore

/// The per-query path was made cheaper without changing what it answers.
/// These tests pin the "without changing" half: each shortcut is compared with
/// the slower form it replaced.
@Suite("Query path efficiency")
struct QueryPathEfficiencyTests {

    // MARK: - Gitignore shortcuts

    // Plain literals with explicit types only: the CI compiler is slower at
    // inferring large mixed literals than the local one.
    private static var patterns: [String] {
        var patterns: [String] = [
            "build", "build/", ".DS_Store", "*.log", "*.pyc", "*", "a/b", "/top", "/top/", "docs/file.txt",
            "!keep.log", "!docs/keep/", "na me", "한글", "*.한글", "a+b(c)$^.txt", "*[x].md", "**/deep",
            "a/**/b", "*.min.*", "?.txt", "\\#literal", "trailing\\ ", "*.xcodeproj/", "foo*", "*foo*",
            ".build-*/", "é", "e\u{301}", "ls\u{2028}", "*\u{301}x", "x.log", "*/b"
        ]
        let hangul: String = "한글"
        patterns.append(hangul.decomposedStringWithCanonicalMapping)
        return patterns
    }

    private static var components: [String] {
        var components: [String] = [
            "build", "src", "a", "b", "top", "docs", "file.txt", "keep.log", "x.log", ".DS_Store", "na me",
            "한글", "y.한글", "a+b(c)$^.txt", "[x].md", "q[x].md", "deep", "foo", "foobar", "xfoo", "q.txt",
            "#literal", "trailing ", "App.xcodeproj", ".build-arm", "é", "e\u{301}", "line\nbreak", "x.log\n",
            "nel\u{85}x", "ls\u{2028}", "t.min.js", "keep", "e\u{301}x", "x.pyc"
        ]
        let hangul: String = "한글"
        components.append(hangul.decomposedStringWithCanonicalMapping)
        return components
    }

    private static var paths: [String] {
        let components: [String] = Self.components
        var paths: [String] = components
        for first in components { for second in components { paths.append(first + "/" + second) } }
        var counter = 0
        for first in components { for second in components { for third in components {
            counter += 1
            if counter % 23 == 0 { paths.append(first + "/" + second + "/" + third) }
        } } }
        return paths + [""]
    }

    @Test("byte-comparison shortcuts decide exactly as the rule's regex does")
    func gitignoreShortcutsMatchTheRegex() {
        let paths: [String] = Self.paths
        let patterns: [String] = Self.patterns
        var compared = 0
        var matchers: [GitignoreMatcher] = patterns.map { GitignoreMatcher(patterns: [$0]) }
        // Last-match-wins across mixed shortcut and regex rules.
        matchers.append(GitignoreMatcher(patterns: patterns))
        matchers.append(GitignoreMatcher(patterns: Array(patterns.reversed())))
        for matcher in matchers {
            for path in paths {
                for isDirectory in [false, true] {
                    let fast = matcher.decision(path, isDirectory: isDirectory, shortcuts: true)
                    let reference = matcher.decision(path, isDirectory: isDirectory, shortcuts: false)
                    if fast != reference {
                        Issue.record("\(path.debugDescription) dir=\(isDirectory): shortcut \(String(describing: fast)), regex \(String(describing: reference))")
                    }
                    compared += 1
                }
            }
        }
        #expect(compared > 100_000)
        // The public entry point is the shortcut form.
        #expect(GitignoreMatcher(patterns: ["*.log", "!keep.log"]).decision("a/keep.log", isDirectory: false) == false)
        #expect(GitignoreMatcher(patterns: ["build/"]).decision("src/build", isDirectory: true) == true)
        #expect(GitignoreMatcher(patterns: ["build/"]).decision("src/build", isDirectory: false) == nil)
    }

    // MARK: - Git signals

    private func git(_ args: [String], in root: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "user.email=t@t.dev", "-c", "user.name=Test", "-c", "commit.gpgsign=false"] + args
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        process.environment = environment
        try process.run()
        process.waitUntilExit()
    }

    private func write(_ relative: String, _ body: String, in root: URL) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try body.write(to: url, atomically: true, encoding: .utf8)
    }

    private func temporaryDirectory(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("one status call reports the same changed and recent paths as the separate calls")
    func combinedSignalsMatchSeparateCalls() throws {
        let root = try temporaryDirectory("signals")
        defer { try? FileManager.default.removeItem(at: root) }
        let analyzer = GitAnalyzer()

        try git(["init", "-q", "-b", "main"], in: root)
        // Before the first commit: untracked files are changes, nothing is recent.
        try write("first.swift", "let a = 1\n", in: root)
        var signals = analyzer.signals(root)
        #expect(signals.changedPaths == analyzer.changedFiles(root))
        #expect(signals.changedPaths == ["first.swift"])
        #expect(signals.recentPaths.isEmpty)

        let committed: [String] = ["modified.swift", "deleted.swift", "renamed old.swift", "conflict.swift",
                                   "untouched.swift", "src/한글 파일.swift"]
        for name in committed {
            try write(name, "let value = 1\n", in: root)
        }
        try git(["add", "."], in: root)
        try git(["commit", "-q", "-m", "base"], in: root)

        // A real merge conflict, for the unmerged entry form.
        try git(["checkout", "-q", "-b", "other"], in: root)
        try write("conflict.swift", "let value = 2\n", in: root)
        try git(["commit", "-q", "-am", "other side"], in: root)
        try git(["checkout", "-q", "main"], in: root)
        try write("conflict.swift", "let value = 3\n", in: root)
        try git(["commit", "-q", "-am", "main side"], in: root)
        try git(["merge", "-q", "other"], in: root)

        try write("modified.swift", "let value = 4\n", in: root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("deleted.swift"))
        try git(["mv", "renamed old.swift", "renamed new.swift"], in: root)
        try write("staged new.swift", "let staged = 1\n", in: root)
        try git(["add", "staged new.swift"], in: root)
        try write("untracked.swift", "let untracked = 1\n", in: root)
        try write("untracked dir/inner.swift", "let inner = 1\n", in: root)
        try write("src/한글 파일.swift", "let value = 5\n", in: root)

        signals = analyzer.signals(root)
        let separate = analyzer.changedFiles(root)
        #expect(signals.changedPaths == separate)
        let reported: [String] = ["modified.swift", "deleted.swift", "renamed new.swift", "conflict.swift",
                                  "staged new.swift", "untracked.swift", "untracked dir/inner.swift", "src/한글 파일.swift"]
        for expected in reported {
            #expect(separate.contains(expected), "\(expected) missing from \(separate.sorted())")
        }
        #expect(!separate.contains("renamed old.swift"))
        #expect(!separate.contains("untouched.swift"))
        #expect(signals.recentPaths == analyzer.recentlyModifiedFiles(root))
        #expect(signals.recentPaths.contains("conflict.swift"))

        // Asked from a subdirectory, as an agent launched there would.
        let nested = analyzer.signals(root.appendingPathComponent("src"))
        #expect(nested.changedPaths == analyzer.changedFiles(root.appendingPathComponent("src")))
        #expect(nested.recentPaths == analyzer.recentlyModifiedFiles(root.appendingPathComponent("src")))
    }

    @Test("recent paths are read again once HEAD moves")
    func recentPathsFollowHead() throws {
        let root = try temporaryDirectory("head")
        defer { try? FileManager.default.removeItem(at: root) }
        let analyzer = GitAnalyzer()
        try git(["init", "-q", "-b", "main"], in: root)
        try write("one.swift", "let one = 1\n", in: root)
        try git(["add", "."], in: root)
        try git(["commit", "-q", "-m", "one"], in: root)

        #expect(analyzer.signals(root).recentPaths == ["one.swift"])
        // Same HEAD: answered from the remembered list, and still right.
        #expect(analyzer.signals(root).recentPaths == ["one.swift"])

        try write("two.swift", "let two = 2\n", in: root)
        try git(["add", "."], in: root)
        try git(["commit", "-q", "-m", "two"], in: root)
        #expect(analyzer.signals(root).recentPaths == ["one.swift", "two.swift"])

        // Moving HEAD back must not keep the newer commit's file.
        try git(["reset", "-q", "--hard", "HEAD~1"], in: root)
        #expect(analyzer.signals(root).recentPaths == ["one.swift"])
        #expect(analyzer.signals(root).recentPaths == analyzer.recentlyModifiedFiles(root))
    }

    @Test("a project reached through a symbolic link still finds its repository")
    func signalsThroughSymbolicLink() throws {
        let root = try temporaryDirectory("linked")
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: link) }
        try git(["init", "-q", "-b", "main"], in: root)
        try write("pkg/one.swift", "let one = 1\n", in: root)
        try git(["add", "."], in: root)
        try git(["commit", "-q", "-m", "one"], in: root)
        try write("pkg/one.swift", "let one = 2\n", in: root)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("pkg"))

        let signals = GitAnalyzer().signals(link)
        // Project-relative, as the index spells them, not repository-relative.
        #expect(signals.changedPaths == ["one.swift"])
        #expect(signals.recentPaths == ["one.swift"])
    }

    @Test("looking for a repository above a path always ends, including at the root")
    func repositorySearchTerminates() throws {
        #expect(GitAnalyzer.hasGitEntry(atOrAbovePath: "/") == FileManager.default.fileExists(atPath: "/.git"))
        #expect(GitAnalyzer.hasGitEntry(atOrAbovePath: "relative/without/root") == false)
        #expect(GitAnalyzer.hasGitEntry(atOrAbovePath: "") == FileManager.default.fileExists(atPath: "/.git"))
        let root = try temporaryDirectory("walk")
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("a/b/c")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let resolved: String = try #require(Self.realPath(nested.path))
        // Nothing above a fresh temporary directory is a repository.
        #expect(GitAnalyzer.hasGitEntry(atOrAbovePath: resolved) == false)
        #expect(GitAnalyzer().signals(nested).isEmpty)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("a/.git"), withIntermediateDirectories: true)
        #expect(GitAnalyzer.hasGitEntry(atOrAbovePath: resolved))
        #expect(GitAnalyzer.hasGitEntry(atOrAbovePath: resolved + "/"))
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    @Test("porcelain v2 entries with spaces, renames and headers parse to paths")
    func parsesPorcelainV2() {
        let zero = "\0"
        let entries: [String] = [
            "# branch.oid 0123456789abcdef0123456789abcdef01234567",
            "# branch.head main",
            "1 .M N... 100644 100644 100644 aaaa bbbb plain.swift",
            "1 A. N... 000000 100644 100644 0000 cccc name with  spaces.swift",
            "2 R. N... 100644 100644 100644 dddd dddd R100 new name.swift", "old name.swift",
            "u UU N... 100644 100644 100644 100644 eeee ffff 1111 both changed.swift",
            "? untracked dir/",
            "1 .M N... 100644 100644 100644 aaaa bbbb .contextos/index.sqlite",
            "! ignored.o"
        ]
        let out: String = entries.joined(separator: zero) + zero
        let state = GitAnalyzer.parseStatusV2(out)
        let changed: Set<String> = ["plain.swift", "name with  spaces.swift", "new name.swift", "both changed.swift", "untracked dir/"]
        #expect(state.head == "0123456789abcdef0123456789abcdef01234567")
        #expect(state.changed == changed)
        #expect(GitAnalyzer.parseStatusV2("# branch.oid (initial)\0? a.swift\0").head == nil)
    }

    // MARK: - Scanner

    @Test("scanned paths, sizes and stamps match what the file system reports")
    func scannerReportsFileSystemFacts() throws {
        let root = try temporaryDirectory("scan")
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-scanlink-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: link) }
        let composed = "한글이름.swift".precomposedStringWithCanonicalMapping
        let decomposed = "분해형.swift".decomposedStringWithCanonicalMapping
        try write("top.swift", "let top = 1\n", in: root)
        try write("a/b/c/deep file.swift", "let deep = 1\n", in: root)
        // Foundation would decompose the name while creating the file; POSIX
        // keeps the bytes, so one name is composed on disk and one is not.
        for name in [composed, decomposed] {
            let descriptor = (root.path + "/a/" + name).withCString { open($0, O_CREAT | O_WRONLY, 0o644) }
            #expect(descriptor >= 0)
            close(descriptor)
        }
        let onDisk = try #require(Self.rawNames(in: root.path + "/a"))
        #expect(onDisk.contains(Array(composed.utf8)) && onDisk.contains(Array(decomposed.utf8)))
        try write(".github/workflows/ci.yml", "name: ci\n", in: root)
        try write(".hidden/skipped.swift", "let hidden = 1\n", in: root)
        try write("node_modules/pkg/index.js", "module.exports = 1\n", in: root)
        try write(".gitignore", "*.log\n/a/b/ignored-dir/\n", in: root)
        try write("a/b/ignored-dir/inside.swift", "let inside = 1\n", in: root)
        try write("a/b/.gitignore", "local.swift\n!kept.log\n", in: root)
        try write("a/b/local.swift", "let local = 1\n", in: root)
        try write("a/b/kept.log", "kept\n", in: root)
        try write("a/dropped.log", "dropped\n", in: root)
        try write("upper/.GITIGNORE", "by-case.swift\n", in: root)
        try write("upper/by-case.swift", "let byCase = 1\n", in: root)
        try write(".env", "SECRET=1\n", in: root)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("a/link.swift"),
                                                   withDestinationURL: root.appendingPathComponent("top.swift"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("a/linked-dir"),
                                                   withDestinationURL: root.appendingPathComponent("a/b"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)

        // A volume that folds case opens `.GITIGNORE` when asked for `.gitignore`.
        let foldsCase = FileManager.default.fileExists(atPath: root.appendingPathComponent("upper/.gitignore").path)
        // Which files are found is compared as text here; how a non-ASCII
        // name is spelled is checked byte by byte further down.
        var expected: Set<String> = ["top.swift", "a/b/c/deep file.swift", ".github/workflows/ci.yml",
                                     "a/b/kept.log", "upper/.GITIGNORE"]
        expected.insert("a/" + composed)
        expected.insert("a/" + decomposed)
        if !foldsCase { expected.insert("upper/by-case.swift") }

        for scanRoot in [root, link] {
            let files = try ProjectScanner().scan(root: scanRoot)
            let paths = files.map(\.relativePath)
            #expect(paths == paths.sorted())
            // Compare bytes: Swift string equality would hide a changed normalization.
            #expect(Set(paths) == expected, "\(paths) vs \(expected.sorted())")
            #expect(paths.count == expected.count)
            for file in files {
                var info = stat()
                #expect(lstat(file.absoluteURL.path, &info) == 0)
                #expect(file.byteSize == Int(info.st_size))
                let modified: Double = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
                let stamp: String = "\(info.st_dev):\(info.st_ino):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
                #expect(file.modifiedAt == modified)
                #expect(file.changeStamp == stamp)
                #expect(file.language == Language.detect(fromExtension: file.absoluteURL.pathExtension))
            }
        }
        // Non-ASCII names are recorded precomposed whichever form is on
        // disk, and the recorded path still opens the very same file.
        let scannedFiles: [ScannedFile] = try ProjectScanner().scan(root: root)
        let recorded: Set<[UInt8]> = Set(scannedFiles.map { Array($0.relativePath.utf8) })
        let composedPath: String = "a/" + composed
        let decomposedPath: String = "a/" + decomposed.precomposedStringWithCanonicalMapping
        #expect(recorded.contains(Array(composedPath.utf8)))
        #expect(recorded.contains(Array(decomposedPath.utf8)))
        #expect(!recorded.contains(Array(("a/" + decomposed).utf8)))
        for file in scannedFiles {
            let relative: String = file.relativePath
            #expect(Array(relative.utf8) == Array(relative.precomposedStringWithCanonicalMapping.utf8))
            var listed = stat(), reopened = stat()
            #expect(lstat(file.absoluteURL.path, &listed) == 0)
            #expect(lstat(root.path + "/" + relative, &reopened) == 0)
            #expect(listed.st_ino == reopened.st_ino && listed.st_dev == reopened.st_dev)
        }
        // The project's files can be read back under the recorded spelling.
        let access = try ProjectFileAccess(root: root)
        #expect(try access.read(composedPath) == Data())
        #expect(try access.read(decomposedPath) == Data())
    }

    @Test("an index written under the decomposed spelling is rewritten once, keeping its symbols")
    func indexRespellsNonASCIIPaths() throws {
        let root = try temporaryDirectory("respell")
        defer { try? FileManager.default.removeItem(at: root) }
        let name: String = "로그인.swift".precomposedStringWithCanonicalMapping
        let source: String = "func loginUser() -> Bool {\n    return true\n}\n"
        let descriptor = (root.path + "/" + name).withCString { open($0, O_CREAT | O_WRONLY, 0o644) }
        #expect(descriptor >= 0)
        _ = source.withCString { Darwin.write(descriptor, $0, strlen($0)) }
        close(descriptor)
        try write("plain.swift", "func plain() {}\n", in: root)

        let indexer = Indexer()
        try indexer.index(projectRoot: root)
        func storedPaths() throws -> [[UInt8]] {
            try Indexer.openStore(forProjectRoot: root).allFiles().map { Array($0.relativePath.utf8) }.sorted { $0.count < $1.count }
        }
        #expect(try storedPaths().contains(Array(name.utf8)))

        // Put the row back the way an older build wrote it: same file, same
        // metadata, decomposed path.
        let old: String = name.decomposedStringWithCanonicalMapping
        #expect(Array(old.utf8) != Array(name.utf8))
        do {
            let store = try Indexer.openStore(forProjectRoot: root)
            let files: [IndexedFile] = try store.allFiles()
            let current: IndexedFile = try #require(files.first { $0.relativePath == name })
            let currentID: Int64 = try #require(current.id)
            let stamps: [Int64: String] = try store.changeStamps()
            let stamp: String = try #require(stamps[currentID])
            try store.deleteFile(id: currentID)
            var legacy: IndexedFile = current
            legacy.id = nil
            legacy.relativePath = old
            let id = try store.insertFile(legacy)
            try store.setChangeStamp(stamp, fileID: id)
            try store.insertSymbol(Symbol(name: "loginUser", kind: .function, line: 1, endLine: 3), fileID: id)
        }
        #expect(try storedPaths().contains(Array(old.utf8)))

        try indexer.index(projectRoot: root)
        let after: [[UInt8]] = try storedPaths()
        #expect(after.contains(Array(name.utf8)))
        #expect(!after.contains(Array(old.utf8)))
        #expect(after.count == 2)
        let store = try Indexer.openStore(forProjectRoot: root)
        #expect(try store.symbols(forPaths: [name])[name]?.map(\.name) == ["loginUser"])
        // A second pass finds nothing left to rewrite.
        try indexer.index(projectRoot: root)
        #expect(try storedPaths() == after)
        // And a query delivers the file under the composed spelling.
        let bundle: String = try ContextService(useGitSignals: false).optimizedBundle(query: "loginUser", projectRoot: root, tokenBudget: 2000).bundle
        let heading: [UInt8] = Array(("// ===== FILE: " + name).utf8)
        let delivered: [UInt8] = Array(bundle.utf8)
        #expect(delivered.count >= heading.count && Array(delivered.prefix(heading.count)) == heading)
        #expect(bundle.contains("func loginUser"))
    }

    /// Directory entry names exactly as stored, without Foundation's conversion.
    private static func rawNames(in directory: String) -> Set<[UInt8]>? {
        guard let handle = opendir(directory) else { return nil }
        defer { closedir(handle) }
        var names: Set<[UInt8]> = []
        while let entry = readdir(handle) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { Array(String(cString: $0).utf8) }
            }
            names.insert(name)
        }
        return names
    }

    @Test("an unreadable project root is an error, an unreadable subdirectory is skipped")
    func scannerRootErrors() throws {
        let root = try temporaryDirectory("scanerr")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent("locked").path)
            try? FileManager.default.removeItem(at: root)
        }
        try write("ok.swift", "let ok = 1\n", in: root)
        try write("locked/hidden.swift", "let hidden = 1\n", in: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.appendingPathComponent("locked").path)
        #expect(try ProjectScanner().scan(root: root).map(\.relativePath) == ["ok.swift"])
        #expect(throws: (any Error).self) {
            _ = try ProjectScanner().scan(root: root.appendingPathComponent("missing"))
        }
    }

    // MARK: - One index read per query

    @Test("a query reads the index once and still plans, delivers and hints the same files")
    func queryResultsAreStable() throws {
        let root = try temporaryDirectory("query")
        defer { try? FileManager.default.removeItem(at: root) }
        try git(["init", "-q", "-b", "main"], in: root)
        try write("Sources/Login.swift", "func loginUser(name: String) -> Bool {\n    return validate(name)\n}\n", in: root)
        try write("Sources/Validate.swift", "func validate(_ name: String) -> Bool {\n    return !name.isEmpty\n}\n", in: root)
        try write("Sources/Billing.swift", "func charge(amount: Int) -> Int {\n    return amount\n}\n", in: root)
        try git(["add", "."], in: root)
        try git(["commit", "-q", "-m", "base"], in: root)

        let service = ContextService()
        let first = try service.optimizedBundle(query: "loginUser", projectRoot: root, tokenBudget: 4000)
        let second = try service.optimizedBundle(query: "loginUser", projectRoot: root, tokenBudget: 4000)
        #expect(first.bundle == second.bundle)
        #expect(first.bundle.contains("func loginUser"))
        #expect(first.bundle.contains("func validate"))
        #expect(first.selection.included.map(\.path) == second.selection.included.map(\.path))

        let plan = try service.relevantContext(query: "loginUser", projectRoot: root, tokenBudget: 4000)
        #expect(plan.included.map(\.path) == first.selection.included.map(\.path))
        let hint = try service.promptContext(query: "loginUser", projectRoot: root)
        #expect(hint?.text.contains("Sources/Login.swift") == true)
        #expect(hint?.text.contains("loginUser") == true)

        // Signals gathered alongside the index check still reach the ranking:
        // with no lexical match at all, only the uncommitted edit can surface.
        try write("Sources/Billing.swift", "func charge(amount: Int) -> Int {\n    return amount * 2\n}\n", in: root)
        let boosted = try service.relevantContext(query: "zzzunmatched", projectRoot: root, tokenBudget: 4000)
        #expect(boosted.included.map(\.path) == ["Sources/Billing.swift"])
        let unboosted = try ContextService(useGitSignals: false).relevantContext(query: "zzzunmatched", projectRoot: root, tokenBudget: 4000)
        #expect(unboosted.included.isEmpty)
    }
}
