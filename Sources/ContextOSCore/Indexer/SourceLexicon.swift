import Foundation

/// A transient lexical view, not an AST. Keep line positions while masking
/// comments and literal text; interpolation expressions remain visible. Both
/// declaration ranges and local dependency lookup use this same view.
struct SourceLexicon {
    let lines: [String]
    let codeLines: [String]
    let literalLines: Set<Int>
    private let literalEnds: [Int: Int]
    private let braceEnds: [Int: Int]
    private let lineOffsets: [Int]
    private let language: Language
    let uncertain: Bool

    init(source: String, language: Language, lines: [String]? = nil) {
        // A Vue/Svelte component lexes as TypeScript over its `<script>`
        // blocks; template and style lines are blank code on the same lines.
        self.language = language.scriptHost
        self.lines = lines ?? source.sourceLines().map(String.init)
        let bytes = language.scriptHost == language ? Array(source.utf8) : ComponentScript.blankingNonScript(Array(source.utf8))
        var scanner = Masker(bytes: bytes, language: language.scriptHost)
        scanner.file()
        // A CRLF ending is not code: left in, `)\r` never closed a Go import
        // block and a blank `\r` line ended a Python body.
        codeLines = String(decoding: scanner.masked, as: UTF8.self).sourceLines().map(String.init)
        literalLines = scanner.literalLines
        literalEnds = scanner.literalEnds
        braceEnds = scanner.braceEnds
        lineOffsets = scanner.lineOffsets
        uncertain = scanner.uncertain
    }

    // MARK: - Declaration ranges

    /// How many lines a declaration's header may take before its `{`.
    private static let headerLimit = 32

    private func trimmed(_ index: Int) -> String { codeLines[index].trimmingCharacters(in: .whitespaces) }

    private func nextContent(after index: Int) -> Int? {
        var next = index + 1
        while next < codeLines.count { if !trimmed(next).isEmpty { return next }; next += 1 }
        return nil
    }

    private static func indent(_ text: String) -> Int {
        var count = 0
        for c in text.utf8 {
            if c == 32 { count += 1 } else if c == 9 { count += 4 } else { break }
        }
        return count
    }

    /// Inclusive, 1-based end of a declaration with a `{ … }` body or none.
    /// Ranges reuse brace pairs collected during the lexical pass. Looking for
    /// the first body brace ignores object types/default closures in parameters.
    func blockEnd(start: Int) -> Int {
        var parentheses = 0, brackets = 0, angles = 0
        var colon = false, sawParameters = false, typeBraces = 0
        var previous: UInt8 = 0
        var last = start // the last line that belongs to this header
        var firstComplete: Int? // the first line that leaves no bracket open
        let scripted = language == .typescript || language == .javascript
        let newlineEnds = language == .swift || language == .kotlin || language == .go || language == .scala
        let goFunction = language == .go && trimmed(start).hasPrefix("func")
        for i in start..<min(codeLines.count, start + Self.headerLimit) {
            let line = trimmed(i)
            if line.isEmpty { continue }
            if i > start && parentheses <= 0 && brackets <= 0 && angles <= 0 && typeBraces == 0 {
                if newlineEnds {
                    if language == .scala && trimmed(last).hasSuffix(":") { return indentedEnd(start: start, header: last) }
                    if !continuesHeader(trimmed(last), next: line) { return last + 1 }
                } else if startsDeclaration(line) { return last + 1 }
            }
            for (column, c) in codeLines[i].utf8.enumerated() {
                if typeBraces > 0 {
                    if c == 123 { typeBraces += 1 }
                    if c == 125 { typeBraces -= 1 }
                    if typeBraces == 0 { previous = c }
                    continue
                }
                if c == 40 { parentheses += 1; sawParameters = true }
                if c == 41 { parentheses -= 1 }
                if c == 91 { brackets += 1 }
                if c == 93 { brackets -= 1 }
                if parentheses == 0 && brackets == 0 {
                    if scripted && c == 60 { angles += 1 }
                    if scripted && c == 62 && previous != 61 && angles > 0 { angles -= 1 }
                    if c == 58 { colon = true }
                    if c == 123 {
                        if opensTypeBrace(line: i, column: column, previous: previous, inGenerics: angles > 0,
                                          afterColon: colon, afterParameters: sawParameters, goFunction: goFunction) {
                            typeBraces = 1
                            continue
                        }
                        return braceEnds[lineOffsets[i] + column] ?? codeLines.count
                    }
                    // A multiline `=> expr;` or prototype ends on its `;` line.
                    if c == 59 { return i + 1 }
                    // `fn size() -> jint,` inside a macro has neither.
                    if c == 125, language == .rust, let firstComplete { return firstComplete + 1 }
                    if c == 125 { return codeLines[i].utf8.prefix(column).contains { $0 != 32 && $0 != 9 } ? i + 1 : last + 1 }
                }
                if c != 32 && c != 9 { previous = c }
            }
            last = i
            if firstComplete == nil && parentheses <= 0 && brackets <= 0 { firstComplete = i }
        }
        if start + Self.headerLimit >= codeLines.count && parentheses <= 0 && brackets <= 0 { return last + 1 }
        return codeLines.count // unresolved signature/body boundary: retain it
    }

    /// A `{` that is part of a signature's types, not the body.
    private func opensTypeBrace(line: Int, column: Int, previous: UInt8, inGenerics: Bool,
                                afterColon: Bool, afterParameters: Bool, goFunction: Bool) -> Bool {
        switch language {
        case .typescript, .javascript:
            // `<T extends { id: string }>`, `helper(): { allowed: boolean } { … }`
            // and `value is { id: string } { … }`.
            return inGenerics || (afterColon && ([UInt8(58), 60, 44, 124, 38, 63].contains(previous) || word(before: column, line: line) == "is"))
        case .go where goFunction:
            // `func Load() map[string]interface{} {`
            return ["interface", "struct"].contains(word(before: column, line: line))
        case .cpp:
            // `Widget::Widget() : count_{0}, name_(n) {`
            return afterColon && afterParameters && (Masker.isWord(previous) || previous == 62)
        default: return false
        }
    }

    private func word(before column: Int, line: Int) -> String {
        let before = codeLines[line].utf8.prefix(column).reversed().drop { $0 == 32 || $0 == 9 }
        return String(decoding: before.prefix { Masker.isWord($0) }.reversed(), as: UTF8.self)
    }

