import Foundation

/// Masks high-confidence secret values in project text before it reaches an
/// agent or the local usage log: PEM private key bodies, a few well-known
/// token shapes, AWS secret access keys assigned to a name that says so, and
/// the password of a `scheme://user:password@host` URL.
/// Line count and surrounding code are kept. Generic
/// `password = ...` guesses are deliberately absent; this is not complete
/// secret detection.
public enum SecretMasker {
    public static let marker = "[ContextOS: 비밀값 가림]"

    public static func notice(count: Int) -> String {
        "// ContextOS: 비밀로 보이는 값 \(count)개를 가렸습니다. 실제 값이 필요하면 파일을 직접 여세요.\n"
    }

    /// The masked text and the number of masked values. Text without any
    /// candidate prefix is returned untouched, before any regex work.
    public static func mask(_ text: String) -> (text: String, count: Int) {
        let hit = text.utf8.withContiguousStorageIfAvailable(candidates) ?? Array(text.utf8).withUnsafeBufferPointer(candidates)
        guard hit.pem || hit.token || hit.named || hit.url else { return (text, 0) }
        var result = text, count = 0
        if hit.pem { count += maskPEM(&result) }
        if hit.token { count += maskTokens(&result) }
        if hit.named { count += maskNamedValues(&result) }
        if hit.url { count += maskURLPasswords(&result) }
        return count == 0 ? (text, 0) : (result, count)
    }

    public static func masked(_ text: String) -> String { mask(text).text }

    // Every pattern below needs one of these literal prefixes.
    private static func candidates(_ b: UnsafeBufferPointer<UInt8>) -> (pem: Bool, token: Bool, named: Bool, url: Bool) {
        func has(_ literal: StaticString, _ i: Int) -> Bool {
            let n = literal.utf8CodeUnitCount
            return i + n <= b.count && literal.withUTF8Buffer { l in (0..<n).allSatisfy { b[i + $0] == l[$0] } }
        }
        func byte(_ i: Int, in set: StaticString) -> Bool {
            i < b.count && set.withUTF8Buffer { $0.contains(b[i]) }
        }
        // "secret" in any case: an AWS secret key has no fixed prefix, so its
        // variable name is what marks it.
        func secretWord(_ i: Int) -> Bool {
            i + 6 <= b.count && "secret".utf8.enumerated().allSatisfy { b[i + $0.offset] | 0x20 == $0.element }
        }
        // `://`, then `:` and `@` before the URL's first `/`, space or quote.
        func userinfo(_ i: Int) -> Bool {
            guard has("://", i) else { return false }
            var j = i + 3, colon = false
            while j < b.count && j < i + 512 {
                switch b[j] {
                case UInt8(ascii: ":"): colon = true
                case UInt8(ascii: "@"): return colon
                case UInt8(ascii: "/"), UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"),
                     UInt8(ascii: "\""), UInt8(ascii: "'"), UInt8(ascii: "`"), UInt8(ascii: "<"), UInt8(ascii: ">"): return false
                default: break
                }
                j += 1
            }
            return false
        }
        var pem = false, token = false, named = false, url = false, i = 0
        while i < b.count && !(pem && token && named && url) {
            switch b[i] {
            case UInt8(ascii: "P"): pem = pem || has("PRIVATE KEY", i)
            case UInt8(ascii: "A"): token = token || has("AKIA", i) || has("ASIA", i) || has("AIza", i)
            case UInt8(ascii: "g"): token = token || has("github_pat_", i) || has("glpat-", i)
                || (byte(i + 1, in: "h") && byte(i + 2, in: "pousr") && byte(i + 3, in: "_"))
            case UInt8(ascii: "x"): token = token || (has("xox", i) && byte(i + 3, in: "abprs") && byte(i + 4, in: "-"))
            case UInt8(ascii: "s"):
                token = token || has("sk-ant-", i) || has("sk-proj-", i) || has("sk-svcacct-", i) || has("sk-admin-", i)
                    || (has("sk-", i) && has("T3BlbkFJ", i + 23))
                    || has("shpat_", i) || has("shpca_", i) || has("shppa_", i) || has("shpss_", i)
                named = named || secretWord(i)
            case UInt8(ascii: "S"): token = token || has("SG.", i); named = named || secretWord(i)
            case UInt8(ascii: "n"): token = token || has("npm_", i)
            case UInt8(ascii: "h"): token = token || has("hf_", i) || has("https://hooks.slack.com/", i)
            case UInt8(ascii: "d"): token = token || has("dop_v1_", i)
            case UInt8(ascii: "p"): token = token || has("pypi-AgE", i)
            case UInt8(ascii: "y"): token = token || has("ya29.", i)
            case UInt8(ascii: "w"): token = token || has("whsec_", i)
            case UInt8(ascii: "e"): token = token || has("eyJ", i)
            case UInt8(ascii: "_"): token = token || has("_live_", i)
            case UInt8(ascii: ":"): url = url || userinfo(i)
            default: break
            }
            i += 1
        }
        return (pem, token, named, url)
    }

