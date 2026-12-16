import Foundation

/// A local symbol extractor using cached declaration patterns and a shared
/// lexical view for comments, literals and source ranges. It does not perform
/// type checking or provide the guarantees of a full language parser.
public struct HeuristicParser: LanguageParser {
    static let cacheRevision = "lexical-declarations-8"

    public init() {}

    public func supports(_ language: Language) -> Bool {
        switch language {
        case .swift, .python, .javascript, .typescript, .go, .rust, .java, .kotlin,
             .c, .cpp, .ruby, .objectiveC, .csharp, .php, .dart, .scala, .vue, .svelte:
            return true
        case .unknown:
            return false
        }
    }

    public func parse(source: String, language: Language) -> ParsedFile {
        guard supports(language) else { return .empty }
        return parse(lexicon: SourceLexicon(source: source, language: language), language: language)
    }

    func parse(lexicon: SourceLexicon, language: Language) -> ParsedFile {
        // Vue/Svelte: the lexicon already blanked everything but `<script>`.
        let language = language.scriptHost
        let rules = Self.rules(for: language)
        guard !rules.isEmpty else { return .empty }

        // Work on a line array so we can look ahead to compute block ends.
        let lines = lexicon.codeLines
        var symbols: [Symbol] = []
        var imports: [ImportEdge] = []
        var goImportBlock = false

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let lineNumber = index + 1

            // Go groups imports in `import ( … )`; each spec is its own line.
            if language == .go && (goImportBlock || trimmed.hasPrefix("import (") || trimmed.hasPrefix("import(")) {
                let opened = !goImportBlock
                goImportBlock = !trimmed.hasSuffix(")")
                let spec = opened ? String(lexicon.lines[index].drop { $0 != "(" }.dropFirst()) : lexicon.lines[index]
                if let module = Self.goImportSpec.firstCaptured(in: spec) { imports.append(ImportEdge(module: module, line: lineNumber)) }
                continue
            }

            if language == .javascript || language == .typescript,
               let name = Self.boundValuePattern.firstCaptured(in: line) {
                let end = lexicon.declarationEnd(start: index)
                let declaration = lines[index..<end].joined(separator: "\n")
                if declaration.contains("=>") || declaration.contains("function") {
                    symbols.append(Symbol(name: name, kind: .function, line: lineNumber, endLine: end))
                    continue
                }
                // No `continue`: `const API_PATHS = require("./paths")` still needs its import edge.
                if Self.isModuleConstant(name: name, line: line) {
                    symbols.append(Symbol(name: name, kind: .variable, line: lineNumber, endLine: end))
                }
            }
            // Module-level UPPER_CASE constants (`AI_NUMBERED_MARKERS = re.compile(…)`)
            // are what prompts often name; index them so the name finds its file.
            if language == .python, let name = Self.pythonConstantPattern.firstCaptured(in: line) {
                symbols.append(Symbol(name: name, kind: .variable, line: lineNumber, endLine: lexicon.declarationEnd(start: index)))
                continue
            }
            if language == .swift, Self.mayContainInitializer(line),
               let name = Self.swiftInitializerPattern.firstCaptured(in: line) {
                symbols.append(Symbol(name: name, kind: .method, line: lineNumber, endLine: lexicon.blockEnd(start: index)))
                continue
            }

            for rule in rules {
                let matchLine: String
                if case .importEdge = rule.result { matchLine = lexicon.lines[index] }
                else { matchLine = line }
                guard let name = rule.pattern.firstCaptured(in: matchLine) else { continue }
                switch rule.result {
                case .symbol(let kind):
                    let end: Int
                    if language == .scala, kind == .function, let expressionEnd = Self.scalaExpressionEnd(lines, start: index) {
                        end = expressionEnd
                    } else if language == .python {
                        end = lexicon.indentationBlockEnd(start: index)
                    } else if language == .ruby {
                        end = Self.blockEnd(lines: lines, startIndex: index, language: language)
                    } else if (language == .typescript || language == .javascript) && Self.typeAliasPattern.firstCaptured(in: line) != nil {
                        end = lexicon.declarationEnd(start: index)
                    } else { end = lexicon.blockEnd(start: index) }
                    symbols.append(Symbol(name: name, kind: kind, line: lineNumber, endLine: end))
                case .importEdge:
                    imports.append(ImportEdge(module: name, line: lineNumber))
                }
                break // one declaration per line is enough
            }
        }

