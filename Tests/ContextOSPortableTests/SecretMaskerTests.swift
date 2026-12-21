import Foundation
import XCTest
@testable import ContextOSCore

/// Fake secrets are assembled at runtime so no secret-shaped literal is committed.
enum FakeSecrets {
    static let aws = "AK" + "IA" + String(repeating: "Z7", count: 8)
    static let awsSession = "AS" + "IA" + String(repeating: "Q4", count: 8)
    static let github = "gh" + "p_" + String(repeating: "a1", count: 18)
    static let githubPAT = "github" + "_pat_" + String(repeating: "B2_", count: 10)
    static let slack = "xo" + "xb-" + "1234567890-abcdefABCDEF"
    static let anthropic = "sk-" + "ant-" + "api03-" + String(repeating: "x9", count: 15)
    static let openAI = "sk-" + "proj-" + String(repeating: "Q_8", count: 10)
    static let google = "AI" + "za" + String(repeating: "Gk7-", count: 8) + "abc"
    static let stripe = "sk" + "_live_" + String(repeating: "4eC", count: 8)
    static let stripeRestricted = "rk" + "_live_" + String(repeating: "9Zp", count: 8)
    /// An AWS secret access key: 40 characters with no fixed prefix.
    static let awsSecret = "wJalr" + "XUtnFEMI/K7MDENG/" + "bPxRfiCY" + String(repeating: "Q9", count: 5)
    static let gitlab = "gl" + "pat-" + String(repeating: "aB3_", count: 6)
    static let npm = "np" + "m_" + String(repeating: "aB3", count: 12)
    static let huggingFace = "h" + "f_" + String(repeating: "aB3", count: 12)
    static let sendGrid = "S" + "G." + String(repeating: "aB3_", count: 5) + "." + String(repeating: "xY7-", count: 5)
    static let shopify = "sh" + "pat_" + String(repeating: "1a2b", count: 8)
    static let digitalOcean = "do" + "p_v1_" + String(repeating: "0f9e", count: 16)
    static let pypi = "py" + "pi-AgE" + String(repeating: "Zq9_", count: 14)
    static let googleOAuth = "ya" + "29." + String(repeating: "a0Bc", count: 7)
    static let stripeWebhook = "wh" + "sec_" + String(repeating: "Ab1", count: 10)
    static let slackWebhook = "https://hooks" + ".slack.com/services/" + "T0123ABCD/B0123ABCD/" + String(repeating: "aB3", count: 8)
    /// OpenAI's older and service-account key shapes.
    static let openAILegacy = "sk-" + String(repeating: "aB3d", count: 5) + "T3Blbk" + "FJ" + String(repeating: "Zy9x", count: 5)
    static let openAIService = "sk-" + "svcacct-" + String(repeating: "Q_8", count: 10)
    static let openAIAdmin = "sk-" + "admin-" + String(repeating: "Q_8", count: 10)
    static let jwt = "ey" + "J" + String(repeating: "hbGci", count: 3) + ".ey" + "J" + String(repeating: "zdWIi", count: 3) + "." + String(repeating: "sig_4-", count: 3)
    /// Token shapes added after the first set; each is masked as one value.
    static let more = [gitlab, npm, huggingFace, sendGrid, shopify, digitalOcean, pypi, googleOAuth, stripeWebhook, slackWebhook, jwt]
    static let all = [aws, awsSession, github, githubPAT, slack, anthropic, openAI, google, stripe, stripeRestricted]

    static let begin = "-----BEGIN " + "RSA PRIVATE KEY-----"
    static let end = "-----END " + "RSA PRIVATE KEY-----"
    static func pemBody(lines: Int) -> [String] {
        (0..<lines).map { String(repeating: "Ab\($0 % 10)+", count: 16) } + ["Zm9v"]
    }
}

final class SecretMaskerTests: XCTestCase {
    private let marker = SecretMasker.marker

    func testEachTokenPatternIsMaskedInPlace() {
        for secret in FakeSecrets.all {
            let result = SecretMasker.mask("let key = \"\(secret)\" // keep\nnext()")
            XCTAssertEqual(result.text, "let key = \"\(marker)\" // keep\nnext()", String(secret.prefix(6)))
            XCTAssertEqual(result.count, 1)
        }
        let line = FakeSecrets.all.joined(separator: " ")
        XCTAssertEqual(SecretMasker.mask(line).count, FakeSecrets.all.count)
        XCTAssertEqual(SecretMasker.masked("Authorization: Bearer \(FakeSecrets.github)"), "Authorization: Bearer \(marker)")
    }

