import Foundation
import XCTest
@testable import ContextOSCore

final class AuditGitFilterMaskerTests: XCTestCase {
    private let marker = SecretMasker.marker

    /// Hooks number the lines before masking; three or more digits look like a
    /// short base64 run.
    func testNumberedPEMLinesAreMasked() {
        let body = FakeSecrets.pemBody(lines: 4)
        let source = ["def load():", "    return \"\"\"" + FakeSecrets.begin] + body + [FakeSecrets.end, "\"\"\""]
        let prefixes: [(Int) -> String] = [{ "\($0): " }, { "\($0):" }, { "  \($0)\t" }, { "\($0) | " }, { "\($0)→" },
                                           { "src/key_store.py:\($0):" }, { "src/key-store.py-\($0)-" }]
        for start in [1, 97, 120, 12_000] {
            for prefix in prefixes {
                let numbered = source.enumerated().map { prefix(start + $0.offset) + $0.element }
                let result = SecretMasker.mask(numbered.joined(separator: "\n"))
                XCTAssertEqual(result.count, 1, prefix(start))
                for line in body { XCTAssertFalse(result.text.contains(line), prefix(start)) }
                // Numbers, line count and code stay.
                let lines = result.text.components(separatedBy: "\n")
                XCTAssertEqual(lines.count, source.count)
                for (offset, line) in lines.enumerated() { XCTAssertTrue(line.hasPrefix(prefix(start + offset)), line) }
                XCTAssertEqual(lines[0], numbered[0])
                XCTAssertEqual(lines[3], prefix(start + 3) + marker)
            }
        }
        // The header was cut off: found backwards from the footer.
        let tail = [body[1], body[2], body[3], body[4], FakeSecrets.end].enumerated().map { "\(300 + $0.offset): \($0.element)" }
        XCTAssertEqual(SecretMasker.mask(tail.joined(separator: "\n")).text,
                       (300...303).map { "\($0): \(marker)" }.joined(separator: "\n") + "\n304: " + FakeSecrets.end)
    }

    func testNumberedAssemblyCodeIsNotMasked() {
        let code = ["120: var lines = [\"\(FakeSecrets.begin)\"]", "121: lines.append(contentsOf: chunks)",
                    "122: lines.append(\"\(FakeSecrets.end)\")"].joined(separator: "\n")
        XCTAssertEqual(SecretMasker.mask(code).count, 0)
    }

    func testTypedAndFallbackAWSKeysAreMasked() {
        let key = FakeSecrets.awsSecret
        let lines = [
            "let secretAccessKey: String = \"KEY\"",
            "const secretAccessKey: string = 'KEY';",
            "const secretAccessKey?: string | undefined = 'KEY';",
            "val secretAccessKey : String? = \"KEY\"",
            "AWS_SECRET_ACCESS_KEY: str = \"KEY\"",
            "const SECRET_ACCESS_KEY: &'static str = \"KEY\";",
            "var secretAccessKey string = \"KEY\"",
            "static const char AWS_SECRET_ACCESS_KEY[] = \"KEY\";",
            "let s3SecretAccessKey = \"KEY\"",
            "const backupAwsSecretKey = 'KEY'",
            "const key = process.env.AWS_SECRET_ACCESS_KEY || 'KEY'",
            "const key = process.env.AWS_SECRET_ACCESS_KEY ?? \"KEY\"",
            "secretAccessKey: process.env.AWS_SECRET || 'KEY',",
            "secret_key = os.environ.get(\"AWS_SECRET\") or \"KEY\"",
            "AWS_SECRET_ACCESS_KEY = os.environ.get('AWS_SECRET_ACCESS_KEY') or 'KEY'",
            "val k = System.getenv(\"AWS_SECRET_ACCESS_KEY\") ?: \"KEY\""
        ]
        for line in lines {
            let result = SecretMasker.mask(line.replacingOccurrences(of: "KEY\"", with: key + "\"")
                .replacingOccurrences(of: "'KEY'", with: "'\(key)'").replacingOccurrences(of: "ACCESS_" + key, with: "ACCESS_KEY"))
            XCTAssertEqual(result.count, 1, line)
            XCTAssertFalse(result.text.contains(key), line)
        }
        for line in ["let secretAccessKey: String = loadFromKeychain(service: \"aws\")",
                     "secretKeyRing = \"\(key)\"", "let nosecretkeyword = \"\(key)\""] {
            XCTAssertEqual(SecretMasker.mask(line).count, 0, line)
        }
    }