        return ParsedFile(symbols: symbols, imports: imports)
    }

    // MARK: - Block range detection

    /// The 1-based (inclusive) end line of the declaration starting at `startIndex`.
    /// Brace-matching for C-family/Swift; indentation for Python.
    static func blockEnd(lines: [String], startIndex: Int, language: Language) -> Int {
        switch language {
        case .python, .ruby:
            // Ruby's `def … end` nests by indentation in practice, so the
            // indentation heuristic reads its blocks about as well as Python's.
            return pythonBlockEnd(lines: lines, startIndex: startIndex)
        default:
            return braceBlockEnd(lines: lines, startIndex: startIndex, language: language)
        }
    }

    private static func braceBlockEnd(lines: [String], startIndex: Int, language: Language) -> Int {
        var depth = 0
        var sawBrace = false
        var quote: Character?
        var escaped = false
        var commentDepth = 0
        let limit = min(lines.count, startIndex + 4000)
        for i in startIndex..<limit {
            let characters = Array(lines[i])
            var offset = 0
            while offset < characters.count {
                let ch = characters[offset]
                let next: Character? = offset + 1 < characters.count ? characters[offset + 1] : nil
                if commentDepth > 0 {
                    if ch == "/", next == "*" { commentDepth += 1; offset += 2; continue }
                    if ch == "*", next == "/" { commentDepth -= 1; offset += 2; continue }
                    offset += 1
                    continue
                }
                if let delimiter = quote {
                    // Nested expressions inside interpolated strings need a
                    // full lexer. Preserve context when this heuristic cannot
                    // establish the boundary confidently.
                    if !escaped, language == .swift, ch == "\\", next == "(" { return lines.count }
                    if delimiter == "`", ch == "$", next == "{" { return lines.count }
                    if escaped { escaped = false }
                    else if ch == "\\" { escaped = true }
                    else if ch == delimiter { quote = nil }
                    offset += 1
                    continue
                }
                if ch == "/", next == "/" { break }
                if ch == "/", next == "*" { commentDepth = 1; offset += 2; continue }
                if language == .rust, ch == "'", let next, next.isLetter || next == "_",
                   offset + 2 >= characters.count || characters[offset + 2] != "'" {
                    offset += 1 // lifetime ('a), not a character literal ('a')
                    continue
                }
                if ch == "\"" || ch == "'" || ch == "`" {
                    quote = ch
                    offset += 1
                    continue
                }
                if ch == "{" { depth += 1; sawBrace = true }
                else if ch == "}" { depth -= 1 }
                if sawBrace && depth <= 0 { return i + 1 }
                offset += 1
            }
            escaped = false
            // Declaration with no body brace within a few lines (e.g. a protocol
            // requirement or an interface method): treat as a single line.
            if !sawBrace && i >= startIndex + 3 { break }
        }
        // An unterminated/very long block is uncertain. Preserve the remainder
        // rather than telling the slicer that only its declaration is needed.
        return sawBrace ? lines.count : startIndex + 1
    }

    private static func pythonBlockEnd(lines: [String], startIndex: Int) -> Int {
        let baseIndent = leadingSpaces(lines[startIndex])
        var end = startIndex
        var i = startIndex + 1
        while i < lines.count {
            let line = lines[i]
            if line.trimmingCharacters(in: .whitespaces).isEmpty { i += 1; continue }
            if leadingSpaces(line) <= baseIndent { break }
            end = i
            i += 1
        }
        return end + 1
    }

    /// Scala `def f = expr` and Scala 3 indented bodies have no braces. Such a
    /// body runs until a later line, outside brackets, is indented no deeper
    /// than the definition. Nil means a brace body follows: brace matching applies.
    static func scalaExpressionEnd(_ lines: [String], start: Int) -> Int? {
        let base = leadingSpaces(lines[start])
        var depth = 0
        for i in start..<min(lines.count, start + 32) {
            // A dedented line outside brackets before any `=`/`{`: abstract.
            if i > start && depth <= 0 && leadingSpaces(lines[i]) <= base
                && !lines[i].trimmingCharacters(in: .whitespaces).isEmpty { return i }
            let bytes = Array(lines[i].utf8)
            for (j, c) in bytes.enumerated() {
                if c == 40 || c == 91 { depth += 1 } else if c == 41 || c == 93 { depth -= 1 }
                guard depth == 0 else { continue }
                if c == 123 { return nil }
                guard c == 61 else { continue }
                let previous = j > 0 ? bytes[j - 1] : 0, next = j + 1 < bytes.count ? bytes[j + 1] : 0
                if next == 62 || next == 61 || [33, 60, 62, 61].contains(previous) { continue }
                if bytes[(j + 1)...].first(where: { $0 != 32 && $0 != 9 }) == 123 { return nil }
                var end = i + 1, open = 0
                for k in start..<lines.count {
                    let blank = lines[k].trimmingCharacters(in: .whitespaces).isEmpty
                    if k > i && !blank && open <= 0 && leadingSpaces(lines[k]) <= base { break }
                    if !blank { end = max(end, k + 1) }
                    for b in lines[k].utf8 {
                        if b == 40 || b == 91 || b == 123 { open += 1 } else if b == 41 || b == 93 || b == 125 { open -= 1 }
                    }
                }
                return end
            }
        }
        return nil
    }

    private static func leadingSpaces(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 4 }
            else { break }
        }
        return count
    }

    // MARK: - Rule definitions

    private enum RuleResult: Sendable {
        case symbol(SymbolKind)
        case importEdge
    }

    private struct Rule: Sendable {
        let pattern: CompiledRegex
        let result: RuleResult
    }

    // Regexes are immutable and safe to share. Recompiling them for every file
    // made both indexing and query-time slicing pay the same setup cost again.
    private static let cachedRules: [Language: [Rule]] = Dictionary(uniqueKeysWithValues:
        Language.allCases.map { ($0, makeRules(for: $0)) })

    private static func rules(for language: Language) -> [Rule] { cachedRules[language] ?? [] }

    static let boundValuePattern = rx(#"^\s*(?:(?:export|default|declare|public|private|protected|static|readonly|override|abstract)\s+)*(?:(?:const|let|var)\s+)?([A-Za-z_$][A-Za-z0-9_$]*)\s*(?:\??\s*:\s*[^=]+)?\s*="#)
    private static let pythonConstantPattern = rx(#"^([A-Z][A-Z0-9]*_[A-Z0-9_]*)\s*(?::[^=]+)?=(?!=)"#)

    /// A top-level `const`/`export const` binding whose name is UPPER_CASE with an underscore.
    private static func isModuleConstant(name: String, line: String) -> Bool {
        guard let first = line.first, !first.isWhitespace, name.contains("_") else { return false }
        return name.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" }
    }
    private static let typeAliasPattern = rx(#"^\s*(?:(?:export|declare)\s+)*type\s+([A-Za-z_$][A-Za-z0-9_$]*)\b"#)
    private static let goImportSpec = rx(#"^\s*(?:[A-Za-z_.][A-Za-z0-9_]*\s+)?"([^"]+)""#)
    private static let swiftInitializerPattern = rx(#"^\s*(?:(?:public|private|fileprivate|internal|package|required|convenience|override|nonisolated)\s+)*(init)[?!]?\s*\("#)

    private static func mayContainInitializer(_ line: String) -> Bool {
        func contains(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            guard bytes.count >= 4 else { return false }
            for i in 0...(bytes.count - 4) where bytes[i] == 105 && bytes[i + 1] == 110 && bytes[i + 2] == 105 && bytes[i + 3] == 116 { return true }
            return false
        }
        if let found = line.utf8.withContiguousStorageIfAvailable(contains) { return found }
        return Array(line.utf8).withUnsafeBufferPointer(contains)
    }

    private static func makeRules(for language: Language) -> [Rule] {
        switch language {
        case .swift:
            return [
                Rule(pattern: rx(#"^\s*import\s+([A-Za-z_][A-Za-z0-9_.]*)"#), result: .importEdge),
                Rule(pattern: rx(#"\b(?:class|struct|enum|protocol|actor|extension)\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.function))
            ]
        case .python:
            return [
                Rule(pattern: rx(#"^\s*(?:import|from)\s+([A-Za-z_][A-Za-z0-9_.]*)"#), result: .importEdge),
                Rule(pattern: rx(#"^\s*class\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"^\s*(?:async\s+)?def\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.function))
            ]
        case .javascript, .typescript:
            return [
                Rule(pattern: rx(#"^\s*import\b.*?from\s+['""]([^'""]+)['""]"#), result: .importEdge),
                Rule(pattern: rx(#"\brequire\(\s*['""]([^'""]+)['""]\s*\)"#), result: .importEdge),
                Rule(pattern: rx(#"\b(?:class|interface|type|enum)\s+([A-Za-z_$][A-Za-z0-9_$]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"\bfunction\s*\*?\s+([A-Za-z_$][A-Za-z0-9_$]*)"#), result: .symbol(.function)),
                Rule(pattern: rx(#"^\s*(?:(?:public|private|protected|static|override|abstract|async|get|set)\s+)*(?!(?:if|for|while|switch|catch|with)\b)([A-Za-z_$][A-Za-z0-9_$]*)\s*\([^;]*\)\s*(?::[^=]+)?\s*\{"#), result: .symbol(.method))
            ]
        case .go:
            return [
                Rule(pattern: rx(#"^\s*import\s+(?:[\w.]+\s+)?['""]([^'""]+)['""]"#), result: .importEdge),
                Rule(pattern: rx(#"\btype\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"\bfunc\s+(?:\([^)]*\)\s+)?([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.function))
            ]
        case .rust:
            return [
                Rule(pattern: rx(#"^\s*(?:pub(?:\([^)]*\))?\s+)?use\s+(?:::)?([A-Za-z_][A-Za-z0-9_:]*)"#), result: .importEdge),
                // `mod x;` loads a file module; an inline `mod x { … }` does not.
                Rule(pattern: rx(#"^\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+([A-Za-z_][A-Za-z0-9_]*)\s*;"#), result: .importEdge),
                Rule(pattern: rx(#"\b(?:struct|enum|trait)\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"\bfn\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.function))
            ]
        case .java, .kotlin:
            return [
                Rule(pattern: rx(#"^\s*import\s+(?:static\s+)?([A-Za-z_][A-Za-z0-9_.]*)"#), result: .importEdge),
                Rule(pattern: rx(#"\b(?:class|interface|enum)\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"\bfun\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.function))
            ]
        case .c:
            return [
                Rule(pattern: rx(#"^\s*#\s*include\s*[<"]([^>"]+)[>"]"#), result: .importEdge),
                Rule(pattern: rx(#"\b(?:struct|enum|union)\s+([A-Za-z_][A-Za-z0-9_]*)\s*\{"#), result: .symbol(.type)),
                Rule(pattern: cFunctionPattern, result: .symbol(.function))
            ]
        case .cpp:
            return [
                Rule(pattern: rx(#"^\s*#\s*include\s*[<"]([^>"]+)[>"]"#), result: .importEdge),
                Rule(pattern: rx(#"\b(?:class|struct|enum|union|namespace)\s+([A-Za-z_][A-Za-z0-9_]*)\s*[:{]"#), result: .symbol(.type)),
                Rule(pattern: cFunctionPattern, result: .symbol(.function))
            ]
        case .ruby:
            return [
                Rule(pattern: rx(#"^\s*require(?:_relative)?\s+['"]([^'"]+)['"]"#), result: .importEdge),
                Rule(pattern: rx(#"^\s*(?:class|module)\s+([A-Z][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"^\s*def\s+(?:self\.)?([A-Za-z_][A-Za-z0-9_]*[?!=]?)"#), result: .symbol(.function))
            ]
        case .objectiveC:
            return [
                Rule(pattern: rx(#"^\s*#\s*(?:import|include)\s*[<"]([^>"]+)[>"]"#), result: .importEdge),
                Rule(pattern: rx(#"^\s*@(?:interface|implementation|protocol)\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                // Method: "- (ReturnType)name…" or "+ (ReturnType)name…".
                Rule(pattern: rx(#"^\s*[-+]\s*\([^)]*\)\s*([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.function)),
                Rule(pattern: cFunctionPattern, result: .symbol(.function))
            ]
        case .csharp:
            return [
                Rule(pattern: rx(#"^\s*(?:global\s+)?using\s+(?:static\s+)?(?:[A-Za-z_][A-Za-z0-9_]*\s*=\s*)?([A-Za-z_][A-Za-z0-9_.]*)\s*;"#), result: .importEdge),
                Rule(pattern: rx(#"\b(?:class|interface|struct|enum|record(?:\s+(?:struct|class))?)\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                // A declaration needs a type or modifier before its name; calls,
                // control flow and assignments do not match; `=> expr;` and
                // one-line `{ … }` bodies do.
                Rule(pattern: rx(#"^\s*(?:(?:public|private|protected|internal|static|virtual|override|abstract|sealed|async|extern|unsafe|new|partial|readonly)\s+)*(?!(?:if|else|while|for|foreach|switch|return|using|lock|catch|throw|await|yield|var|case|when|do|fixed|new)\b)[A-Za-z_][A-Za-z0-9_<>,.?\[\]]*(?:<[^()]*>)?\??\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^()]*>)?\s*\((?:[^;]*$|.*\)\s*(?:=>|\{))"#), result: .symbol(.method))
            ]
        case .php:
            return [
                Rule(pattern: rx(#"^\s*use\s+(?:function\s+|const\s+)?\\?([A-Za-z_][A-Za-z0-9_\\]*)"#), result: .importEdge),
                Rule(pattern: rx(#"^\s*(?:require|include)(?:_once)?\s*\(?\s*(?:__DIR__\s*\.\s*)?['"]([^'"]+)['"]"#), result: .importEdge),
                Rule(pattern: rx(#"^\s*(?:(?:abstract|final|readonly)\s+)*(?:class|interface|trait|enum)\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"\bfunction\s+&?\s*([A-Za-z_][A-Za-z0-9_]*)\s*\("#), result: .symbol(.function))
            ]
        case .dart:
            return [
                Rule(pattern: rx(#"^\s*(?:import|export|part)\s+['"]([^'"]+)['"]"#), result: .importEdge),
                Rule(pattern: rx(#"^\s*(?:(?:abstract|base|final|interface|sealed|mixin)\s+)*(?:class|mixin|enum|extension|typedef)\s+(?!on\b)([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"^\s*(?:(?:static|external|abstract)\s+)*(?:[A-Za-z_][A-Za-z0-9_<>?,.\[\]]*(?:<[^()]*>)?\??\s+)?get\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:=>|\{|async)"#), result: .symbol(.function)),
                // A return type (or `factory`) precedes the name, so plain calls
                // such as `setState(() {` are not declarations.
                Rule(pattern: rx(#"^\s*(?:(?:static|external|abstract)\s+)*(?:factory\s+|(?!(?:return|await|throw|new|else|case|yield|assert|if|for|while|switch|catch)\b)[A-Za-z_][A-Za-z0-9_<>?,.\[\]]*(?:<[^()]*>)?\??\s+(?:(?:set|operator)\s+)?)(?:[A-Za-z_][A-Za-z0-9_]*\.)?([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^()]*>)?\s*\((?:[^;]*$|.*\)\s*(?:async\s*)?(?:=>|\{))"#), result: .symbol(.function))
            ]
        case .scala:
            return [
                Rule(pattern: rx(#"^\s*import\s+([A-Za-z_][A-Za-z0-9_.]*)"#), result: .importEdge),
                Rule(pattern: rx(#"\b(?:class|trait|object|enum)\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"\bdef\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.function))
            ]
        case .vue, .svelte, .unknown:
            return [] // components parse with their `scriptHost` rules
        }
    }

    /// C-family function *definition*: a type-ish prefix, the name, an open
    /// paren, and no ";" (which would make it a prototype). Control keywords
    /// are excluded so `if (…)` / `while (…)` don't register.
    private static let cFunctionPattern = rx(
        #"^(?!\s*(?:if|else|while|for|switch|return|do|case|sizeof)\b)[A-Za-z_][A-Za-z0-9_\s\*]*[\s\*]([A-Za-z_][A-Za-z0-9_]*)\s*\([^;]*$"#
    )

    private static func rx(_ pattern: String) -> CompiledRegex {
        CompiledRegex(pattern)
    }
}

/// Thin wrapper around `NSRegularExpression` that returns the first capture group.
struct CompiledRegex: @unchecked Sendable {
    private let regex: NSRegularExpression?

    init(_ pattern: String) {
        self.regex = try? NSRegularExpression(pattern: pattern)
    }

    func firstCaptured(in line: String) -> String? {
        guard let regex else { return nil }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, range: range),
              match.numberOfRanges > 1,
              let captured = Range(match.range(at: 1), in: line)
        else { return nil }
        return String(line[captured])
    }
}