    /// At least `count` characters of `set`. ICU keeps a state for every turn
    /// of `{n,}` (and of a possessive loop) and gives up silently, dropping all
    /// later matches, once a run is about 50,000 characters long; a plain `*`
    /// over one set keeps a single state.
    private static func run(_ set: String, _ count: Int) -> String { "[\(set)]{\(count)}[\(set)]*" }

    private static let token = try! NSRegularExpression(pattern: "(?<![A-Za-z0-9_])(?:" + [
        "(?:AKIA|ASIA)[A-Z0-9]{16}", "gh[pousr]_" + run("A-Za-z0-9", 36), "github_pat_" + run("A-Za-z0-9_", 22),
        "xox[abprs]-" + run("A-Za-z0-9_-", 10), "sk-ant-" + run("A-Za-z0-9_-", 20),
        "sk-(?:proj|svcacct|admin)-" + run("A-Za-z0-9_-", 20),
        // OpenAI's older keys: no named prefix, but "T3BlbkFJ" (base64 "OpenAI") in the middle.
        "sk-[A-Za-z0-9]{20}T3BlbkFJ[A-Za-z0-9]{20}",
        "AIza[0-9A-Za-z_-]{35}", "(?:sk|rk)_live_" + run("A-Za-z0-9", 20),
        "glpat-" + run("A-Za-z0-9_-", 20), "npm_[A-Za-z0-9]{36}", "hf_" + run("A-Za-z0-9", 34),
        #"SG\."# + run("A-Za-z0-9_-", 16) + #"\."# + run("A-Za-z0-9_-", 16), "shp(?:at|ca|pa|ss)_[a-f0-9]{32}",
        "dop_v1_[a-f0-9]{64}", "pypi-AgE" + run("A-Za-z0-9_-", 50), #"ya29\."# + run("A-Za-z0-9_-", 20),
        "whsec_" + run("A-Za-z0-9", 24),
        #"https://hooks\.slack\.com/services/T"# + run("A-Z0-9", 1) + "/B" + run("A-Z0-9", 1) + "/" + run("A-Za-z0-9", 20)
    ].joined(separator: "|") + ")(?![A-Za-z0-9_])")

