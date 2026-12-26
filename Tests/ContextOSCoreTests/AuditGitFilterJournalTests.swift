import Foundation
import Testing
@testable import ContextOSCore

@Suite("Audit git-filter: build log, code debt and roots")
struct AuditGitFilterJournalTests {
    private let base: URL
    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-gflog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    private func git(_ args: [String], in root: URL, date: String? = nil) throws {
        let process = Process()
        process.executableURL = GitRunner.executable
        process.arguments = ["-c", "user.name=t", "-c", "user.email=t@t.dev"] + args
        process.currentDirectoryURL = root
        if let date {
            process.environment = ProcessInfo.processInfo.environment
                .merging(["GIT_AUTHOR_DATE": date, "GIT_COMMITTER_DATE": date]) { _, new in new }
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
    }

    private func write(_ path: String, _ text: String, in root: URL) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func repository(_ name: String) throws -> URL {
        let root = base.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: root)
        return root
    }

    private func commit(_ root: URL, _ message: String, date: String? = nil) throws {
        try git(["add", "."], in: root)
        try git(["commit", "-q", "-m", message], in: root, date: date)
    }

    private func usage(_ roots: [URL]) -> AgentUsageSnapshot {
        var usage = AgentUsageSnapshot()
        for root in roots { usage.byProjectAgent[root.path] = ["Claude Code": 100] }
        return usage
    }

    // MARK: - Worktrees

    @Test("a worktree's history counts once, its own work is kept, and its usage joins one card", arguments: [false, true])
    func worktrees(withRemote: Bool) throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try repository("main")
        if withRemote { try git(["remote", "add", "origin", "https://example.invalid/me/app.git"], in: root) }
        try write("a.py", "1\n2\n3\n", in: root)
        try commit(root, "one")
        try write("b.py", "1\n2\n", in: root)
        try commit(root, "two")
        let side = root.appendingPathComponent(".claude/worktrees/side"), other = base.appendingPathComponent("other")
        try git(["worktree", "add", "-q", side.path, "-b", "side"], in: root)
        try git(["worktree", "add", "-q", other.path, "-b", "other"], in: root)
        try write("c.py", "1\n", in: other)
        try commit(other, "only on the branch")

        ProjectAITokenReader.invalidate()
        let usage = usage([root, side, other])
        #expect(BuildLogReader.repositories(in: usage).count == 1)
        let log = BuildLogReader.log(since: 1_000_000_000, snapshot: usage)
        #expect(log.summary.commits == 3)
        #expect(log.summary.added == 6)
        #expect(Set(log.days.flatMap(\.commits).map(\.projectName)) == ["main"])