    func testRealURLPasswordsThatLookLikeSlotsAreMasked() {
        for password in ["%40s3crEt9xQ", "%21S3cretRealPw99", "$tr0ngPw9", "$uperS3cret", "[S3cret9", "*S3cret9", "{S3cret9"] {
            XCTAssertEqual(SecretMasker.mask("postgres://app:\(password)@db/app").text, "postgres://app:\(marker)@db/app", password)
        }
        XCTAssertEqual(SecretMasker.mask("postgres://app:s3c@ret9@db/app").text, "postgres://app:\(marker)@db/app")
        XCTAssertEqual(SecretMasker.mask("http://bot:S3cretPw9@host?mail=a@b.c").text, "http://bot:\(marker)@host?mail=a@b.c")
        XCTAssertEqual(SecretMasker.mask("postgres://a:S3cretPw9@h1,postgres://b:S3cretPw8@h2/x").text,
                       "postgres://a:\(marker)@h1,postgres://b:\(marker)@h2/x")
    }

    func testTemplateSlotsInURLsStay() {
        for password in [#"\(password)"#, "#{pass}", "$DB_PASSWORD", "$DB_PASSWORD2", "$password", "$dbPassword", "$1", "${DB_PASSWORD:-x}",
                         "%s", "%d", "%v", "%q", "%[2]s", "%1$s", "%(password)s", "%DB_PASSWORD%", "%{password}", "{{password}}", "[password]", "***"] {
            let url = "postgres://app:\(password)@db/app"
            XCTAssertEqual(SecretMasker.mask(url).text, url)
        }
        let swift = #"postgres://\(user):\(password)@\(host)/app"#
        XCTAssertEqual(SecretMasker.mask(swift).count, 0)
    }

    /// A long run used to abort matching silently, or take quadratic time.
    func testLongRunsNeitherHideLaterKeysNorStall() {
        let started = Date()
        for prefix in ["eyJ", "ghp_", "sk-ant-", "xoxb-", "SG.", "github_pat_", "https://u:"] {
            let text = prefix + String(repeating: "aB3d", count: 60_000) + "\nkey = \"\(FakeSecrets.github)\"\nurl = \"redis://:S3cretPw9@cache\""
            let result = SecretMasker.mask(text)
            XCTAssertFalse(result.text.contains(FakeSecrets.github), prefix)
            XCTAssertFalse(result.text.contains("S3cretPw9"), prefix)
        }
        let many = String(repeating: "-eyJ", count: 60_000) + "\n" + FakeSecrets.jwt
        let result = SecretMasker.mask(many)
        XCTAssertEqual(result.count, 1)
        XCTAssertFalse(result.text.contains(FakeSecrets.jwt))
        _ = SecretMasker.mask(String(repeating: "-eyJ.eyJ", count: 30_000))
        _ = SecretMasker.mask("x://a:" + String(repeating: "b@", count: 60_000))
        _ = SecretMasker.mask("x://a:" + String(repeating: "#{", count: 30_000) + "@h")
        let blank = String(repeating: " ", count: 60_000)
        _ = SecretMasker.mask("secret_key" + blank + ":" + blank + "x" + blank + "y")
        _ = SecretMasker.mask(String(repeating: "secretKey: a 'b' ", count: 10_000))
        _ = SecretMasker.mask(String(repeating: "secret_key", count: 10_000) + "=")
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }

    func testJWTAfterOtherTextIsStillFound() {
        let jwt = FakeSecrets.jwt
        XCTAssertEqual(SecretMasker.masked("sid-\(jwt)"), "sid-\(marker)")
        XCTAssertEqual(SecretMasker.masked("session.identifier.\(jwt);"), "session.identifier.\(marker);")
        XCTAssertEqual(SecretMasker.mask("x\(jwt)").count, 0)
        XCTAssertEqual(SecretMasker.mask("\(jwt) \(jwt)").count, 2)
    }
}
