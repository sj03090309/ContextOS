import Foundation

/// Matches project-relative paths against one `.gitignore`.
///
/// Follows Git's own rules: comments, blank lines, `*` / `?` / `[…]` globs,
/// `**` between slashes, leading-`/` (and any mid-`/`) root anchoring,
/// trailing-`/` directory-only patterns, and `!` negation with last-match-wins.
/// ProjectScanner composes this matcher at each directory's scope. A nil
/// decision lets parent rules stand; a matching child rule can override them.
///
/// Patterns come from the repository, so matching must stay cheap whatever they
/// say: the comparison below returns only to the last `*` and the last `**`,
/// never through every combination of them as a backtracking regex would.
public struct GitignoreMatcher: Sendable {

    private struct Rule: Sendable {
        let glob: [Token]
        /// The pattern holds a slash, so it is compared with the whole path;
        /// otherwise with the last component only.
        let anchored: Bool
        let negated: Bool
        let directoryOnly: Bool
        /// The same answer as `glob` for a pattern with no glob inside it,
        /// spelled as a byte comparison. Every scanned path is tested against
        /// every rule on every query, and most rules are plain names.
        let shortcut: Shortcut?
    }

    private enum Shortcut: Sendable {
        /// `name`: the last path component is `name`.
        case name([UInt8])
        /// `*tail` (e.g. `*.log`): the last path component ends with `tail`.
        case suffix([UInt8])
        /// `dir/file`: the whole path.
        case exact([UInt8])
    }

    private enum Token: Sendable {
        case byte(UInt8)
        /// `?`: any byte but `/`.
        case any
        /// `[…]`: the bytes it accepts, never `/`.
        case set(ByteSet)
        /// `*`: anything within one component.
        case star
        /// `**/`: any number of whole leading folders, also none.
        case folders
        /// `/**` at the end: everything beneath.
        case rest
    }

    private struct ByteSet: Sendable {
        private var bits: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        func contains(_ byte: UInt8) -> Bool {
            let word: UInt64
            switch byte >> 6 {
            case 0: word = bits.0
            case 1: word = bits.1
            case 2: word = bits.2
            default: word = bits.3
            }
            return word & (1 << UInt64(byte & 63)) != 0
        }
        mutating func insert(_ byte: UInt8) {
            let bit: UInt64 = 1 << UInt64(byte & 63)
            switch byte >> 6 {
            case 0: bits.0 |= bit
            case 1: bits.1 |= bit
            case 2: bits.2 |= bit
            default: bits.3 |= bit
            }
        }
    }

    private static let slash = UInt8(ascii: "/")
    private static let backslash = UInt8(ascii: "\\")

    private var rules: [Rule] = []
    private let ignoringCase: Bool

    public var isEmpty: Bool { rules.isEmpty }

    /// `ignoringCase` is what Git does on a volume that ignores case
    /// (`core.ignorecase`), the macOS default. ASCII letters only, as in Git.
    public init(patterns: [String], ignoringCase: Bool = false) {
        self.ignoringCase = ignoringCase
        for raw in patterns {
            guard let rule = Self.compile(raw, ignoringCase: ignoringCase) else { continue }
            rules.append(rule)
        }
    }

