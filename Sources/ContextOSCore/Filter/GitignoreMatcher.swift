import Foundation

/// Matches project-relative paths against the root `.gitignore`.
///
/// Supports the common subset of gitignore syntax: comments, blank lines,
/// `*` / `?` / `**` globs, leading-`/` (and any mid-`/`) root anchoring,
/// trailing-`/` directory-only patterns, and `!` negation with last-match-wins.
/// ProjectScanner composes this matcher at each directory's scope. A nil
/// decision lets parent rules stand; a matching child rule can override them.
public struct GitignoreMatcher: Sendable {

    private struct Rule: @unchecked Sendable {
        let regex: NSRegularExpression
        let negated: Bool
        let directoryOnly: Bool
        /// The same answer as `regex` for a pattern with no glob inside it,
        /// spelled as a byte comparison. Every scanned path is tested against
        /// every rule on every query, and most rules are plain names.
        let shortcut: Shortcut?
    }

    private enum Shortcut {
        /// `name`: the path is `name` or ends with `/name`.
        case name([UInt8])
        /// `*tail` (e.g. `*.log`): the last path component ends with `tail`.
        case suffix([UInt8])
        /// `dir/file`: the whole path.
        case exact([UInt8])
    }

    private var rules: [Rule] = []

    public var isEmpty: Bool { rules.isEmpty }

    public init(patterns: [String]) {
        for raw in patterns {
            guard let rule = Self.compile(raw) else { continue }
            rules.append(rule)
        }
    }

    /// Whether `relativePath` (project-relative, "/"-separated, no leading "/")
    /// is ignored. Directory matches imply everything beneath them, which the
    /// scanner honors by pruning matched directories wholesale.
    public func isIgnored(_ relativePath: String, isDirectory: Bool) -> Bool {
        decision(relativePath, isDirectory: isDirectory) ?? false
    }

    public func decision(_ relativePath: String, isDirectory: Bool) -> Bool? {
        decision(relativePath, isDirectory: isDirectory, shortcuts: true)
    }

    /// `shortcuts: false` evaluates every rule with its regex — the reference
    /// the byte comparisons are tested against.
    func decision(_ relativePath: String, isDirectory: Bool, shortcuts: Bool) -> Bool? {
        var ignored: Bool?
        let bytes = relativePath.utf8
        // The regexes treat line terminators specially (`.` stops at one, `$`
        // accepts one at the end). A path that may hold one — any byte that
        // can start U+000A…U+000D, U+0085, U+2028 or U+2029 — keeps the regex.
        let plain = shortcuts && !bytes.contains { (byte: UInt8) -> Bool in
            (byte >= 0x0A && byte <= 0x0D) || byte == 0xC2 || byte == 0xE2
        }
        var range: NSRange?
        for rule in rules {
            if rule.directoryOnly && !isDirectory { continue }
            let matched: Bool
            if plain, let shortcut = rule.shortcut {
                switch shortcut {
                case .name(let name):
                    if bytes.count == name.count {
                        matched = bytes.elementsEqual(name)
                    } else if bytes.count > name.count, bytes.suffix(name.count).elementsEqual(name) {
                        let separator = bytes.index(bytes.endIndex, offsetBy: -(name.count + 1))
                        matched = bytes[separator] == UInt8(ascii: "/")
                    } else {
                        matched = false
                    }
                case .suffix(let tail):
                    matched = bytes.count >= tail.count && bytes.suffix(tail.count).elementsEqual(tail)
                case .exact(let path):
                    matched = bytes.elementsEqual(path)
                }
            } else {
                let whole = range ?? NSRange(relativePath.startIndex..<relativePath.endIndex, in: relativePath)
                range = whole
                matched = rule.regex.firstMatch(in: relativePath, range: whole) != nil
            }
            if matched { ignored = !rule.negated }
        }
        return ignored
    }

    // MARK: - Pattern compilation

    private static func compile(_ raw: String) -> Rule? {
        var pattern = raw
        // Comments and blanks. (Escaped "\#" literals are rare; not supported.)
        if pattern.hasPrefix("#") { return nil }
        // Git strips unescaped trailing spaces.
        while pattern.hasSuffix(" ") && !pattern.hasSuffix("\\ ") { pattern.removeLast() }
        if pattern.isEmpty { return nil }

        var negated = false
        if pattern.hasPrefix("!") {
            negated = true
            pattern.removeFirst()
        }

        var directoryOnly = false
        if pattern.hasSuffix("/") {
            directoryOnly = true
            pattern.removeLast()
        }
        if pattern.isEmpty { return nil }

        // A slash anywhere (now that the trailing one is gone) anchors the
        // pattern to the project root; otherwise it matches at any depth.
        let anchored = pattern.contains("/")
        if pattern.hasPrefix("/") { pattern.removeFirst() }

        var body = ""
        var index = pattern.startIndex
        while index < pattern.endIndex {
            let ch = pattern[index]
            switch ch {
            case "*":
                let next = pattern.index(after: index)
                if next < pattern.endIndex, pattern[next] == "*" {
                    // "**" spans directories. Swallow an adjacent "/" so
                    // "a/**/b" also matches "a/b".
                    index = pattern.index(after: next)
                    if index < pattern.endIndex, pattern[index] == "/" {
                        body += "(?:.*/)?"
                        index = pattern.index(after: index)
                    } else {
                        body += ".*"
                    }
                    continue
                }
                body += "[^/]*"
            case "?":
                body += "[^/]"
            case "\\":
                // Escaped literal (e.g. "\ " or "\#").
                let next = pattern.index(after: index)
                if next < pattern.endIndex {
                    body += NSRegularExpression.escapedPattern(for: String(pattern[next]))
                    index = pattern.index(after: next)
                    continue
                }
            default:
                body += NSRegularExpression.escapedPattern(for: String(ch))
            }
            index = pattern.index(after: index)
        }

        let prefix = anchored ? "^" : "^(?:.*/)?"
        guard let regex = try? NSRegularExpression(pattern: prefix + body + "$") else { return nil }
        // `*`, `?` and `\` are the only characters the loop above gives a
        // meaning; without them the body is the pattern text itself.
        func literal(_ text: Substring) -> Bool { !text.contains { $0 == "*" || $0 == "?" || $0 == "\\" } }
        var shortcut: Shortcut?
        if literal(pattern[...]) {
            shortcut = anchored ? .exact(Array(pattern.utf8)) : .name(Array(pattern.utf8))
        } else if !anchored, pattern.hasPrefix("*"), literal(pattern.dropFirst()) {
            shortcut = .suffix(Array(pattern.dropFirst().utf8))
        }
        return Rule(regex: regex, negated: negated, directoryOnly: directoryOnly, shortcut: shortcut)
    }
}