    func testLaterTokenShapesAreMaskedInPlace() {
        for secret in FakeSecrets.more {
            let result = SecretMasker.mask("let key = \"\(secret)\" // keep\nnext()")
            XCTAssertEqual(result.text, "let key = \"\(marker)\" // keep\nnext()", String(secret.prefix(8)))
            XCTAssertEqual(result.count, 1)
        }
        XCTAssertEqual(SecretMasker.mask(FakeSecrets.more.joined(separator: " ")).count, FakeSecrets.more.count)
        XCTAssertEqual(SecretMasker.masked("Authorization: Bearer \(FakeSecrets.jwt)"), "Authorization: Bearer \(marker)")
        XCTAssertEqual(SecretMasker.masked("hook=\(FakeSecrets.slackWebhook)"), "hook=\(marker)")
    }

    func testLaterTokenLookalikesAreLeftWhole() {
        let untouched = [
            "let hf_model_name = \"bert\"",
            "let npm_config_cache = \"~/.npm\"",
            "if token.hasPrefix(\"glpat-\") { reject() }",
            "let short = \"glpat-x\"",
            "let id = \"eyJ\"",
            "let half = \"eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0\"",
            "let embedded = x" + FakeSecrets.npm,
            "let suffixed = \"" + FakeSecrets.npm + "_v2\"",
            "let tooShortNpm = \"" + String(FakeSecrets.npm.dropLast()) + "\"",
            "let hf = \"hf_" + String(repeating: "a", count: 10) + "\"",
            "let upper = \"shpat_" + String(repeating: "Z", count: 32) + "\"",
            "let hook = \"https://hooks.slack.com/services/docs\"",
            "let sg = \"SG.example\"",
            "let oauth = \"ya29.\"",
            "let hash = \"whsec_\"",
            "let pypi = \"pypi-AgEshort\"",
            "let ref = \"dop_v1_\"",
            "Dec.eyJ short.text eyJ"
        ]
        for text in untouched {
            let result = SecretMasker.mask(text)
            XCTAssertEqual(result.text, text)
            XCTAssertEqual(result.count, 0)
        }
    }