    /// A JWT, matched from the start of its first run of token characters:
    /// trying every `eyJ` inside one long run would take quadratic time.
    private static let jwt = try! NSRegularExpression(pattern: "(?<![A-Za-z0-9_-])(" + run("A-Za-z0-9_-", 13)
        + #")\.eyJ"# + run("A-Za-z0-9_-", 10) + #"\."# + run("A-Za-z0-9_-", 10))
    /// Where the token begins inside that first run.
    private static let jwtHeader = try! NSRegularExpression(pattern: "(?<![A-Za-z0-9_])eyJ")

    private static func jwtRanges(_ text: String) -> [NSRange] {
        let ns = text as NSString
        var ranges: [NSRange] = [], from = 0
        while from < ns.length, let match = jwt.firstMatch(in: text, options: .withTransparentBounds,
                                                          range: NSRange(location: from, length: ns.length - from)) {
            let run = match.range(at: 1)
            if let header = jwtHeader.firstMatch(in: text, options: .withTransparentBounds, range: run),
               NSMaxRange(run) - header.range.location >= 13 {
                ranges.append(NSRange(location: header.range.location, length: NSMaxRange(match.range) - header.range.location))
                from = NSMaxRange(match.range)
            } else {
                from = NSMaxRange(run) // the next run may start one
            }
        }
        return ranges
    }

    private static func maskTokens(_ text: inout String) -> Int {
        let ranges = token.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
        let count = replace(ranges, in: &text)
        guard text.contains(".eyJ") else { return count }
        return count + replace(jwtRanges(text), in: &text)
    }

    /// Puts the marker over ascending, separate ranges.
    private static func replace(_ ranges: [NSRange], in text: inout String) -> Int {
        guard !ranges.isEmpty else { return 0 }
        var out = "", last = text.startIndex
        out.reserveCapacity(text.utf8.count)
        for match in ranges {
            guard let range = Range(match, in: text) else { continue }
            out.append(contentsOf: text[last..<range.lowerBound]); out.append(marker); last = range.upperBound
        }
        out.append(contentsOf: text[last...])
        text = out
        return ranges.count
    }

    /// `AWS_SECRET_ACCESS_KEY = "…"`, `aws_secret_access_key: …`,
    /// `SecretAccessKey => "…"`, `env["AWS_SECRET_ACCESS_KEY"] = "…"` or
    /// `setdefault("AWS_SECRET_ACCESS_KEY", "…")`: the name, at most two closing
    /// quotes or brackets, an optional type (`: String`, `string`), a
    /// separator, an optional fallback expression (`process.env.X ||`), an
    /// optional opening quote, then exactly 40 key characters. Only the value
    /// (group 1) is masked.
    private static let namedValue = try! NSRegularExpression(pattern: [
        #"(?:(?<![A-Za-z0-9])(?i:(?:aws[_-]?)?secret[_-]?(?:access[_-]?)?key)|(?<=[a-z0-9])(?:Aws|AWS)?Secret(?:Access)?Key)(?![A-Za-z0-9])"#,
        #"["'`\]\)]{0,2}(?:\[\])?"#,
        #"(?:\s{0,8}\??:\s{0,8}[^\n=,;(){}"`]{1,60}?(?=\s{0,8}=)|[ \t]{1,8}[A-Za-z][\w.*\[\]]{0,30}(?=\s{0,8}=))?"#,
        #"\s*(?::=|=>|\?\?|\|\||\?:|[:=,]|or\b)"#,
        #"(?:[^\n"'`;]{0,120}(?:["'`][^\n"'`;]{0,80}["'`][^\n"'`;]{0,20})?(?:\|\||\?\?|\?:|\bor\b))?\s*"#,
        #"(?:[@rRbB]?["'`])?([A-Za-z0-9/+]{40})(?![A-Za-z0-9/+=_-])"#
    ].joined())

    private static func maskNamedValues(_ text: inout String) -> Int {
        let ns = text as NSString
        // A real key mixes in a digit, `/` or `+`; a 40-letter identifier
        // (another variable's name) does not.
        let ranges = namedValue.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { $0.range(at: 1) }
            .filter { ns.substring(with: $0).contains { $0.isNumber || $0 == "/" || $0 == "+" } }
        return replace(ranges, in: &text)
    }

    /// `postgres://app:s3cr3t@db:5432/x` or Redis's `redis://:s3cr3t@cache`:
    /// group 2 is the password, group 1 the (possibly empty) user. The user
    /// name and host stay, so the agent still sees where the URL points. A raw
    /// `@` inside the password belongs to it: the last one before the host counts.
    private static let urlPassword = try! NSRegularExpression(pattern:
        #"(?<![A-Za-z0-9+.-])[A-Za-z][A-Za-z0-9+.-]*://([^\s/:@'"`<>]*):([^\s/@'"`<>][^\s/@'"`<>]*(?:@[^\s/@'"`<>?#,;&=][^\s/@'"`<>?#,;&=]*){0,4})@"#)
    /// Values a URL in code or docs holds in place of a password: a template
    /// or format slot (`${DB_PASSWORD}`, `$DB_PASSWORD`, `{password}`, `\(password)`,
    /// `#{password}`, `%s`, `%(password)s`), a mask, or a stock local-development
    /// word. Hiding them would hide the variable an agent needs, not a secret.
    /// The whole value must be the slot: `%40…` is an encoded character and
    /// `$up3r…` a real password.
    private static let placeholderPassword = try! NSRegularExpression(pattern: "^(?:" + [
        #".*(?:\$\{|\\\(.*\)|#\{.*\}).*"#, #"\$(?:[A-Z_][A-Z0-9_]*|[A-Za-z_]+|[0-9]|\(.*\))"#,
        #"%[-+#0-9.$\[\]]*[sdvq]"#, #"%\([A-Za-z0-9_.]+\)s"#, #"%[A-Za-z_][A-Za-z0-9_]*%"#, #"%?\{.*\}"#, #"\[.*\]"#, #"\*+"#,
        "(?i:pass(?:word|wd)?|pwd|secret|changeme|example|test|dummy|user(?:name)?|admin|root|postgres|mysql|redis|guest|x{3,})"
    ].joined(separator: "|") + ")$")

    private static func maskURLPasswords(_ text: inout String) -> Int {
        let ns = text as NSString
        let ranges = urlPassword.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match -> NSRange? in
            let user = ns.substring(with: match.range(at: 1)), password = ns.substring(with: match.range(at: 2))
            let whole = NSRange(location: 0, length: (password as NSString).length)
            guard password != user, whole.length > 256 || placeholderPassword.firstMatch(in: password, range: whole) == nil else { return nil }
            return match.range(at: 2)
        }
        return replace(ranges, in: &text)
    }

    private static let pemMark = try! NSRegularExpression(pattern: "-----(BEGIN|END) (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----")
    // Base64 runs; an escape such as `\n` splits a run and is skipped.
    private static let base64Run = try! NSRegularExpression(pattern: #"\\.|[A-Za-z0-9+/=][A-Za-z0-9+/=]*"#)
    // `120: `, `120:`, `120\t`, `120 | ` or `src/key.py:120:` in front of a line:
    // hook output numbers the lines before the text reaches the masker.
    private static let gutter = try! NSRegularExpression(pattern: #"^(?:[^\s"'`]*[:-])?[ \t]*[0-9]{1,9}(?:[:\t→]|[ \t]*[|│]|-)[ \t]?"#)

    /// Masks key bodies line by line, so line count stays the same. A block
    /// cut off by slicing is followed only across lines that look like key data.
    private static func maskPEM(_ text: inout String) -> Int {
        // One pass finds the header and footer lines; a mere mention of
        // "PRIVATE KEY" costs no line split.
        let starts = pemMark.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range.location)
        guard !starts.isEmpty else { return 0 }
        var markLines = Set<Int>(), row = 0, offset = 0, k = 0
        for unit in text.utf16 {
            while k < starts.count && starts[k] == offset { markLines.insert(row); k += 1 }
            if k == starts.count { break }
            if unit == 10 { row += 1 }
            offset += 1
        }
        var lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String(Substring($0)) }
        func marks(_ i: Int) -> [(begin: Bool, range: NSRange)] {
            guard markLines.contains(i) else { return [] }
            let line = lines[i] as NSString
            return pemMark.matches(in: lines[i], range: NSRange(location: 0, length: line.length))
                .map { (line.substring(with: $0.range(at: 1)) == "BEGIN", $0.range) }
        }
        func numbering(_ i: Int) -> Int {
            gutter.firstMatch(in: lines[i], range: NSRange(location: 0, length: lines[i].utf16.count)).map { NSMaxRange($0.range) } ?? 0
        }
        func runs(_ i: Int, from start: Int? = nil, to: Int? = nil) -> [NSRange] {
            let line = lines[i] as NSString
            let end = to ?? line.length, from = min(start ?? numbering(i), end)
            return base64Run.matches(in: lines[i], range: NSRange(location: from, length: end - from))
                .map(\.range).filter { line.character(at: $0.location) != 0x5C }
        }
        // A full body line carries a digit, `+` or `/`; identifiers rarely do.
        func payload(_ i: Int, _ run: NSRange, minimum: Int) -> Bool {
            run.length >= minimum && (minimum < 16 || (lines[i] as NSString).substring(with: run).contains { $0.isNumber || $0 == "+" || $0 == "/" })
        }
        func body(_ i: Int, minimum: Int = 16) -> NSRange? {
            let found = runs(i)
            guard let best = found.max(by: { $0.length < $1.length }), payload(i, best, minimum: minimum),
                  found.allSatisfy({ $0 == best || $0.length < 3 }) else { return nil }
            return best
        }
        func filler(_ i: Int) -> Bool {
            runs(i).allSatisfy { $0.length < 3 } || lines[i].contains("Proc-Type:") || lines[i].contains("DEK-Info:")
        }
        func replace(_ i: Int, _ range: NSRange) { lines[i] = (lines[i] as NSString).replacingCharacters(in: range, with: marker) }
        // Key data beside a header or footer on the same line.
        func span(_ i: Int, from: Int?, to: Int, minimum: Int) -> Bool {
            let kept = runs(i, from: from, to: to)
            guard kept.contains(where: { payload(i, $0, minimum: minimum) }),
                  let first = kept.first(where: { $0.length >= 3 }), let last = kept.last(where: { $0.length >= 3 }) else { return false }
            replace(i, NSRange(location: first.location, length: NSMaxRange(last) - first.location))
            return true
        }
        var count = 0, i = 0
        // Rightmost edits first on a line, so earlier ranges stay valid.
        while i < lines.count {
            let found = marks(i)
            guard let last = found.last else { i += 1; continue }
            var next = i + 1
            if last.begin {
                // A header left open continues over the following key lines.
                var masked = span(i, from: NSMaxRange(last.range), to: lines[i].utf16.count, minimum: 16)
                var j = i + 1, sawBody = false
                while j < lines.count {
                    if let mark = marks(j).first {
                        if !mark.begin {
                            masked = span(j, from: nil, to: mark.range.location, minimum: sawBody ? 3 : 16) || masked
                            j += 1
                        }
                        break
                    }
                    let tail = sawBody && marks(j + 1).first.map { !$0.begin } == true
                    if let run = body(j, minimum: tail ? 3 : 16) { replace(j, run); sawBody = true; masked = true }
                    else if !filler(j) { break }
                    j += 1
                }
                if masked { count += 1 }
                next = j
            }
            // Complete blocks within this line.
            for k in stride(from: found.count - 1, to: 0, by: -1) where found[k - 1].begin && !found[k].begin {
                if span(i, from: NSMaxRange(found[k - 1].range), to: found[k].range.location, minimum: 16) { count += 1 }
            }
            if let first = found.first, !first.begin {
                // A footer whose header was cut off: walk back over key lines.
                var masked = span(i, from: nil, to: first.range.location, minimum: 16)
                var j = i - 1
                // A short last line counts only after a full body line.
                if j > 0, body(j) == nil, let tail = body(j, minimum: 3), body(j - 1) != nil { replace(j, tail); masked = true; j -= 1 }
                while j >= 0, marks(j).isEmpty {
                    if let run = body(j) { replace(j, run); masked = true } else if !filler(j) { break }
                    j -= 1
                }
                if masked { count += 1 }
            }
            i = next
        }
        if count > 0 { text = lines.joined(separator: "\n") }
        return count
    }
}