    /// The patterns of a `.gitignore` as stored: lines end in LF or CRLF, a
    /// byte order mark is skipped, and a line in another encoding costs only
    /// itself, not the rest of the file.
    public init(contents: Data, ignoringCase: Bool = false) {
        var bytes = contents[...]
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        self.init(patterns: bytes.split(separator: 0x0A, omittingEmptySubsequences: true).map { line in
            String(decoding: line.last == 0x0D ? line.dropLast() : line, as: UTF8.self)
        }, ignoringCase: ignoringCase)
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

    /// `shortcuts: false` evaluates every rule with its glob — the reference
    /// the byte comparisons are tested against.
    func decision(_ relativePath: String, isDirectory: Bool, shortcuts: Bool) -> Bool? {
        let path = ignoringCase ? relativePath.utf8.map(Self.lowered) : Array(relativePath.utf8)
        return path.withUnsafeBufferPointer { path in
            let name = UnsafeBufferPointer(rebasing: path[((path.lastIndex(of: Self.slash) ?? -1) + 1)...])
            func ends(_ whole: UnsafeBufferPointer<UInt8>, with tail: [UInt8]) -> Bool {
                whole.count >= tail.count && whole[(whole.count - tail.count)...].elementsEqual(tail)
            }
            // The last matching rule decides, so look from the end.
            for rule in rules.reversed() {
                if rule.directoryOnly && !isDirectory { continue }
                let matched: Bool
                switch shortcuts ? rule.shortcut : nil {
                case .name(let wanted): matched = name.count == wanted.count && ends(name, with: wanted)
                case .suffix(let tail): matched = ends(name, with: tail)
                case .exact(let wanted): matched = path.count == wanted.count && ends(path, with: wanted)
                case nil: matched = Self.matches(rule.glob, rule.anchored ? path : name)
                }
                if matched { return !rule.negated }
            }
            return nil
        }
    }

    // MARK: - Glob comparison

    /// On a mismatch, first let the last `*` take one more byte, then let the
    /// last `**/` take one more folder. Earlier ones never need another try:
    /// what follows them already matched at the earliest possible place.
    private static func matches(_ glob: [Token], _ text: UnsafeBufferPointer<UInt8>) -> Bool {
        var g = 0, t = 0
        var star: (g: Int, t: Int)?, folders: (g: Int, t: Int)?
        while true {
            if g < glob.count {
                switch glob[g] {
                case .rest: return true
                case .folders:
                    folders = (g + 1, t); star = nil
                    g += 1
                    continue
                case .star:
                    star = (g + 1, t)
                    g += 1
                    continue
                case .byte(let byte):
                    if t < text.count, text[t] == byte { g += 1; t += 1; continue }
                case .any:
                    if t < text.count, text[t] != slash { g += 1; t += 1; continue }
                case .set(let set):
                    if t < text.count, set.contains(text[t]) { g += 1; t += 1; continue }
                }
            } else if t == text.count {
                return true
            }
            if let last = star, last.t < text.count, text[last.t] != slash {
                star = (last.g, last.t + 1)
                g = last.g; t = last.t + 1
                continue
            }
            guard let last = folders, let next = text[last.t...].firstIndex(of: slash) else { return false }
            folders = (last.g, next + 1); star = nil
            g = last.g; t = next + 1
        }
    }

    // MARK: - Pattern compilation

    private static func compile(_ raw: String, ignoringCase: Bool) -> Rule? {
        var pattern = Array(raw.utf8)
        // Comments and blanks.
        if pattern.first == UInt8(ascii: "#") { return nil }
        // Git strips trailing spaces unless a backslash escapes them.
        while pattern.last == UInt8(ascii: " ") {
            let escapes = pattern.dropLast().reversed().prefix { $0 == backslash }.count
            if escapes % 2 == 1 { break }
            pattern.removeLast()
        }

        var negated = false
        if pattern.first == UInt8(ascii: "!") {
            negated = true
            pattern.removeFirst()
        }
        var directoryOnly = false
        if pattern.last == slash {
            directoryOnly = true
            pattern.removeLast()
        }
        if pattern.isEmpty { return nil }

        // A slash anywhere (now that the trailing one is gone) anchors the
        // pattern to the project root; otherwise it matches at any depth.
        let anchored = pattern.contains(slash)
        if pattern.first == slash { pattern.removeFirst() }
        if ignoringCase { pattern = foldingLiterals(pattern) }

        guard let glob = tokens(pattern, anchored: anchored, ignoringCase: ignoringCase) else { return nil }
        func literal(_ bytes: ArraySlice<UInt8>) -> Bool {
            !bytes.contains { $0 == UInt8(ascii: "*") || $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "[") || $0 == backslash }
        }
        var shortcut: Shortcut?
        if literal(pattern[...]) {
            shortcut = anchored ? .exact(pattern) : .name(pattern)
        } else if !anchored, pattern.first == UInt8(ascii: "*"), literal(pattern.dropFirst()) {
            shortcut = .suffix(Array(pattern.dropFirst()))
        }
        return Rule(glob: glob, anchored: anchored, negated: negated, directoryOnly: directoryOnly, shortcut: shortcut)
    }

    /// nil for a pattern that can match nothing: an unclosed `[`, an unknown
    /// `[:class:]` or a lone `\` at the end.
    private static func tokens(_ pattern: [UInt8], anchored: Bool, ignoringCase: Bool) -> [Token]? {
        var out: [Token] = [], index = 0
        while index < pattern.count {
            let byte = pattern[index]
            switch byte {
            case UInt8(ascii: "*"):
                let start = index
                while index < pattern.count, pattern[index] == UInt8(ascii: "*") { index += 1 }
                if index - start > 1, anchored, start == 0 || pattern[start - 1] == slash {
                    if index == pattern.count { out.append(.rest); return out }
                    if pattern[index] == slash { out.append(.folders); index += 1; continue }
                }
                out.append(.star)
            case UInt8(ascii: "?"):
                out.append(.any); index += 1
            case backslash:
                guard index + 1 < pattern.count else { return nil }
                out.append(.byte(pattern[index + 1])); index += 2
            case UInt8(ascii: "["):
                guard let (set, next) = byteSet(pattern, at: index, ignoringCase: ignoringCase) else { return nil }
                out.append(.set(set)); index = next
            default:
                out.append(.byte(byte)); index += 1
            }
        }
        return out
    }