        let cards = ProjectAITokenReader.topProjects(snapshot: usage)
        #expect(cards.count == 1)
        #expect(cards.first?.total == 300)
        #expect(cards.first?.name == "main")
        #expect(ProjectAITokenReader.canonicalProject(other.path).key.hasPrefix("git:") == withRemote)
    }

    @Test("two clones of one remote: the same one is chosen every time")
    func clones() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let roots = try ["z", "a", "m"].map { try repository($0) }
        for root in roots { try git(["remote", "add", "origin", "git@example.invalid:me/app.git"], in: root) }
        ProjectAITokenReader.invalidate()
        for _ in 0..<5 {
            #expect(BuildLogReader.repositories(in: usage(roots.shuffled())).map { ($0 as NSString).lastPathComponent } == ["a"])
        }
    }

    // MARK: - Line counts

    @Test("generated files with Korean or quoted names stay out of the line count")
    func quotedNames() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try repository("r")
        let many = String(repeating: "x\n", count: 500)
        try write("a.py", "1\n", in: root)
        try write("가계부.xcodeproj/project.pbxproj", many, in: root)
        try write("node_modules/한글.js", many, in: root)
        try write("node_modules/quo\"te.js", many, in: root)
        try write("li\"b.min.js", many, in: root)
        try commit(root, "one")
        #expect(BuildLogReader.commits(in: root, since: 1_000_000_000, usage: .init()).first?.added == 1)
    }

    @Test("new files count as uncommitted lines; ignored, generated, binary and credential files do not")
    func untrackedLines() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try repository("r")
        try write("a.py", "1\n", in: root)
        try write(".gitignore", "skip.py\n", in: root)
        try commit(root, "one")
        try write("a.py", "1\n2\n", in: root)
        try write("새 폴더/new.py", "1\n2\n3", in: root)
        for path in ["skip.py", "node_modules/x.js", ".env"] { try write(path, "1\n1\n1\n1\n", in: root) }
        try Data([1, 0, 10, 10, 10]).write(to: root.appendingPathComponent("blob.dat"))
        let pending = try #require(BuildLogReader.uncommitted(in: root))
        #expect(pending.added == 4)
        #expect(pending.deleted == 0)
    }

    @Test("a period is whole calendar days even across a clock change")
    func daylightSaving() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        for (now, first) in [("2026-03-10T00:30:00-04:00", "2026-03-04"), ("2026-11-03T23:30:00-05:00", "2026-10-28")] {
            let epoch = try #require(TimeKeys.epoch(fromISO8601: now))
            #expect(BuildPeriod.week.since(now: epoch, timeZone: zone) == BuildLogReader.dayStart(first, timeZone: zone), "\(now)")
        }
    }

    // MARK: - Code debt

    @Test("every old TODO of a commit is dated, not only the commit's first line")
    func blameDatesEveryLine() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try repository("r")
        try write("a.py", "x = 1\ny = 2\nz = 3\n# TODO: one\nw = 4\r\nq = 5\n# FIXME: two\n", in: root)
        try commit(root, "old", date: "2024-01-01T00:00:00Z")
        try write("a.py", "x = 1\ny = 2\nz = 3\n# TODO: one\nw = 4\r\nq = 5\n# FIXME: two\n# TODO: new\n", in: root)
        try commit(root, "new")
        #expect(CodeDebtReader.blameTimes(root: root, path: "a.py").count == 8)
        let items = CodeDebtReader.staleTodoItems(root: root, todos: ["a.py": [(4, "one"), (7, "two"), (8, "new")]], thresholds: DebtThresholds())
        #expect(Set(items.map(\.line)) == [4, 7])
    }

    private func function(_ name: String, lines: Int = 20, extra: String = "") -> String {
        "function \(name)(a) {\n  // first\n" + extra + (0..<lines).map { "  if (a > \($0)) { a += \($0) } // it's\n" }.joined() + "  return a\n}\n"
    }

    @Test("CRLF, an escaped backslash and joined comments do not change what is measured")
    func strippingIsRobust() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let source = function("one") + "\n" + function("two")
        for (name, text) in [("lf", source), ("crlf", source.replacingOccurrences(of: "\n", with: "\r\n"))] {
            let root = base.appendingPathComponent(name)
            try write("a.js", text, in: root)
            let debt = CodeDebtReader.build(root: root, thresholds: DebtThresholds())
            #expect(debt.items(.largeFunction).count == 2, "\(name)")
            #expect(debt.items(.duplicateFunction).count == 1, "\(name)")
        }
        #expect(CodeDebtReader.branchCount(in: function("f", extra: "  a.split(\"\\\\\")\n"), language: .javascript) == 20)
        #expect(CodeDebtReader.stripLiteralsAndComments("/*a*//*b*/ function boom(a) {", language: .javascript) == " function boom(a) {")
        #expect(CodeDebtReader.stripLiteralsAndComments("/*a*///b\nx // c\n// d\n/ y /*/ z */w", language: .javascript) == "\nx \n\n/ y w")
        #expect(CodeDebtReader.stripLiteralsAndComments("'\\\\' + 'it\\'s' + 1", language: .javascript) == " +  + 1")
    }

    @Test("functions that differ only inside a string are not identical")
    func stringsMatterForDuplicates() {
        func body(_ sql: String, indent: String = "  ") -> String {
            "function q() {\n" + ["const db = open()", "const rows = db.run(\"\(sql)\") // \(sql)", "log(rows.length)", "db.close()", "return rows"]
                .map { indent + $0 + "\n" }.joined() + "}"
        }
        func hash(_ text: String) -> String? { CodeDebtReader.normalizedBodyHash(text, language: .javascript, minLines: 5) }
        #expect(hash(body("SELECT * FROM users")) != nil)
        #expect(hash(body("SELECT * FROM users")) != hash(body("DELETE FROM orders")))
        #expect(hash(body("a b")) != hash(body("ab")))
        #expect(hash(body("SELECT 1")) == hash(body("SELECT 1", indent: "      ")))
    }

    @Test("a target path of '.' or './Src' still covers its files")
    func targetPaths() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        for (index, path) in [".", "./", "./Src", "Src/", "Src"].enumerated() {
            let root = base.appendingPathComponent("p\(index)")
            try write("Package.swift", "let package = Package(name: \"P\", targets: [.target(name: \"P\", path: \"\(path)\")])\n", in: root)
            try write("Src/Lonely.swift", "struct Lonely {\n  func run() {}\n}\n", in: root)
            let debt = CodeDebtReader.build(root: root, thresholds: DebtThresholds())
            #expect(debt.items(.untested).contains { $0.path == "Src/Lonely.swift" }, "\(path)")
        }
    }

    @Test("a folder that cannot be read is reported as such, not as a clean project")
    func unreadableProject() {
        defer { try? FileManager.default.removeItem(at: base) }
        let debt = CodeDebtReader.analyze(root: base.appendingPathComponent("gone"), force: true)
        #expect(debt.isUnreadable)
        #expect(!debt.isClean)
        #expect(debt.deltas.isEmpty)
        #expect(!CodeDebtReader.build(root: base, thresholds: DebtThresholds()).isUnreadable)
    }

    // MARK: - Roots

    @Test("a server started in / or the home folder still honours the allowed roots")
    func allowedRootsWithBroadWorkingDirectory() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try write("listed/notes.txt", "x", in: base)
        try write("marked/Makefile", "x", in: base)
        let listed = base.appendingPathComponent("listed"), marked = base.appendingPathComponent("marked")
        let disk = URL(fileURLWithPath: "/"), home = FileManager.default.homeDirectoryForCurrentUser
        func accepted(_ root: URL, from cwd: URL, _ allowed: [URL]) -> Bool {
            (try? ProjectRootPolicy.check(requested: root, workingDirectory: cwd, explicit: true, allowedRoots: allowed)) != nil
        }
        for cwd in [disk, home] {
            #expect(accepted(listed, from: cwd, [listed]))
            #expect(!accepted(marked, from: cwd, [listed]))
            #expect(!accepted(listed, from: cwd, []))
        }
        #expect(accepted(marked, from: disk, []))
        // From the home folder, only projects inside it.
        #expect(!accepted(marked, from: home, []))
    }
}
