import Foundation
import Testing
@testable import ContextOSCore

@Suite("Audit git-filter: ignore rules and sensitive names")
struct AuditGitFilterIgnoreTests {
    private let base: URL
    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-gfignore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    private func git(_ args: [String], in root: URL) throws -> Data {
        let process = Process(), out = Pipe()
        process.executableURL = GitRunner.executable
        process.arguments = ["-c", "core.excludesFile=/dev/null"] + args
        process.currentDirectoryURL = root
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }

    private func write(_ path: String, _ data: Data = Data("x\n".utf8), in root: URL) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    private func scan(_ root: URL) throws -> [String] { try ProjectScanner().scan(root: root).map(\.relativePath) }

    /// Whether the scanner would reach `path`: no folder on the way ignored.
    private func kept(_ path: String, _ matcher: GitignoreMatcher) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        for count in 1..<max(parts.count, 1) where matcher.isIgnored(parts.prefix(count).joined(separator: "/"), isDirectory: true) { return false }
        return !matcher.isIgnored(path, isDirectory: false)
    }

    @Test("patterns decide exactly as the installed git does, with and without case")
    func agreesWithGit() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        _ = try git(["init", "-q"], in: base)
        let files = [
            "a1.txt", "a2.txt", "ab.txt", "a-.txt", "a].txt", "b.pyc", "b.pyd", "b.py", "UPPER.TXT", "obj/x.cs", "Obj2/x.cs",
            "src/obj/y.cs", "src/bin/Debug/z.cs", "Bin3/q.cs", "foo/bar", "foobar", "fooz/bar", "foo/z/bar", "foo/y/z/bar", "fooxbar",
            "docs/a.md", "docs/sub/y.md", "docs/sub/deep/z.md", "a/b/z.txt", "a/z.txt", "az.txt", "back", "build_out/k", "x.LOG", "y.log",
            "[x].md", "q[x].md", "wi th", "tail ", "#hash", "!bang", "한글.txt", "dir/한글/f", "q.txt", "local1.py", "localx.py",
            "deep/one/two/three.c", "deep/three.c", "star*name", "starname", "~cache/f", "e.f.g.h", "a+b(c)$^.txt"
        ]
        for file in files { try write(file, in: base) }
        let patterns = [
            "a[12].txt", "a[!12].txt", "a[^b].txt", "a[]-].txt", "a[]].txt", "a[-1].txt", "a[1-2].txt", "a[0-9a-c].txt", "*.py[cod]", "[Oo]bj/",
            "[Oo]bj*/", "[Bb]in/", "[Bb]in[0-9]/", "[O]bj/", "[A-Z]*.TXT", "[a-z]pper.txt", "[[:upper:]]*", "[[:digit:]]*", "a[[:digit:]].txt",
            "a[[:nope:]].txt", "a[1", "[", "\\[x\\].md", "[[]x].md", "*[[]x].md", "local[0-9].py", "UPPER.txt", "upper.*", "/*.txt", "/*.TXT", "Docs/", "DOCS/*.MD",
            "foo**bar", "foo**/bar", "**/bar", "foo/**", "foo/**/bar", "foo/**bar", "foo/*/bar", "**foo", "docs/**.md", "docs/**/*.md", "**.md", "a**z.txt",
            "/**/z.txt", "a/**/z.txt", "**", "*", "***", "/*", "*/", "/", "//", "back\\", "\\back", "b\\ack", "Build_Out/", "*.LOG", "*.log",
            "wi th", "wi\\ th", "tail ", "tail\\ ", "tail\\  ", "\\#hash", "#hash", "\\!bang", "!bang", "한글.txt", "?글.txt", "???글.txt", "*글*", "dir/*/f",
            "q?txt", "deep/**/three.c", "deep/*/three.c", "**/two/", "star\\*name", "star*name", "~cache", "*.*.*", "*.?.*.h", "a+b(c)$^.txt",
            "a*b*", "*a*r*", "foo?bar", "foo[/]bar", "foo[!x]bar", "src/obj/", "/obj", "obj", "*obj", "x.lo[g]", "x.LO[G]", "y.LO[G]"
        ]
        // Git before 2.52 also matched "foobar" and "foo/z/bar" with this one, a
        // bug it has since fixed: https://code.googlesource.com/git/+/HEAD/Documentation/RelNotes/2.52.0.adoc
        // `starsInsideAName` holds the right answer whichever git is installed.
        let compared = try gitVersion() >= (2, 52) ? patterns : patterns.filter { $0 != "foo**/bar" }
        var checked = 0
        for ignoresCase in [true, false] {
            for pattern in compared.map({ [$0] }) + [["*", "!*/", "!*.md"], ["docs/*", "!docs/sub", "docs/sub/*.md"], ["*.txt", "!a[12].txt"]] {
                try write(".gitignore", Data((pattern.joined(separator: "\n") + "\n").utf8), in: base)
                let listed = try git(["-c", "core.ignorecase=\(ignoresCase)", "ls-files", "-z", "--others", "--exclude-standard"], in: base)
                let expected = Set(String(decoding: listed, as: UTF8.self).split(separator: "\0").map(String.init)).subtracting([".gitignore"])
                let matcher = GitignoreMatcher(patterns: pattern, ignoringCase: ignoresCase)
                let actual = Set(files.filter { kept($0, matcher) })
                #expect(actual == expected, "\(pattern) ignoresCase=\(ignoresCase): extra \(actual.subtracting(expected).sorted()), missing \(expected.subtracting(actual).sorted())")
                checked += 1
            }
        }
        #expect(checked > 190)
    }

    private func gitVersion() throws -> (Int, Int) {
        let text = String(decoding: try git(["version"], in: base), as: UTF8.self)
        let words = text.split(whereSeparator: \.isWhitespace)
        let numbers = try #require(words.first { $0.first?.isNumber == true }).split(separator: ".").compactMap { Int($0) }
        try #require(numbers.count >= 2)
        return (numbers[0], numbers[1])
    }

    @Test("two stars next to other characters stay within one name")
    func starsInsideAName() {
        defer { try? FileManager.default.removeItem(at: base) }
        for ignoresCase in [true, false] {
            let matcher = GitignoreMatcher(patterns: ["foo**/bar"], ignoringCase: ignoresCase)
            for path in ["foo/bar", "fooz/bar"] { #expect(!kept(path, matcher), "\(path)") }
            for path in ["foobar", "foo/z/bar", "foo/y/z/bar", "fooxbar"] { #expect(kept(path, matcher), "\(path)") }
        }
    }

    @Test("many stars in one pattern stay cheap")
    func starsDoNotExplode() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let started = Date()
        let name = String(repeating: "a", count: 200)
        for pattern in [String(repeating: "*a", count: 60) + "*b", "x/" + String(repeating: "**/a*", count: 40) + "/b", String(repeating: "*", count: 5000) + "b"] {
            let matcher = GitignoreMatcher(patterns: [pattern])
            for _ in 0..<50 {
                #expect(!matcher.isIgnored(name, isDirectory: false))
                #expect(!matcher.isIgnored("x/" + Array(repeating: "aaa", count: 60).joined(separator: "/"), isDirectory: false))
            }
        }
        #expect(GitignoreMatcher(patterns: [String(repeating: "*a", count: 60)]).isIgnored(name, isDirectory: false))
        try write(name + ".py", in: base)
        try write(".gitignore", Data((String(repeating: "*a", count: 13) + "*b\n").utf8), in: base)
        #expect(try scan(base).count == 1)
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test("CRLF lines, a byte order mark and one badly encoded line keep the rules")
    func fileEncodings() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        for file in ["keep.py", "foo/a.py", "b.tmp.py", "last.py"] { try write(file, in: base) }
        let rules = Data([0xEF, 0xBB, 0xBF]) + Data("foo/\r\n# caf".utf8) + Data([0xE9]) + Data("\r\n\r\n*.tmp.py\r\nlast.py\r".utf8)
        try write(".gitignore", rules, in: base)
        #expect(try scan(base) == ["keep.py"])
    }

    @Test("rules above the project folder apply, up to the top of the repository")
    func enclosingRules() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try write(".gitignore", Data("outside.py\n".utf8), in: base) // above the repository
        let repository = base.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        _ = try git(["init", "-q"], in: repository)
        try write(".gitignore", Data("local_data/\n*.private.ts\n/packages/app/gen/\nscratch/\n".utf8), in: repository)
        try write("packages/.gitignore", Data("!keep.private.ts\n/app/b.ts\n".utf8), in: repository)
        for file in ["a.ts", "b.ts", "local_data/c.ts", "src/k.private.ts", "src/keep.private.ts", "gen/g.ts", "outside.py"] {
            try write("packages/app/" + file, in: repository)
            try write("scratch/app/" + file, in: repository)
        }
        #expect(try scan(repository.appendingPathComponent("packages/app")) == ["a.ts", "outside.py", "src/keep.private.ts"])
        // Opened inside an ignored folder: the outer rules would hide everything.
        #expect(try scan(repository.appendingPathComponent("scratch/app")).contains("a.ts"))
        // Without a repository around it, nothing above the project is read.
        let plain = base.appendingPathComponent("plain")
        try write("outside.py", in: plain)
        #expect(try scan(plain) == ["outside.py"])
    }

    @Test("a folder named like a credential file is an ordinary project and keeps its rules")
    func foldersNamedLikeFiles() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        for name in ["credentials", "kubeconfig", "shop.env", "signing.key"] {
            let root = base.appendingPathComponent(name)
            try write("app.py", in: root)
            try write("skip.py", in: root)
            try write(".gitignore", Data("skip.py\n".utf8), in: root)
            #expect(try scan(root) == ["app.py"], "\(name)")
            #expect(throws: Never.self) { try ProjectFileAccess(root: root) }
        }
        #expect(try scan(base) == ["credentials/app.py", "kubeconfig/app.py", "shop.env/app.py", "signing.key/app.py"])
        for name in [".aws", ".ssh/x"] {
            try write(name + "/a.py", in: base)
            #expect(throws: (any Error).self) { try ProjectFileAccess(root: base.appendingPathComponent(name)) }
        }
    }

    @Test("common spellings of credential files are sensitive, lookalike sources are not")
    func sensitiveNames() {
        for path in [".env-production", ".env_local", "env.production", "client_secret_123.apps.json", "client-secret.json", "infra/prod.auto.tfvars.json",
                     "prod.tfstate", "prod.tfstate.backup", "config/secret.json", "secret.yaml"] {
            #expect(SensitiveFilePolicy.isSensitivePath(path), "\(path)")
        }
        for path in ["env.ts", "src/env.production.ts", ".environment.md", "client_secret.py", "secret.swift", "secrets.py", "tfstate.go", "variables.tf.json"] {
            #expect(!SensitiveFilePolicy.isSensitivePath(path), "\(path)")
        }
    }

    @Test("a name is redacted with a particle, punctuation or a colon against it")
    func redactsAttachedNames() {
        let cases = [
            (".env를 읽고 credentials.json을 열어줘 config/secrets.json. 그리고 .env 확인", "[민감 파일]를 읽고 [민감 파일]을 열어줘 [민감 파일]. 그리고 [민감 파일] 확인"),
            ("수정:.env를", "수정:[민감 파일]를"), ("config/.env:12", "[민감 파일]:12"), ("비밀.env를", "[민감 파일]를"),
            ("open (server.pem)?", "open ([민감 파일])?"), ("@.env.local이랑", "[민감 파일]이랑"), ("설정credentials.json은?", "[민감 파일]은?")
        ]
        for (text, expected) in cases { #expect(SensitiveFilePolicy.redactingReferences(in: text) == expected, "\(text)") }
        for text in ["환경변수를 읽는 env.swift를 고쳐줘.", "https://example.com/docs: keys.swift, a+b"] {
            #expect(SensitiveFilePolicy.redactingReferences(in: text) == text)
        }
    }
}