    /// Where a line break ends a statement, whether `next` still belongs to a header.
    private func continuesHeader(_ line: String, next: String) -> Bool {
        if [",", "(", "[", "=", "&", "|", ":", "->", "<", "."].contains(where: line.hasSuffix) || line.hasSuffix(" where") { return true }
        if ["{", "(", ":", ",", "=", "->", "&", "|", "."].contains(where: next.hasPrefix) { return true }
        let words = ["where", "throws", "rethrows", "async", "by", "extends", "with", "derives"]
        if language != .go, words.contains(where: { next == $0 || next.hasPrefix($0 + " ") || next.hasPrefix($0 + "(") }) { return true }
        return language == .kotlin && Self.kotlinConstructor.firstCaptured(in: next) != nil
    }

    private static let kotlinConstructor = CompiledRegex(#"^(?:@\S+\s+|(?:public|private|protected|internal)\s+)*(constructor)\b"#)

    private func startsDeclaration(_ line: String) -> Bool {
        if ["func ", "def ", "function ", "class ", "struct ", "export "].contains(where: line.hasPrefix) { return true }
        // Overloads and ambient declarations without semicolons.
        return (language == .typescript || language == .javascript)
            && ["const ", "let ", "var ", "async function", "declare ", "abstract ", "interface ", "type ", "enum ", "import "].contains(where: line.hasPrefix)
    }

    /// End of a Scala 3 body: the lines indented deeper than its header, plus
    /// an `end Name` marker.
    private func indentedEnd(start: Int, header: Int) -> Int {
        let base = Self.indent(codeLines[start])
        var end = header + 1
        for i in (header + 1)..<codeLines.count where !trimmed(i).isEmpty {
            if Self.indent(codeLines[i]) <= base {
                return trimmed(i).hasPrefix("end ") && Self.indent(codeLines[i]) == base ? i + 1 : end
            }
            end = max(i + 1, literalEnds[i + 1] ?? 0)
        }
        return end
    }

    /// Scala `def f = expr`, Kotlin `fun f() = expr` and Scala 3 indented bodies
    /// have no braces. Such a body runs until a later line, outside brackets, is
    /// indented no deeper than the definition. Nil means a brace body follows:
    /// brace matching applies.
    func expressionEnd(start: Int) -> Int? {
        let base = Self.indent(codeLines[start])
        var depth = 0, last = start
        for i in start..<min(codeLines.count, start + Self.headerLimit) {
            if trimmed(i).isEmpty { continue }
            // A dedented line outside brackets before any `=`/`{`: abstract.
            if i > start && depth <= 0 && Self.indent(codeLines[i]) <= base { return last + 1 }
            last = i
            let bytes = Array(codeLines[i].utf8)
            for (j, c) in bytes.enumerated() {
                if c == 40 || c == 91 { depth += 1 } else if c == 41 || c == 93 { depth -= 1 }
                guard depth == 0 else { continue }
                if c == 123 { return nil }
                guard c == 61 else { continue }
                let previous = j > 0 ? bytes[j - 1] : 0, next = j + 1 < bytes.count ? bytes[j + 1] : 0
                if next == 62 || next == 61 || [33, 60, 62, 61].contains(previous) { continue }
                if bytes[(j + 1)...].first(where: { $0 != 32 && $0 != 9 }) == 123 { return nil }
                var end = i + 1, open = 0
                for k in start..<codeLines.count {
                    let blank = trimmed(k).isEmpty
                    if k > i && !blank && open <= 0 && k + 1 > end && Self.indent(codeLines[k]) <= base { break }
                    if !blank { end = max(end, k + 1, literalEnds[k + 1] ?? 0) }
                    for b in codeLines[k].utf8 {
                        if b == 40 || b == 91 || b == 123 { open += 1 } else if b == 41 || b == 93 || b == 125 { open -= 1 }
                    }
                }
                return end
            }
        }
        return nil
    }

    /// End of a Python body: the lines indented deeper than its header. The
    /// parameter list can close at the declaration's indentation, and brackets
    /// and multi-line strings inside the body may reach further left.
    func indentationBlockEnd(start: Int) -> Int {
        let base = Self.indent(codeLines[start])
        var depth = 0, inSignature = true, end = start + 1, literalEnd = 0
        for i in start..<codeLines.count {
            let line = codeLines[i]
            if !trimmed(i).isEmpty {
                // The closing line of a multi-line string is not indented code.
                let continues = i + 1 <= literalEnd
                if i > start && !inSignature && depth <= 0 && !continues && Self.indent(line) <= base { break }
                end = max(i + 1, end, literalEnds[i + 1] ?? 0)
                for c in line.utf8 {
                    if c == 40 || c == 91 || c == 123 { depth += 1 }
                    if c == 41 || c == 93 || c == 125 { depth -= 1 }
                }
                if inSignature && depth <= 0 && line.contains(":") { inSignature = false }
            }
            literalEnd = max(literalEnd, literalEnds[i + 1] ?? 0)
        }
        return inSignature ? codeLines.count : end
    }

    /// End of a Ruby `def`/`class`/`module`: the first `end` indented no
    /// deeper than it. `rescue`, `ensure`, a closing `)` and heredoc text at
    /// the same indentation are still inside.
    func rubyBlockEnd(start: Int) -> Int {
        let header = trimmed(start)
        if header.hasSuffix(" end") || header.hasSuffix(";end") { return start + 1 } // `class Missing < Error; end`
        if Self.rubyEndlessMethod.firstCaptured(in: header) != nil { return expressionEnd(start: start) ?? start + 1 }
        let base = Self.indent(codeLines[start])
        var literalEnd = literalEnds[start + 1] ?? 0
        for i in (start + 1)..<max(codeLines.count, start + 1) {
            let line = trimmed(i)
            if i + 1 > literalEnd && Self.indent(codeLines[i]) <= base
                && (line == "end" || ["end ", "end.", "end)", "end,", "end;"].contains(where: line.hasPrefix)) { return i + 1 }
            literalEnd = max(literalEnd, literalEnds[i + 1] ?? 0)
        }
        return codeLines.count
    }

    /// `def total = items.sum` and `def total(x) = x + 1` have no `end`.
    private static let rubyEndlessMethod = CompiledRegex(#"\bdef\s+([A-Za-z_][A-Za-z0-9_.]*[?!]?)\s*(?:\(.*\)\s*=|\s=)\s*[^=~>\s]"#)

    /// An Objective-C `@interface`, `@implementation` or `@protocol` runs to
    /// its `@end`; `@protocol Loading;` only announces one.
    func objectiveCTypeEnd(start: Int) -> Int {
        if trimmed(start).hasSuffix(";") { return start + 1 }
        for i in (start + 1)..<max(codeLines.count, start + 1) where trimmed(i).hasPrefix("@end") { return i + 1 }
        return codeLines.count
    }

    /// The end of the body that follows a parameter list, given the position of
    /// its `(` (or of the `<` of its type parameters). Nil for a call, a
    /// prototype or anything else that is not a definition.
    func definitionEnd(line start: Int, column: Int) -> Int? {
        let scripted = language == .typescript || language == .javascript
        var parentheses = 0, brackets = 0, angles = 0, typeBraces = 0
        var closed = false, colon = false, arrow = false
        var previous: UInt8 = 0
        for i in start..<min(codeLines.count, start + Self.headerLimit) {
            let bytes = Array(codeLines[i].utf8)
            guard let first = bytes.firstIndex(where: { $0 != 32 && $0 != 9 }) else { continue }
            if !scripted && i > start && bytes[first] == 35 { continue } // `#ifdef` between the header and its body
            if i > start && closed && parentheses == 0 && brackets == 0 && angles == 0 && typeBraces == 0 {
                let next = trimmed(i)
                let joins = [44, 58, 124, 38].contains(previous) || (arrow && previous == 62)
                if scripted {
                    if !colon || !(joins || ["{", "|", "&"].contains(where: next.hasPrefix)) { return nil }
                } else if !(joins || ["{", ":", ",", "->", "&", "const", "noexcept", "override", "final", "throw", "try", "requires", "__", "[["].contains(where: next.hasPrefix)) {
                    return language == .cpp ? nil : oldStyleEnd(line: start, column: column, declarations: i)
                }
            }
            for j in (i == start ? column : first)..<bytes.count {
                let c = bytes[j]
                if c == 32 || c == 9 { continue }
                defer { previous = c }
                if typeBraces > 0 {
                    if c == 123 { typeBraces += 1 }
                    if c == 125 { typeBraces -= 1 }
                    continue
                }
                let nested = parentheses > 0 || brackets > 0
                switch c {
                case 40:
                    parentheses += 1
                    if scripted && !nested && closed && !colon { return nil } // `call(a)(b)`
                case 41:
                    parentheses -= 1
                    if parentheses < 0 { return nil }
                    if parentheses == 0 && brackets == 0 && angles == 0 { closed = true }
                case 91: brackets += 1
                case 93: brackets -= 1; if brackets < 0 { return nil }
                case _ where nested: break
                case 60: angles += 1
                case 62:
                    arrow = previous == 61 || previous == 45
                    if !arrow { if angles == 0 { return nil }; angles -= 1 }
                case 123:
                    if !closed && angles == 0 { return nil }
                    if opensTypeBrace(line: i, column: j, previous: previous, inGenerics: angles > 0,
                                      afterColon: colon, afterParameters: true, goFunction: false)
                        || (scripted && arrow && previous == 62) { typeBraces = 1; continue }
                    return braceEnds[lineOffsets[i] + j] ?? codeLines.count
                case 125, 59: return nil
                case _ where angles > 0: break
                case 58: colon = colon || !(previous == 58 || (j + 1 < bytes.count && bytes[j + 1] == 58))
                case 44: if !colon || scripted { return nil }
                case 61: // only the `=>` of a function type
                    if !scripted || j + 1 >= bytes.count || bytes[j + 1] != 62 { return nil }
                case 46: if !colon { return nil }
                case 38: if scripted && !colon { return nil }
                case 42, 45, 124: if scripted && !colon { return nil }
                case _ where Masker.isWord(c) || c == 36:
                    if scripted && closed && !colon { return nil }
                default: return nil
                }
            }
        }
        return nil
    }

    /// K&R C: `int main(argc, argv)` / `int argc;` / `char **argv;` / `{`.
    private func oldStyleEnd(line start: Int, column: Int, declarations: Int) -> Int? {
        let names = codeLines[start].utf8.dropFirst(column + 1).prefix { $0 != 41 }
        guard names.contains(where: { $0 != 32 }), names.allSatisfy({ Masker.isWord($0) || $0 == 44 || $0 == 32 }) else { return nil }
        for i in declarations..<min(codeLines.count, start + Self.headerLimit) {
            let line = trimmed(i)
            if line.isEmpty { continue }
            if line.hasPrefix("{") { return braceEnds[lineOffsets[i] + Self.indent(codeLines[i])] ?? codeLines.count }
            guard line.hasSuffix(";") || line.hasSuffix(",") else { return nil }
        }
        return nil
    }

    static func identifiers(_ text: String) -> Set<String> {
        let bytes = Array(text.utf8)
        var result = Set<String>(), start: Int?
        for i in 0...bytes.count {
            let c = i < bytes.count ? bytes[i] : 0
            let part = (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) || c == 95 || c == 36
            if part { if start == nil { start = i } }
            else if let from = start {
                result.insert(String(decoding: bytes[from..<i], as: UTF8.self)); start = nil
            }
        }
        return result
    }

    struct References {
        var bare = Set<String>()
        var members: [String: Set<String>] = [:]
    }

    /// A property named `get` is not a call to a module-level `get` function.
    /// Keep receiver roots separately so the slicer can resolve self members
    /// without following unrelated objects' same-named methods.
    static func references(_ text: String) -> References {
        let bytes = Array(text.utf8)
        var result = References(), i = 0
        var previousName = "", previousEnd = 0
        while i < bytes.count {
            let c = bytes[i]
            guard (65...90).contains(c) || (97...122).contains(c) || c == 95 || c == 36 else { i += 1; continue }
            let start = i
            i += 1
            while i < bytes.count {
                let c = bytes[i]
                guard (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) || c == 95 || c == 36 else { break }
                i += 1
            }
            let name = String(decoding: bytes[start..<i], as: UTF8.self)
            let between = bytes[previousEnd..<start].filter { $0 != 32 && $0 != 9 && $0 != 10 && $0 != 13 }
            if between == [46] || between == [63, 46] || between == [33, 46] {
                result.members[previousName, default: []].insert(name)
            } else {
                // Spread and range operands are bare references (...args,
                // 0...upper). Unknown selectors such as make().value are not.
                if between.last != 46 || between.suffix(2).elementsEqual([46, 46]) {
                    result.bare.insert(name)
                }
            }
            previousName = name; previousEnd = i
        }
        return result
    }

    func literalEnd(startLine: Int) -> Int { literalEnds[startLine] ?? startLine }

    /// Inclusive, 1-based range of a variable initializer or expression-bodied
    /// arrow. Delimiters can span lines; an incomplete declaration keeps the
    /// remainder instead of inventing an early end.
    func declarationEnd(start: Int) -> Int {
        var depth = 0
        var literalEnd = 0
        var nextLine = start
        var nextContinuesDeclaration = false, nextDeclares = false
        let commaContinues = commaContinuesDeclaration(start: start)
        for i in start..<codeLines.count {
            literalEnd = max(literalEnd, literalEnds[i + 1] ?? 0)
            let line = codeLines[i]
            for c in line.utf8 {
                if c == 40 || c == 91 || c == 123 { depth += 1 }
                if c == 41 || c == 93 || c == 125 { depth -= 1 }
                if c == 59 && depth <= 0 { return i + 1 }
            }
            guard depth <= 0 && i + 1 >= literalEnd else { continue }
            let tail = trimmed(i)
            if tail.isEmpty && literalEnd != i + 1 { continue } // a blank line inside it
            if nextLine <= i {
                nextLine = nextContent(after: i) ?? codeLines.count
                let next = nextLine < codeLines.count ? trimmed(nextLine) : ""
                nextContinuesDeclaration = startsContinuation(next)
                nextDeclares = startsDeclaration(next)
            }
            if nextContinuesDeclaration || endsUnfinished(tail, commaContinues: commaContinues && !nextDeclares) { continue }
            return i + 1
        }
        return codeLines.count
    }

    /// `const a = 1,` declares more on the next line. `Ready = 1,` in an enum
    /// and `save: () => {},` in an object are complete: reading on to the end
    /// of the container for each of them took quadratic time.
    private func commaContinuesDeclaration(start: Int) -> Bool {
        switch language {
        case .python: return false
        case .javascript, .typescript:
            let words = trimmed(start).split(separator: " ", maxSplits: 4).prefix(4)
            return words.contains { ["const", "let", "var", "import", "export"].contains($0) }
        default: return true
        }
    }

    /// The line cannot end a declaration: an operator still needs its operand.
    private func endsUnfinished(_ tail: String, commaContinues: Bool) -> Bool {
        if tail.hasSuffix("\\") { return true }
        if language == .python { return false } // only brackets and `\` join lines
        if tail.hasSuffix(",") { return commaContinues }
        if tail.hasSuffix("=") || tail.hasSuffix("=>") || tail.hasSuffix(".") || tail.hasSuffix(":") { return true }
        if tail.hasSuffix("+") { return !tail.hasSuffix("++") }
        // `total?` is a Swift/C# optional type, `total ?` a condition.
        if tail.hasSuffix("?") && (language == .javascript || language == .typescript) { return true }
        return ["?", "&&", "||", "??", "-", "*", "/", "%", "&", "|", "^", "==", "!=", "===", "!==", "->"].contains { tail.hasSuffix(" " + $0) }
    }

    /// The line cannot start a statement: it continues the previous one.
    private func startsContinuation(_ next: String) -> Bool {
        if language == .python { return false }
        if next.hasPrefix("=>") { return true }
        switch language {
        case .javascript, .typescript:
            if ["|", "&", ".", "?", ":"].contains(where: next.hasPrefix) { return true }
            if ["extends ", "instanceof ", "in ", "as ", "satisfies "].contains(where: next.hasPrefix) { return true }
        case .swift, .csharp, .kotlin:
            if ["||", "&&", "??", "?."].contains(where: next.hasPrefix) || (next.hasPrefix(".") && !next.hasPrefix("..")) { return true }
            if ["? ", ": ", "| ", "& ", "as ", "as? ", "as! ", "is "].contains(where: next.hasPrefix) { return true }
        default: return false
        }
        return ["= ", "+ ", "- ", "* ", "/ ", "% ", "== ", "!= ", "=== ", "!== ", "< ", "> ", "<= ", ">= "].contains(where: next.hasPrefix)
    }

    /// How one language writes comments and literals. Everything that differs
    /// between languages while masking is a column of this table.
    private struct LexicalRules {
        /// `'`: a string, one character (`'a'`, else an ordinary byte such as
        /// a Rust lifetime, a Scala symbol or prose after `#error`), or neither.
        enum Apostrophe { case string, character, ordinary }
        /// `` ` ``: a quoted name, a Go raw string, or a string with escapes.
        enum Backtick { case name, raw, string }

        var slashComments = true
        var nestedComments = false
        var hashComments = false
        var apostrophe = Apostrophe.character
        var backtick = Backtick.name
        /// Quotes whose tripled form is a multi-line literal.
        var triples: [UInt8] = []
        var rawTriples = false
        /// `"…"` may contain line breaks. Elsewhere an unclosed quote ends
        /// with its line, so one stray quote cannot hide the rest of a file.
        var multilineQuotes = false
        /// `${…}` or `#{…}`, and the quotes that interpolate it.
        var interpolation: (mark: UInt8, quotes: [UInt8])?
        /// `#error`, `#pragma mark`, `#region` lines hold prose, not code.
        var directives = false

        init(_ language: Language) {
            switch language {
            case .swift:
                nestedComments = true; apostrophe = .ordinary; triples = [34]
            case .python:
                slashComments = false; hashComments = true; apostrophe = .string; triples = [34, 39]
            case .javascript, .typescript, .vue, .svelte:
                apostrophe = .string; backtick = .string; interpolation = (36, [96])
            case .go: backtick = .raw
            case .rust: nestedComments = true; multilineQuotes = true
            case .java: triples = [34]
            case .kotlin:
                nestedComments = true; triples = [34]; rawTriples = true; interpolation = (36, [34])
            case .scala: nestedComments = true; triples = [34]; rawTriples = true
            case .dart:
                nestedComments = true; apostrophe = .string; triples = [34, 39]; interpolation = (36, [34, 39])
            case .csharp: triples = [34]; rawTriples = true; directives = true
            case .c, .cpp, .objectiveC: directives = true
            case .ruby:
                slashComments = false; hashComments = true; apostrophe = .string; backtick = .string
                multilineQuotes = true; interpolation = (35, [34, 96])
            case .php:
                hashComments = true; apostrophe = .string; backtick = .string; multilineQuotes = true
            case .unknown: break
            }
        }
    }

    private struct Masker {
        let bytes: [UInt8]
        let language: Language
        let rules: LexicalRules
        var masked: [UInt8]
        var i = 0, line = 1
        var literalLines = Set<Int>()
        var literalEnds: [Int: Int] = [:]
        var braceEnds: [Int: Int] = [:]
        var openBraces: [Int] = []
        var lineOffsets = [0]
        var lastLiteralLine = 0
        var interpolationDepth = 0
        var uncertain = false
        /// Heredocs opened on the current line; their bodies start on the next.
        var heredocs: [(id: [UInt8], line: Int, interpolates: Bool)] = []
        var missingHeredocs = Set<[UInt8]>()
        /// Offset of the last `</name` of each name, found on first use.
        var closingTags: [String: Int]?
        private let scripted: Bool

        init(bytes: [UInt8], language: Language) {
            self.bytes = bytes; self.masked = bytes; self.language = language
            rules = LexicalRules(language)
            scripted = language == .javascript || language == .typescript
        }

        func byte(_ index: Int) -> UInt8 { index >= 0 && index < bytes.count ? bytes[index] : 0 }
        func at(_ offset: Int = 0) -> UInt8 { byte(i + offset) }
        static func isWord(_ c: UInt8) -> Bool {
            (97...122).contains(c) || (65...90).contains(c) || (48...57).contains(c) || c == 95 || c >= 128
        }
        static func isLetter(_ c: UInt8) -> Bool { (97...122).contains(c) || (65...90).contains(c) || c == 95 }
        static func isSpace(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 }
        func hasBytes(_ text: StaticString, at index: Int) -> Bool {
            guard index >= 0, index + text.utf8CodeUnitCount <= bytes.count else { return false }
            for k in 0..<text.utf8CodeUnitCount where bytes[index + k] != text.utf8Start[k] { return false }
            return true
        }

        mutating func hide(_ count: Int = 1, literal: Bool = false) {
            for _ in 0..<count where i < bytes.count {
                if literal && line != lastLiteralLine { literalLines.insert(line); lastLiteralLine = line }
                if bytes[i] == 10 { line += 1; lineOffsets.append(i + 1) } else { masked[i] = 32 }
                i += 1
            }
        }
        mutating func advance(_ count: Int = 1) {
            for _ in 0..<count where i < bytes.count {
                if bytes[i] == 10 { line += 1; lineOffsets.append(i + 1) }
                i += 1
            }
        }
        mutating func hideLine() { while i < bytes.count && at() != 10 { hide() } }
        mutating func hideRest() { while i < bytes.count { hide() } }
        /// A literal that continues past its line also extends declarations.
        mutating func literalEnded(from firstLine: Int) { literalEnds[firstLine] = max(literalEnds[firstLine] ?? 0, line) }

        mutating func file() {
            // `#!/usr/bin/env node` is no regex; Rust's `#![attribute]` is code.
            if at() == 35 && at(1) == 33 && at(2) != 91 { hideLine() }
            if language == .php && bytes.indices.contains(where: { bytes[$0] == 60 && opensPHP(at: $0) }) { markup() }
            code()
        }

        /// `visible`: the terminator is a real brace of the code (JSX `{…}`),
        /// not the end of an interpolation inside a hidden literal.
        mutating func code(until terminator: UInt8? = nil, visible: Bool = false, formatted: Bool = false) {
            if terminator != nil {
                guard interpolationDepth < 32 else { uncertain = true; hideRest(); return }
                interpolationDepth += 1
            }
            defer { if terminator != nil { interpolationDepth -= 1 } }
            var nesting = 0, brackets = 0
            while i < bytes.count {
                let c = at(), n = at(1)
                if let terminator, c == terminator {
                    if nesting == 0 {
                        guard visible else { hide(); return }
                        if let open = openBraces.popLast() { braceEnds[open] = line }
                        advance(); return
                    }
                    nesting -= 1
                } else if (terminator == 41 && c == 40) || (terminator == 125 && c == 123) { nesting += 1 }
                switch c {
                case 10 where !heredocs.isEmpty: advance(); heredocBodies()
                case 47 where rules.slashComments && n == 47: lineComment()
                case 47 where rules.slashComments && n == 42: blockComment()
                case 47 where startsRegex(): regex()
                case 35: hash()
                case 34: string(34)
                case 39: apostrophe()
                case 96:
                    if rules.backtick == .name { string(96, escapes: false) }
                    else { string(96, escapes: rules.backtick == .string, multiline: true) }
                case 60 where scripted && startsElement(): element()
                case 60 where n == 60 && (language == .ruby || language == .php) && heredoc(): break
                case 63 where language == .php && n == 62: advance(2); markup()
                case 63 where language == .ruby && [34, 35, 39, 47, 96].contains(n) && !Self.isWord(at(2)) && !Self.isWord(byte(i - 1)):
                    hide(2, literal: true); masked[i - 1] = 48 // the character `?'`
                case 36 where language == .ruby && [34, 39, 47, 96].contains(n): advance(2) // the globals `$'`, `$"`, `$/`
                case 37 where language == .ruby && percentLiteral(): break
                case 61 where language == .ruby && byte(i - 1) == 10 && hasBytes("=begin", at: i):
                    while i < bytes.count && !(byte(i - 1) == 10 && hasBytes("=end", at: i)) { hide() }
                    hideLine()
                case 95 where language == .ruby && byte(i - 1) == 10 && hasBytes("__END__\n", at: i): hideRest()
                case 58 where formatted && nesting == 0 && brackets == 0:
                    // `{value:#x}`: a format specification, up to its `}`.
                    while i < bytes.count && at() != 125 && at() != 10 {
                        if at() == 123 { hide(literal: true); code(until: 125, formatted: true) } else { hide(literal: true) }
                    }
                    if at() == 125 { hide() }
                    return
                default:
                    if c == 40 || c == 91 { brackets += 1 }
                    if c == 41 || c == 93 { brackets -= 1 }
                    if c == 123 { openBraces.append(i) }
                    if c == 125, let open = openBraces.popLast() { braceEnds[open] = line }
                    advance()
                }
            }
            if terminator != nil { uncertain = true }
        }

        // MARK: Comments and directives

        mutating func lineComment() {
            while i < bytes.count && at() != 10 {
                if language == .php && at() == 63 && at(1) == 62 { return } // `?>` leaves PHP even here
                hide()
            }
        }

        mutating func blockComment() {
            hide(2); var depth = 1
            while i < bytes.count && depth > 0 {
                // Only some languages nest: `/* serves /api/* */` ends here elsewhere.
                if rules.nestedComments && at() == 47 && at(1) == 42 { depth += 1; hide(2) }
                else if at() == 42 && at(1) == 47 { depth -= 1; hide(2) }
                else { hide() }
            }
            if depth > 0 { uncertain = true }
        }

        mutating func hash() {
            if rules.hashComments {
                if language == .php && at(1) == 91 { advance() } else { lineComment() } // `#[Attribute]`
                return
            }
            if rules.directives && opensLine(), directiveIsProse() {
                while i < bytes.count && at() != 10 { hide(at() == 92 && at(1) == 10 ? 2 : 1) }
                return
            }
            var hashes = 0
            while at(hashes) == 35 { hashes += 1 }
            if language == .swift && at(hashes) == 34 {
                hide(hashes, literal: true); string(34, hashes: hashes)
            } else if language == .swift && at(hashes) == 47 {
                extendedRegex(hashes: hashes)
            } else if language == .rust && at(hashes) == 34 && ["r", "br", "cr"].contains(prefix()) {
                hide(hashes, literal: true); string(34, hashes: hashes, escapes: false)
            } else { advance() }
        }

        func opensLine() -> Bool {
            var p = i - 1
            while p >= 0 && (bytes[p] == 32 || bytes[p] == 9) { p -= 1 }
            return p < 0 || bytes[p] == 10
        }

        func directiveIsProse() -> Bool {
            var start = i + 1
            while byte(start) == 32 || byte(start) == 9 { start += 1 }
            var end = start
            while Self.isLetter(byte(end)) { end += 1 }
            return ["error", "warning", "pragma", "region", "endregion"].contains(String(decoding: bytes[start..<end], as: UTF8.self))
        }

        // MARK: Operand position

        /// Index of the previous byte that is still code, skipping space.
        func previousCode(sameLine: Bool = false) -> Int {
            var p = i - 1
            while p >= 0 && Self.isSpace(masked[p]) {
                if sameLine && masked[p] == 10 { return -1 }
                p -= 1
            }
            return p
        }

        /// Whether an operand may start here, so `/` opens a regex rather than
        /// dividing and `<` opens an element rather than comparing.
        func expectsOperand() -> Bool {
            // A Ruby statement ends with its line; other languages read on.
            let p = previousCode(sameLine: language == .ruby)
            if p < 0 { return true }
            let c = masked[p]
            if c == 33 {
                // `!/re/` negates; `x! / 2` asserts non-null and divides.
                let before = byte(p - 1)
                return !(Self.isWord(before) || before == 36 || before == 41 || before == 93)
            }
            if [UInt8(61), 40, 91, 123, 58, 44, 59, 38, 124].contains(c) { return true }
            if c == 63 { return language != .ruby || p + 1 < i }
            if c == 62 { return byte(p - 1) == 61 } // arrow expression
            if language == .ruby && (c == 126 || c == 43) { return true }
            // `return /.../` is common; division after an identifier is not.
            var start = p + 1
            while start > 0 && p - start < 7 && Self.isLetter(masked[start - 1]) { start -= 1 }
            guard start <= p, !Self.isWord(byte(start - 1)) else { return false }
            let word = String(decoding: masked[start...p], as: UTF8.self)
            if language == .ruby { return ["if", "unless", "when", "and", "or", "not", "return", "while", "until", "then", "puts", "in"].contains(word) }
            return word == "return"
        }

        // MARK: Regular expressions

        func startsRegex() -> Bool {
            switch language {
            case .javascript, .typescript: return expectsOperand()
            case .swift:
                // `/…/` closes on its line and never starts with a space.
                return !Self.isSpace(at(1)) && at(1) != 41 && expectsOperand() && closesOnLine()
            case .ruby:
                if expectsOperand() { return true }
                // `text.split /,/`: a space before the slash and none after.
                return (byte(i - 1) == 32) && !Self.isSpace(at(1)) && at(1) != 61 && closesOnLine()
            default: return false
            }
        }

        func closesOnLine() -> Bool {
            var p = i + 1
            while p < bytes.count && bytes[p] != 10 {
                if bytes[p] == 92 { p += 2; continue }
                if bytes[p] == 47 { return true }
                p += 1
            }
            return false
        }

        mutating func regex() {
            let start = i, firstLine = line
            defer { literalEnded(from: firstLine) }
            hide(literal: true); masked[start] = 48; var bracket = false
            while i < bytes.count {
                if at() == 92 { hide(2, literal: true); continue }
                if scripted {
                    if at() == 91 { bracket = true }
                    if at() == 93 { bracket = false }
                }
                if at() == 47 && !bracket { hide(literal: true); return }
                if at() == 10 && language != .ruby { uncertain = true; return }
                if language == .ruby && at() == 35 && at(1) == 123 { hide(2, literal: true); code(until: 125); continue }
                hide(literal: true)
            }
            uncertain = true
        }

        /// Swift `#/…/#`, which may span lines.
        mutating func extendedRegex(hashes: Int) {
            let start = i, firstLine = line
            defer { literalEnded(from: firstLine) }
            hide(hashes + 1, literal: true); masked[start] = 48
            while i < bytes.count {
                if at() == 47 && (1...hashes).allSatisfy({ at($0) == 35 }) { hide(hashes + 1, literal: true); return }
                hide(literal: true)
            }
            uncertain = true
        }

        // MARK: Strings

        /// The letters attached to a quote: Python `f"`, Rust `br"`, Dart `r'`,
        /// C# `$@"`, C++ `u8R"`. Empty when they end a longer name.
        func prefix() -> String {
            var start = i
            while start > 0 && i - start < 4 && (Self.isWord(bytes[start - 1]) || bytes[start - 1] == 64 || bytes[start - 1] == 36) { start -= 1 }
            return Self.isWord(byte(start - 1)) && start < i ? "" : String(decoding: bytes[start..<i], as: UTF8.self)
        }

        mutating func apostrophe() {
            switch rules.apostrophe {
            case .string: string(39)
            case .ordinary: advance()
            case .character:
                var end = i + 1
                if byte(end) == 92 {
                    end += 2
                    while end < i + 14 && byte(end) != 39 && byte(end) != 10 { end += 1 }
                } else if rules.directives && language != .csharp {
                    // `10'000` separates digits; `'abcd'` is one C constant.
                    if separatesDigits() { advance(); return }
                    while end < i + 9 && byte(end) != 39 && byte(end) != 10 { end += 1 }
                } else {
                    end += 1
                    while byte(end) & 0xC0 == 0x80 { end += 1 } // rest of one UTF-8 scalar
                }
                guard byte(end) == 39 && end > i + 1 && byte(i + 1) != 10 else { advance(); return }
                let start = i, firstLine = line
                hide(end - i + 1, literal: true); masked[start] = 48
                literalEnded(from: firstLine)
            }
        }

        func separatesDigits() -> Bool {
            var start = i
            while start > 0 && i - start < 40 && (Self.isWord(bytes[start - 1]) || bytes[start - 1] == 39 || bytes[start - 1] == 46) { start -= 1 }
            return start < i && (48...57).contains(bytes[start]) && Self.isWord(at(1))
        }

        mutating func string(_ quote: UInt8, hashes: Int = 0, escapes: Bool = true, multiline: Bool = false) {
            let start = i, firstLine = line
            defer { literalEnded(from: firstLine) }
            let prefix = quote == 96 ? "" : self.prefix()
            let python = language == .python && ["f", "fr", "rf"].contains(prefix.lowercased())
            let triple = rules.triples.contains(quote) && at(1) == quote && at(2) == quote
            var width = triple ? 3 : 1
            var escapes = escapes, multiline = multiline || triple || rules.multilineQuotes, doubled = false
            switch language {
            case .csharp:
                if triple { while at(width) == quote { width += 1 } } // `""""` opens and closes with as many
                else if prefix.contains("@") { escapes = false; multiline = true; doubled = true }
            case .cpp where prefix.hasSuffix("R"): cppRawString(); return
            case .rust where ["r", "br", "cr"].contains(prefix): escapes = false
            case .dart where prefix == "r": escapes = false
            default: break
            }
            if triple && rules.rawTriples { escapes = false }
            let interpolation = rules.interpolation.flatMap { $0.quotes.contains(quote) && !(language == .dart && !escapes) ? $0.mark : nil }
            hide(width, literal: true)
            masked[start] = 48 // an opaque value, not an unfinished `name =`
            while i < bytes.count {
                let c = at()
                if c == quote && (0..<width).allSatisfy({ at($0) == quote }) {
                    if doubled && at(1) == quote { hide(2, literal: true); continue }
                    if (0..<hashes).allSatisfy({ at(width + $0) == 35 }) {
                        hide(width + hashes, literal: true)
                        // `"""say "hi""""`: the extra quotes end the text.
                        if triple { while at() == quote { hide(literal: true) } }
                        return
                    }
                }
                if c == 10 && !multiline { uncertain = true; return }
                if c == 92 {
                    var marker = 1
                    while marker <= hashes && at(marker) == 35 { marker += 1 }
                    if marker == hashes + 1 && at(marker) == 40 && language == .swift {
                        hide(marker + 1, literal: true); code(until: 41); continue
                    }
                    // `f"\{name}"` is a backslash and a field.
                    if python && at(1) == 123 { hide(literal: true); continue }
                    if hashes == 0 && escapes { hide(at(1) == 13 && at(2) == 10 ? 3 : 2, literal: true); continue }
                }
                if let interpolation, c == interpolation && at(1) == 123 {
                    hide(2, literal: true); code(until: 125); continue
                }
                if python && c == 123 {
                    if at(1) == 123 { hide(2, literal: true) }
                    else { hide(literal: true); code(until: 125, formatted: true) }
                    continue
                }
                hide(literal: true)
            }
            uncertain = true
        }

        /// C++ `R"tag(…)tag"`.
        mutating func cppRawString() {
            let start = i
            hide(literal: true); masked[start] = 48
            var tag: [UInt8] = [41]
            while i < bytes.count && at() != 40 && at() != 10 && tag.count < 18 { tag.append(at()); hide(literal: true) }
            tag.append(34)
            while i < bytes.count {
                if at() == 41 && tag.indices.allSatisfy({ at($0) == tag[$0] }) { hide(tag.count, literal: true); return }
                hide(literal: true)
            }
            uncertain = true
        }

        /// Ruby `%q(…)`, `%w[…]`, `%r{…}` and the bare `%(…)`.
        mutating func percentLiteral() -> Bool {
            var open = 1
            if "qQwWiIrxs".utf8.contains(at(1)) { open = 2 }
            let opener = at(open)
            let closers: [UInt8: UInt8] = [40: 41, 91: 93, 123: 125, 60: 62, 124: 124, 33: 33, 47: 47]
            // `a % (b)` and `a %w` divide; a literal follows a space or operator.
            guard let closer = closers[opener], open == 2 ? !Self.isWord(byte(i - 1)) : expectsOperand() else { return false }
            let interpolates = open == 1 || "QWIrx".utf8.contains(at(1))
            let start = i, firstLine = line
            defer { literalEnded(from: firstLine) }
            hide(open + 1, literal: true); masked[start] = 48
            var depth = 1
            while i < bytes.count {
                if at() == 92 { hide(2, literal: true); continue }
                if interpolates && at() == 35 && at(1) == 123 { hide(2, literal: true); code(until: 125); continue }
                if at() == closer { depth -= 1 } else if at() == opener { depth += 1 }
                hide(literal: true)
                if depth == 0 { return true }
            }
            uncertain = true
            return true
        }

        /// Ruby `<<~SQL` / PHP `<<<HTML`. Opens only when the terminator line
        /// exists, so `list << ITEM` stays an operator.
        mutating func heredoc() -> Bool {
            var p = i + 2, dashed = false
            if language == .php {
                guard byte(p) == 60 else { return false }
                p += 1
                while byte(p) == 32 { p += 1 }
            } else if byte(p) == 126 || byte(p) == 45 { p += 1; dashed = true }
            let quote = [34, 39, 96].contains(byte(p)) ? byte(p) : 0
            if quote != 0 { p += 1 }
            let start = p
            while Self.isWord(byte(p)) { p += 1 }
            guard p > start, !(48...57).contains(bytes[start]), quote == 0 || byte(p) == quote else { return false }
            if language == .ruby && !dashed && quote == 0 && !((65...90).contains(bytes[start]) && !Self.isWord(byte(i - 1))) { return false }
            let id = Array(bytes[start..<p])
            guard !missingHeredocs.contains(id) else { return false }
            var next = p, found = false
            while !found, let newline = bytes[next...].firstIndex(of: 10) {
                next = newline + 1
                found = heredocEnd(id, at: next) != nil
            }
            guard found else { missingHeredocs.insert(id); return false }
            heredocs.append((id, line, quote != 39))
            let opener = i
            hide(p + (quote == 0 ? 0 : 1) - i, literal: true); masked[opener] = 48
            return true
        }

        /// Offset after the terminator when the line starting at `index` holds it.
        func heredocEnd(_ id: [UInt8], at index: Int) -> Int? {
            var p = index
            while byte(p) == 32 || byte(p) == 9 { p += 1 }
            for c in id { guard byte(p) == c else { return nil }; p += 1 }
            return Self.isWord(byte(p)) ? nil : p
        }

        mutating func heredocBodies() {
            let opened = heredocs
            heredocs = []
            for heredoc in opened {
                while i < bytes.count {
                    if byte(i - 1) == 10, let end = heredocEnd(heredoc.id, at: i) { hide(end - i, literal: true); break }
                    if language == .ruby && heredoc.interpolates && at() == 92 { hide(2, literal: true); continue }
                    if language == .ruby && heredoc.interpolates && at() == 35 && at(1) == 123 {
                        hide(2, literal: true); code(until: 125); continue
                    }
                    hide(literal: true)
                }
                literalEnded(from: heredoc.line)
                if opened.count > 1 && at() == 10 { hide() }
            }
        }

        // MARK: Markup

        func opensPHP(at index: Int) -> Bool {
            hasBytes("<?php", at: index) || hasBytes("<?=", at: index) || (hasBytes("<?", at: index) && Self.isSpace(byte(index + 2)))
        }

        /// The HTML of a PHP file, up to the next `<?php` or `<?=`.
        mutating func markup() {
            while i < bytes.count {
                if at() == 60 && opensPHP(at: i) { advance(hasBytes("<?php", at: i) ? 5 : hasBytes("<?=", at: i) ? 3 : 2); return }
                if Self.isSpace(at()) { advance() } else { hide(literal: true) }
            }
        }

        static func isTagName(_ c: UInt8) -> Bool { isWord(c) || c == 36 || c == 46 || c == 45 || c == 58 }

        /// `<Name …>` or `<>` in a script opens an element only where an operand
        /// may start and the file closes it: `<T>(x: T)` and `<Foo>value` do not.
        mutating func startsElement() -> Bool {
            guard at(1) == 62 || Self.isLetter(at(1)) || at(1) == 36, expectsOperand() else { return false }
            var end = i + 1
            while Self.isTagName(byte(end)) { end += 1 }
            if closingTags == nil {
                var found: [String: Int] = [:]
                for p in bytes.indices where bytes[p] == 60 && byte(p + 1) == 47 {
                    var q = p + 2
                    while Self.isTagName(byte(q)) { q += 1 }
                    found[String(decoding: bytes[(p + 2)..<q], as: UTF8.self)] = p
                }
                closingTags = found
            }
            if let close = closingTags?[String(decoding: bytes[(i + 1)..<end], as: UTF8.self)], close > i { return true }
            return selfCloses(from: end)
        }

        /// `name`, `name="…"`, `name={…}` and `{...rest}` up to `/>`.
        func selfCloses(from index: Int) -> Bool {
            var p = index, braces = 0
            while p < bytes.count {
                let c = bytes[p]
                if braces > 0 {
                    if c == 123 { braces += 1 }
                    if c == 125 { braces -= 1 }
                } else if c == 34 || c == 39 {
                    guard let close = bytes[(p + 1)...].firstIndex(of: c) else { return false }
                    p = close
                } else if c == 123 { braces = 1 }
                else if c == 47 { return byte(p + 1) == 62 }
                else if !(Self.isSpace(c) || Self.isTagName(c) || c == 61) { return false }
                p += 1
            }
            return false
        }

        /// Tags and `{…}` stay code; the text between them is literal, so an
        /// apostrophe or `//` in it opens nothing.
        mutating func element() {
            let firstLine = line
            defer { literalEnded(from: firstLine) }
            var depth = 0
            repeat {
                if at() == 60 && at(1) == 47 {
                    while i < bytes.count && at() != 62 { advance() }
                    advance(); depth -= 1
                } else if at() == 60 {
                    if tag() { depth += 1 }
                } else if at() == 123 { bracedCode() }
                else if Self.isSpace(at()) { advance() }
                else { hide(literal: true) }
            } while depth > 0 && i < bytes.count
            if depth > 0 { uncertain = true }
        }

        mutating func bracedCode() {
            openBraces.append(i); advance(); code(until: 125, visible: true)
        }

        /// Reads one opening tag. True when a closing tag must follow.
        mutating func tag() -> Bool {
            var angles = 0
            advance()
            while i < bytes.count {
                switch at() {
                case 47 where at(1) == 62: advance(2); return false
                case 47 where at(1) == 47: lineComment()
                case 47 where at(1) == 42: blockComment()
                case 62:
                    advance()
                    if angles == 0 { return true }
                    angles -= 1
                case 60: angles += 1; advance() // `<Select<Option> …>`
                case 123: bracedCode()
                case 34, 39: // attribute text has no escapes and may span lines
                    let quote = at(), start = i, firstLine = line
                    hide(literal: true); masked[start] = 48
                    while i < bytes.count && at() != quote { hide(literal: true) }
                    hide(literal: true)
                    literalEnded(from: firstLine)
                default: advance()
                }
            }
            return false
        }
    }
}