    /// The bytes `[…]` at `start` accepts, and the index after it.
    private static func byteSet(_ pattern: [UInt8], at start: Int, ignoringCase: Bool) -> (ByteSet, Int)? {
        var index = start + 1
        var inverted = false
        if index < pattern.count, pattern[index] == UInt8(ascii: "!") || pattern[index] == UInt8(ascii: "^") {
            inverted = true; index += 1
        }
        var ranges: [ClosedRange<UInt8>] = [], classes: [(UInt8) -> Bool] = []
        var first = true, previous: UInt8?
        while true {
            guard index < pattern.count else { return nil }
            var byte = pattern[index]
            // `]` right after the opening is an ordinary member.
            if byte == UInt8(ascii: "]"), !first { break }
            first = false
            if byte == UInt8(ascii: "-"), let low = previous, index + 1 < pattern.count, pattern[index + 1] != UInt8(ascii: "]") {
                index += 1
                if pattern[index] == backslash { index += 1 }
                guard index < pattern.count else { return nil }
                if low <= pattern[index] { ranges.append(low...pattern[index]) }
                previous = nil
            } else if byte == UInt8(ascii: "["), index + 1 < pattern.count, pattern[index + 1] == UInt8(ascii: ":") {
                guard let close = pattern[(index + 2)...].firstIndex(of: UInt8(ascii: "]")) else { return nil }
                if close > index + 2, pattern[close - 1] == UInt8(ascii: ":") {
                    guard let test = namedClass(String(decoding: pattern[(index + 2)..<(close - 1)], as: UTF8.self),
                                                ignoringCase: ignoringCase) else { return nil }
                    classes.append(test)
                    index = close
                    previous = nil
                } else {
                    ranges.append(byte...byte)
                    previous = byte
                }
            } else {
                if byte == backslash {
                    index += 1
                    guard index < pattern.count else { return nil }
                    byte = pattern[index]
                }
                ranges.append(byte...byte)
                previous = byte
            }
            index += 1
        }
        var set = ByteSet()
        for byte in UInt8.min...UInt8.max where byte != slash {
            // Paths arrive in lower case when case is ignored; a range such as
            // `[A-Z]` still has to accept them.
            let upper = ignoringCase && (97...122).contains(byte) ? byte - 32 : byte
            let member = ranges.contains { $0.contains(byte) || ($0.count > 1 && $0.contains(upper)) } || classes.contains { $0(byte) }
            if member != inverted { set.insert(byte) }
        }
        return (set, index + 1)
    }

    private static func namedClass(_ name: String, ignoringCase: Bool) -> ((UInt8) -> Bool)? {
        func lower(_ b: UInt8) -> Bool { (97...122).contains(b) }
        func upper(_ b: UInt8) -> Bool { (65...90).contains(b) }
        func digit(_ b: UInt8) -> Bool { (48...57).contains(b) }
        func graph(_ b: UInt8) -> Bool { (33...126).contains(b) }
        switch name {
        case "alnum": return { lower($0) || upper($0) || digit($0) }
        case "alpha": return { lower($0) || upper($0) }
        case "blank": return { $0 == 32 || $0 == 9 }
        case "cntrl": return { $0 < 32 || $0 == 127 }
        case "digit": return digit
        case "graph": return graph
        case "lower": return lower
        case "print": return { graph($0) || $0 == 32 }
        case "punct": return { graph($0) && !(lower($0) || upper($0) || digit($0)) }
        case "space": return { $0 == 32 || (9...13).contains($0) }
        case "upper": return { upper($0) || (ignoringCase && lower($0)) }
        case "xdigit": return { digit($0) || (97...102).contains($0) || (65...70).contains($0) }
        default: return nil
        }
    }

    private static func lowered(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }

    /// Lower case outside `[…]`, whose members are compared as written.
    private static func foldingLiterals(_ pattern: [UInt8]) -> [UInt8] {
        var out = pattern, index = 0
        while index < out.count {
            if out[index] == backslash, index + 1 < out.count {
                out[index + 1] = lowered(out[index + 1]); index += 2
            } else if out[index] == UInt8(ascii: "["), let (_, next) = byteSet(out, at: index, ignoringCase: true) {
                index = next
            } else {
                out[index] = lowered(out[index]); index += 1
            }
        }
        return out
    }
}