    func testAWSSecretKeyIsMaskedByItsName() {
        let key = FakeSecrets.awsSecret
        XCTAssertEqual(key.count, 40)
        let cases = [
            ("AWS_SECRET_ACCESS_KEY = \"\(key)\"", "AWS_SECRET_ACCESS_KEY = \"\(marker)\""),
            ("AWS_SECRET_ACCESS_KEY=\(key)", "AWS_SECRET_ACCESS_KEY=\(marker)"),
            ("aws_secret_access_key = \(key)", "aws_secret_access_key = \(marker)"),
            ("  secretAccessKey: '\(key)',", "  secretAccessKey: '\(marker)',"),
            ("\"SecretAccessKey\": \"\(key)\"", "\"SecretAccessKey\": \"\(marker)\""),
            ("os.environ[\"AWS_SECRET_ACCESS_KEY\"] = \"\(key)\"", "os.environ[\"AWS_SECRET_ACCESS_KEY\"] = \"\(marker)\""),
            ("env.setdefault(\"AWS_SECRET_ACCESS_KEY\", \"\(key)\")", "env.setdefault(\"AWS_SECRET_ACCESS_KEY\", \"\(marker)\")"),
            ("var awsSecretKey = @\"\(key)\";", "var awsSecretKey = @\"\(marker)\";"),
            ("aws configure set aws_secret_access_key \(key)", "aws configure set aws_secret_access_key \(key)")
        ]
        for (source, expected) in cases {
            XCTAssertEqual(SecretMasker.masked(source), expected, source)
        }
        let both = "AWS_ACCESS_KEY_ID = \"\(FakeSecrets.aws)\"\nAWS_SECRET_ACCESS_KEY = \"\(key)\"\nclient(AWS_SECRET_ACCESS_KEY)"
        let result = SecretMasker.mask(both)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.text, "AWS_ACCESS_KEY_ID = \"\(marker)\"\nAWS_SECRET_ACCESS_KEY = \"\(marker)\"\nclient(AWS_SECRET_ACCESS_KEY)")
        XCTAssertEqual(SecretMasker.mask(result.text).count, 0)
    }

    func testIdentifiersAndPatternSourceAreLeftWhole() {
        // Intended behavior: only a complete, word-bounded value is masked; a
        // near miss is left whole rather than half-masked.
        let untouched = [
            "let AKIA_PREFIX = \"AKIA\"  // AKIA and ASIA prefixes",
            #"let pattern = "(AKIA|ASIA)[A-Z0-9]{16}|gh[pousr]_[A-Za-z0-9]{36,}|sk-ant-[A-Za-z0-9_-]{20,}""#,
            #"let pem = "-----BEGIN [A-Z ]*PRIVATE KEY-----""#,
            "let tooLong = \"" + FakeSecrets.aws + "X\"",
            "let embedded = x" + FakeSecrets.aws,
            "let short = \"" + String(FakeSecrets.github.dropLast()) + "\"",
            "let suffixed = \"" + FakeSecrets.github + "_v2\"",
            "func ghp_helper() { github_pat_count += 1 }",
            "if key.hasPrefix(\"sk_live_\") || key.hasPrefix(\"xoxb-\") { reject() }",
            // A name without a 40-character key value, or a value that is
            // another identifier, a 41-character run or the wrong name.
            "aws_secret_access_key=os.environ[\"AWS_SECRET_ACCESS_KEY\"]",
            "SECRET_ACCESS_KEY = AWS_SECRET_ACCESS_KEY_FROM_THE_ENVIRONMENT",
            "AWS_SECRET_ACCESS_KEY = \"" + FakeSecrets.awsSecret + "X\"",
            "AWS_SESSION_TOKEN = \"" + FakeSecrets.awsSecret + "\"",
            "let secretKeyLength = 40 // secret keys are 40 characters"
        ]
        for text in untouched {
            let result = SecretMasker.mask(text)
            XCTAssertEqual(result.text, text)
            XCTAssertEqual(result.count, 0)
        }
    }

    func testPEMBodyIsMaskedWithLineCountPreserved() {
        let body = FakeSecrets.pemBody(lines: 4)
        let source = (["func load() -> String {", "    return \"\"\"", FakeSecrets.begin] + body + [FakeSecrets.end, "\"\"\"", "}", ""])
            .joined(separator: "\n")
        let result = SecretMasker.mask(source)
        XCTAssertEqual(result.count, 1)
        let lines = result.text.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, source.components(separatedBy: "\n").count)
        XCTAssertEqual(Array(lines[0...2]), ["func load() -> String {", "    return \"\"\"", FakeSecrets.begin])
        XCTAssertEqual(Array(lines[3...7]), Array(repeating: marker, count: 5))
        XCTAssertEqual(Array(lines[8...]), [FakeSecrets.end, "\"\"\"", "}", ""])
        for line in body { XCTAssertFalse(result.text.contains(line)) }
    }

    func testQuotedAndSingleLinePEMKeepSurroundingCode() {
        let body = FakeSecrets.pemBody(lines: 2)
        let concatenated = [
            "KEY = (",
            "    \"\(FakeSecrets.begin)\\n\"",
            "    \"\(body[0])\\n\"",
            "    b\"\(body[1])\\n\"",
            "    \"\(body[2])\\n\"",
            "    \"\(FakeSecrets.end)\\n\"",
            ")"
        ].joined(separator: "\r\n")
        let result = SecretMasker.mask(concatenated)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.text, [
            "KEY = (",
            "    \"\(FakeSecrets.begin)\\n\"",
            "    \"\(marker)\\n\"",
            "    b\"\(marker)\\n\"",
            "    \"\(marker)\\n\"",
            "    \"\(FakeSecrets.end)\\n\"",
            ")"
        ].joined(separator: "\r\n"))

        let inline = "let k = \"\(FakeSecrets.begin)\\n\(body.joined(separator: "\\n"))\\n\(FakeSecrets.end)\"; use(k)"
        XCTAssertEqual(SecretMasker.mask(inline).text, "let k = \"\(FakeSecrets.begin)\\n\(marker)\\n\(FakeSecrets.end)\"; use(k)")

        let block = { (line: String) in "\"\(FakeSecrets.begin)\\n\(line)\\n\(FakeSecrets.end)\"" }
        let twoKeys = SecretMasker.mask("keys = [\(block(body[0])), \(block(body[1]))]")
        XCTAssertEqual(twoKeys.count, 2)
        XCTAssertEqual(twoKeys.text, "keys = [\(block(marker)), \(block(marker))]")
    }

    func testPEMCutOffBySlicingIsStillMasked() {
        let body = FakeSecrets.pemBody(lines: 3)
        // Header kept, footer elided: masking stops at the first code line.
        let headOnly = ["let pem = \"\"\"", FakeSecrets.begin, body[0], body[1], "// … (12줄 생략)", body[2], "func next() { run(pem) }"]
        let head = SecretMasker.mask(headOnly.joined(separator: "\n")).text.components(separatedBy: "\n")
        XCTAssertEqual(head, ["let pem = \"\"\"", FakeSecrets.begin, marker, marker, "// … (12줄 생략)", marker, "func next() { run(pem) }"])
        // Footer kept, header elided.
        let tailOnly = ["func load() {", body[1], body[2], body[3], FakeSecrets.end, "}"]
        let tail = SecretMasker.mask(tailOnly.joined(separator: "\n")).text.components(separatedBy: "\n")
        XCTAssertEqual(tail, ["func load() {", marker, marker, marker, FakeSecrets.end, "}"])
    }

    func testPEMAssemblyCodeIsNotMasked() {
        let code = [
            "var lines = [\"\(FakeSecrets.begin)\"]",
            "lines.append(contentsOf: chunks)",
            "lines.append(\"\(FakeSecrets.end)\")",
            "let pem = \"\(FakeSecrets.begin)\\n\\(body)\\n\(FakeSecrets.end)\"",
            "if pem.hasPrefix(\"\(FakeSecrets.begin)\") {",
            "}",
            "    return decodeKeyMaterial(pem)"
        ].joined(separator: "\n")
        let result = SecretMasker.mask(code)
        XCTAssertEqual(result.text, code)
        XCTAssertEqual(result.count, 0)
    }

    func testFastPathReturnsSameStorageAndMaskingIsDeterministic() {
        var plain = String(repeating: "func value() -> Int { return 42 } // high weight light\n", count: 2000)
        var same = SecretMasker.mask(plain).text
        XCTAssertEqual(same, plain)
        let shared = plain.withUTF8 { a in same.withUTF8 { b in a.baseAddress == b.baseAddress } }
        XCTAssertTrue(shared, "fast path must not copy or rebuild the text")
        // A candidate prefix without a full match also keeps the original.
        var near = plain + "let AKIA_PREFIX = 1\n"
        var nearResult = SecretMasker.mask(near).text
        XCTAssertTrue(near.withUTF8 { a in nearResult.withUTF8 { b in a.baseAddress == b.baseAddress } })

        let mixed = "a = \"\(FakeSecrets.aws)\"\n" + ([FakeSecrets.begin] + FakeSecrets.pemBody(lines: 2) + [FakeSecrets.end]).joined(separator: "\n")
        XCTAssertEqual(SecretMasker.mask(mixed).text, SecretMasker.mask(mixed).text)
        XCTAssertEqual(SecretMasker.mask(mixed).count, 2)
        XCTAssertEqual(SecretMasker.mask(SecretMasker.mask(mixed).text).count, 0)
    }

    func testOpenAIOlderAndServiceKeysAreMasked() {
        for secret in [FakeSecrets.openAILegacy, FakeSecrets.openAIService, FakeSecrets.openAIAdmin] {
            let result = SecretMasker.mask("OPENAI_API_KEY=\(secret)\nnext()")
            XCTAssertEqual(result.text, "OPENAI_API_KEY=\(marker)\nnext()", String(secret.prefix(8)))
            XCTAssertEqual(result.count, 1)
        }
        // "sk-" with the wrong length or without the OpenAI marker stays.
        let lookalike = "sk-" + String(repeating: "aB3d", count: 5) + "T3BlbkFX" + String(repeating: "Zy9x", count: 5)
        XCTAssertEqual(SecretMasker.mask("let id = \"\(lookalike)\"").count, 0)
        XCTAssertEqual(SecretMasker.mask("css: .sk-button, task-list").count, 0)
    }

    func testURLPasswordIsMaskedAndUserAndHostStay() {
        let password = "s3cr" + "Et!9x"
        let cases = [
            ("DATABASE_URL=postgres://app:\(password)@db.internal:5432/shop", "DATABASE_URL=postgres://app:\(marker)@db.internal:5432/shop"),
            ("url = \"mongodb+srv://svc:\(password)@cluster0.example.net/x\"", "url = \"mongodb+srv://svc:\(marker)@cluster0.example.net/x\""),
            ("git clone https://bot:\(password)@github.com/org/repo.git", "git clone https://bot:\(marker)@github.com/org/repo.git"),
            ("a: redis://:\(password)@cache:6379", "a: redis://:\(marker)@cache:6379"),
        ]
        for (input, expected) in cases {
            let result = SecretMasker.mask(input + "\nnext()")
            XCTAssertEqual(result.text, expected + "\nnext()")
            XCTAssertEqual(result.count, 1)
        }
    }

    func testURLPlaceholdersAndOrdinaryURLsStay() {
        let kept = [
            "postgres://postgres:postgres@localhost:5432/dev",
            "mysql://root:password@127.0.0.1/app",
            "amqp://guest:guest@rabbit:5672",
            "f\"postgresql://{user}:{password}@{host}/db\"",
            "`postgres://${DB_USER}:${DB_PASSWORD}@${DB_HOST}`",
            "fmt.Sprintf(\"postgres://%s:%s@%s\", u, p, h)",
            "postgres://user:<password>@host/db",
            "redis://default:****@cache",
            "https://example.com:8443/path?a=b@c",
            "ssh://git@github.com:22/org/repo",
            "git@github.com:org/repo.git",
            "http://localhost:3000/@user/profile",
            "mailto:someone@example.com",
        ]
        for line in kept { XCTAssertEqual(SecretMasker.mask(line).count, 0, line) }
    }
}
