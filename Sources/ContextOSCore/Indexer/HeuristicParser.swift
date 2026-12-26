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
        // Where each type ends: a constructor has no return type to tell it
        // from a call, only the name of the type around it.
        var typeEnds: [String: Int] = [:]
        func encloses(_ name: String, _ line: Int) -> Bool { typeEnds[name].map { line <= $0 } ?? false }
        func add(_ name: String, _ kind: SymbolKind, _ line: Int, _ end: Int) {
            symbols.append(Symbol(name: name, kind: kind, line: line, endLine: end))
            if kind == .type { typeEnds[name] = max(end, typeEnds[name] ?? 0) }
        }

        for (index, fullLine) in lines.enumerated() {
            let trimmed = fullLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let lineNumber = index + 1
            // A declaration's head opens its line. Generated one-line files
            // must not run the backtracking patterns over their whole text.
            let line = fullLine.utf8.count > Self.patternLimit ? String(fullLine.prefix(Self.patternLimit)) : fullLine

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
                if lines[index..<end].contains(where: { $0.contains("=>") || $0.contains("function") }) {
                    add(name, .function, lineNumber, end)
                    continue
                }
                // No `continue`: `const API_PATHS = require("./paths")` still needs its import edge.
                if Self.isModuleConstant(name: name, line: line) { add(name, .variable, lineNumber, end) }
            }
            // Module-level UPPER_CASE constants (`AI_NUMBERED_MARKERS = re.compile(…)`)
            // are what prompts often name; index them so the name finds its file.
            if language == .python, let name = Self.pythonConstantPattern.firstCaptured(in: line) {
                add(name, .variable, lineNumber, lexicon.declarationEnd(start: index))
                continue
            }
            if language == .swift, Self.mayContainInitializer(line),
               let name = Self.swiftInitializerPattern.firstCaptured(in: line) {
                add(name, .method, lineNumber, lexicon.blockEnd(start: index))
                continue
            }
            let cFamily = language == .c || language == .cpp || language == .objectiveC
            if cFamily, trimmed.hasPrefix("typedef"), let names = Self.typedefNames(lexicon, index: index) {
                for name in names.names { add(name, .type, lineNumber, names.end) }
                continue
            }

            var declared = false
            for rule in rules {
                if case .importEdge = rule.result {
                    guard let module = rule.pattern.firstCaptured(in: lexicon.lines[index]) else { continue }
                    imports.append(ImportEdge(module: module, line: lineNumber))
                } else {
                    guard let name = rule.pattern.firstCaptured(in: line) else { continue }
                    if case .constructor = rule.result, !encloses(name, lineNumber) { continue }
                    // `struct point` at the end of a line declares only what a
                    // brace (or a C++ base list) on the next line opens.
                    if cFamily, rule.result == .symbol(.type), !line.contains("{"), !trimmed.hasPrefix("@"), !Self.opensTypeBody(lexicon, after: index, line: trimmed) { continue }
                    let kind = rule.result == .symbol(.type) ? SymbolKind.type : rule.result == .symbol(.method) ? .method : .function
                    add(name, kind, lineNumber, Self.end(of: kind, lexicon: lexicon, index: index, line: line, language: language))
                }
                declared = true
                break // one declaration per line is enough
            }
            if declared { continue }
            if cFamily, let function = CDeclarator(line: fullLine),
               function.hasType || function.qualified || encloses(function.typeName, lineNumber)
                || Self.returnTypeIsAbove(lexicon, index: index, line: fullLine),
               let end = lexicon.definitionEnd(line: index, column: function.parameters) {
                add(function.name, .function, lineNumber, end)
            }
            if language == .javascript || language == .typescript,
               let (name, column) = Self.scriptMethod.firstCapturedWithEnd(in: line),
               let end = lexicon.definitionEnd(line: index, column: column) {
                add(name, .method, lineNumber, end)
            }
        }

        return ParsedFile(symbols: symbols, imports: imports)
    }

    // MARK: - Block range detection

    /// The 1-based (inclusive) end line of the declaration on line `index`.
    private static func end(of kind: SymbolKind, lexicon: SourceLexicon, index: Int, line: String, language: Language) -> Int {
        switch language {
        case .python: return lexicon.indentationBlockEnd(start: index)
        case .ruby: return lexicon.rubyBlockEnd(start: index)
        case .scala where kind == .function, .kotlin where kind == .function:
            return lexicon.expressionEnd(start: index) ?? lexicon.blockEnd(start: index)
        case .objectiveC where kind == .type && line.contains("@"): return lexicon.objectiveCTypeEnd(start: index)
        case .typescript where typeAliasPattern.firstCaptured(in: line) != nil,
             .javascript where typeAliasPattern.firstCaptured(in: line) != nil: return lexicon.declarationEnd(start: index)
        default: return lexicon.blockEnd(start: index)
        }
    }

    /// Whether `struct Name`/`class Name` without a brace goes on to a body.
    private static func opensTypeBody(_ lexicon: SourceLexicon, after index: Int, line: String) -> Bool {
        if line.hasSuffix(";") { return false }
        let next = lexicon.codeLines[(index + 1)...].prefix(8).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let next = next?.trimmingCharacters(in: .whitespaces) else { return false }
        // `class Sealed : public Base` may break its line before the brace.
        return next.hasPrefix("{") || next.hasPrefix(":") || next.hasPrefix(",") || line.contains(":")
    }

    /// GNU style puts the return type on its own line: `static int` / `add(int a)` / `{`.
    private static func returnTypeIsAbove(_ lexicon: SourceLexicon, index: Int, line: String) -> Bool {
        guard index > 0, line.first?.isWhitespace == false else { return false }
        return returnTypeLine.firstCaptured(in: lexicon.codeLines[index - 1]) != nil
    }

    /// The names a C `typedef` gives a type with a body, a function pointer or
    /// an `NS_ENUM`. Nil leaves the line to the other rules.
    private static func typedefNames(_ lexicon: SourceLexicon, index: Int) -> (names: [String], end: Int)? {
        let line = lexicon.codeLines[index]
        if let name = enumMacro.firstCaptured(in: line) ?? functionPointer.firstCaptured(in: line) {
            return ([name], lexicon.blockEnd(start: index))
        }
        guard line.contains("{") || opensTypeBody(lexicon, after: index, line: line.trimmingCharacters(in: .whitespaces)),
              typedefBody.firstCaptured(in: line) != nil else { return nil }
        let end = lexicon.blockEnd(start: index)
        guard lexicon.codeLines.indices.contains(end - 1) else { return nil }
        let names = [typedefTag.firstCaptured(in: line), typedefAlias.firstCaptured(in: lexicon.codeLines[end - 1])].compactMap { $0 }
        return names.isEmpty ? nil : (names.count == 2 && names[0] == names[1] ? [names[0]] : names, end)
    }

    // MARK: - Rule definitions

    private enum RuleResult: Sendable, Equatable {
        case symbol(SymbolKind)
        /// A function only inside the type of the same name.
        case constructor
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

    /// Longest part of a line the declaration patterns read, in bytes.
    private static let patternLimit = 2_000

    // Possessive (`*+`): masked text leaves long runs of spaces, and two
    // adjacent `\s*` retry every split of such a run.
    static let boundValuePattern = rx(#"^\s*(?:(?:module\.)?exports\.)?(?:(?:export|default|declare|public|private|protected|static|readonly|override|abstract)\s+)*(?:(?:const|let|var)\s+)?([A-Za-z_$][A-Za-z0-9_$]*+)\s*+(?:\??\s*+:[^=]++)?="#)
    private static let pythonConstantPattern = rx(#"^([A-Z][A-Z0-9]*_[A-Z0-9_]*)\s*(?::[^=]+)?=(?!=)"#)

    /// A top-level `const`/`export const` binding whose name is UPPER_CASE with an underscore.
    private static func isModuleConstant(name: String, line: String) -> Bool {
        guard let first = line.first, !first.isWhitespace, name.contains("_") else { return false }
        return name.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" }
    }
    private static let typeAliasPattern = rx(#"^\s*(?:(?:export|declare)\s+)*type\s+([A-Za-z_$][A-Za-z0-9_$]*)\b"#)
    /// A class or object method up to its `(` or `<`; whether a body follows
    /// is read from the balanced source, not guessed on one line.
    private static let scriptMethod = rx(#"^\s*+(?:(?:public|private|protected|static|override|abstract|async|get|set)\s+)*(?:\*\s*+|#)?(?!(?:if|for|while|switch|catch|with|function|return|await|typeof|new|do|else|import|super|throw|yield|void|case)\b)([A-Za-z_$][A-Za-z0-9_$]*+)\s*+\??\s*+(?=[(<])"#)
    private static let returnTypeLine = rx(#"^(?!(?:else|do|return|typedef|struct|union|enum)\s*$)([A-Za-z_][A-Za-z0-9_\s*]*)$"#)
    private static let enumMacro = rx(#"^\s*typedef\s+(?:NS|CF)_[A-Z_]*(?:ENUM|OPTIONS)\s*\([^,)]*,\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)"#)
    private static let functionPointer = rx(#"^\s*typedef\b[^(;={]*\(\s*(?:[A-Z_]+\s+)?[*^]\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)\s*\("#)
    private static let typedefBody = rx(#"^\s*typedef\s+(?:const\s+)?(struct|union|enum)\b[^;()]*$"#)
    private static let typedefTag = rx(#"^\s*typedef\s+(?:const\s+)?(?:struct|union|enum)\s+([A-Za-z_][A-Za-z0-9_]*)"#)
    private static let typedefAlias = rx(#"\}\s*\*?\s*([A-Za-z_][A-Za-z0-9_]*)\s*[,;\[]"#)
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

    private static let javaModifiers = #"^\s*(?:@(?!interface\b)[A-Za-z_][A-Za-z0-9_.]*(?:\([^)]*\))?\s+|(?:public|private|protected|static|final|abstract|sealed|non-sealed|synchronized|native|strictfp|default)\s+)*"#
    private static let swiftImport = #"^\s*(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?import\s+"#

    private static func makeRules(for language: Language) -> [Rule] {
        switch language {
        case .swift:
            return [
                // `import struct Core.Tariff` depends on the module `Core`.
                Rule(pattern: rx(swiftImport + #"(?:struct|class|enum|protocol|typealias|func|let|var|actor)\s+([A-Za-z_][A-Za-z0-9_]*)\."#), result: .importEdge),
                Rule(pattern: rx(swiftImport + #"([A-Za-z_][A-Za-z0-9_.]*)"#), result: .importEdge),
                // `class func`, `class var` and `for actor in` name no type.
                Rule(pattern: rx(#"\b(?:class|struct|enum|protocol|actor|extension)\s+(?!(?:func|var|let|subscript|init|in)\b)([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.function))
            ]
        case .python:
            return [
                Rule(pattern: rx(#"^\s*(?:import|from)\s+(\.*[A-Za-z_][A-Za-z0-9_.]*|\.+)"#), result: .importEdge),
                Rule(pattern: rx(#"^\s*class\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"^\s*(?:async\s+)?def\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.function))
            ]
        case .javascript, .typescript:
            return [
                Rule(pattern: rx(#"^\s*import\b.*?from\s+['""]([^'""]+)['""]"#), result: .importEdge),
                Rule(pattern: rx(#"\brequire\(\s*['""]([^'""]+)['""]\s*\)"#), result: .importEdge),
                // The last line of a multi-line `import { … } from`.
                Rule(pattern: rx(#"^\s*\}\s*from\s+['"]([^'"]+)['"]"#), result: .importEdge),
                Rule(pattern: rx(#"^\s*(?:(?:export|default|declare|abstract|const)\s+)*(?:interface|enum)\s+([A-Za-z_$][A-Za-z0-9_$]*)"#), result: .symbol(.type)),
                // `type Clock,` inside an import list declares nothing.
                Rule(pattern: rx(#"^\s*(?:(?:export|declare)\s+)*type\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*(?:[<=]|$)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"(?:^|[=(:,>]|\breturn\b|\)\s)\s*(?:(?:export|default|declare|abstract)\s+)*class\s+(?!(?:extends|implements)\b)([A-Za-z_$][A-Za-z0-9_$]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"\bfunction(?:\s*\*\s*|\s+)([A-Za-z_$][A-Za-z0-9_$]*)"#), result: .symbol(.function)),
                // `addItem: function (item) {` in an object.
                Rule(pattern: rx(#"^\s*([A-Za-z_$][A-Za-z0-9_$]*+)\s*+:\s*+(?:async\s+)?function\b"#), result: .symbol(.function))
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
        case .java:
            return [
                Rule(pattern: rx(#"^\s*import\s+(?:static\s+)?([A-Za-z_][A-Za-z0-9_.]*)"#), result: .importEdge),
                Rule(pattern: rx(javaModifiers + #"(?:class|@?interface|enum|record(?=\s+[A-Za-z0-9_]+\s*[<(]))\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                // A type or modifier precedes the name, as in the C# rule.
                Rule(pattern: rx(javaModifiers + #"(?:<[^()]*>\s*)?(?!(?:if|else|while|for|switch|return|throw|new|case|do|assert|yield|catch|synchronized|instanceof|package|import)\b)[A-Za-z_][A-Za-z0-9_.<>,?\[\]]*(?:<[^()]*>)?(?:\s*\[\])*\s+(?!(?:if|for|while|switch|catch)\b)([A-Za-z_][A-Za-z0-9_]*)\s*\((?:[^;]*$|.*\)\s*(?:throws\s[^{;]*)?\{)"#), result: .symbol(.method)),
                Rule(pattern: rx(#"^\s*(?:@[A-Za-z_][A-Za-z0-9_.]*(?:\([^)]*\))?\s+)*([A-Za-z_][A-Za-z0-9_]*)\s*\((?:[^;]*$|.*\)\s*(?:throws\s[^{;]*)?\{)"#), result: .constructor)
            ]
        case .kotlin:
            return [
                Rule(pattern: rx(#"^\s*import\s+([A-Za-z_][A-Za-z0-9_.]*)"#), result: .importEdge),
                // `Order::class to handler` is a reference, `enum class Color` a class.
                Rule(pattern: rx(#"(?<![:.])\b(?:class|interface|object)\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                // The name follows any type parameters and the receiver type.
                Rule(pattern: rx(#"\bfun\s+(?:<(?:[^<>]|<[^<>]*>)*>\s*)?(?:[A-Za-z_][A-Za-z0-9_.]*(?:<(?:[^<>()]|<[^<>]*>)*>)?\??\.)?([A-Za-z_][A-Za-z0-9_]*)\s*\("#), result: .symbol(.function))
            ]
        case .c:
            return [
                Rule(pattern: rx(#"^\s*#\s*include\s*[<"]([^>"]+)[>"]"#), result: .importEdge),
                Rule(pattern: rx(#"\b(?:struct|enum|union)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:\{|$)"#), result: .symbol(.type))
            ]
        case .cpp:
            return [
                Rule(pattern: rx(#"^\s*#\s*include\s*[<"]([^>"]+)[>"]"#), result: .importEdge),
                Rule(pattern: rx(#"\b(?:class|struct|enum|union|namespace)\s+(?:(?:[A-Z][A-Z0-9_]*|alignas\([^)]*\)|\[\[[^\]]*\]\])\s+)?(?!(?:class|struct|final)\b)([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^;{]*>\s*)?(?:final\s*)?(?:[:{]|$)"#), result: .symbol(.type))
            ]
        case .ruby:
            return [
                Rule(pattern: rx(#"^\s*require(?:_relative)?\s+['"]([^'"]+)['"]"#), result: .importEdge),
                Rule(pattern: rx(#"^\s*(?:class|module)\s+(?:::)?(?:[A-Z][A-Za-z0-9_]*::)*([A-Z][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                Rule(pattern: rx(#"^\s*(?:[a-z_]+\s+)?def\s+(?:[A-Za-z_][A-Za-z0-9_]*\.)?([A-Za-z_][A-Za-z0-9_]*[?!=]?)"#), result: .symbol(.function))
            ]
        case .objectiveC:
            return [
                Rule(pattern: rx(#"^\s*#\s*(?:import|include)\s*[<"]([^>"]+)[>"]"#), result: .importEdge),
                Rule(pattern: rx(#"^\s*@(?:interface|implementation|protocol)\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                // Method: "- (ReturnType)name…" or "+ (ReturnType)name…".
                Rule(pattern: rx(#"^\s*[-+]\s*\([^)]*\)\s*([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.function))
            ]
        case .csharp:
            return [
                Rule(pattern: rx(#"^\s*(?:global\s+)?using\s+(?:static\s+)?(?:[A-Za-z_][A-Za-z0-9_]*\s*=\s*)?([A-Za-z_][A-Za-z0-9_.]*)\s*;"#), result: .importEdge),
                Rule(pattern: rx(#"^\s*(?:\[[^\]]*\]\s*)*(?:(?:public|private|protected|internal|static|abstract|sealed|partial|readonly|ref|unsafe|new|file)\s+)*(?:class|interface|struct|enum|record(?:\s+(?:struct|class))?)\s+([A-Za-z_][A-Za-z0-9_]*)"#), result: .symbol(.type)),
                // A declaration needs a type or modifier before its name; calls,
                // control flow and assignments do not match; `=> expr;` and
                // one-line `{ … }` bodies do.
                Rule(pattern: rx(#"^\s*(?:(?:public|private|protected|internal|static|virtual|override|abstract|sealed|async|extern|unsafe|new|partial|readonly)\s+)*(?!(?:if|else|while|for|foreach|switch|return|using|lock|catch|throw|await|yield|var|case|when|do|fixed|new|where|orderby|select|from|group|join|let|on|and|or|not|is|in)\b)(?:\([^()]*,[^()]*\)|[A-Za-z_][A-Za-z0-9_<>,.?\[\]]*(?:<[^()]*>)?)\??\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^()]*>)?\s*\((?:[^;]*$|.*\)\s*(?:=>|\{))"#), result: .symbol(.method))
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
                Rule(pattern: rx(#"^\s*(?:(?:static|external|abstract)\s+)*(?:factory\s+|(?!(?:return|await|throw|new|else|case|yield|assert|if|for|while|switch|catch|const|final|var|late|required|in|is|as)\b)[A-Za-z_][A-Za-z0-9_<>?,.\[\]]*(?:<[^()]*>)?\??\s+(?:(?:set|operator)\s+)?)(?:[A-Za-z_][A-Za-z0-9_]*\.)?(?!Function\b)([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^()]*>)?\s*\((?:[^;]*$|.*\)\s*(?:async\s*)?(?:=>|\{))"#), result: .symbol(.function)),
                // `const Text(…)` builds a widget; inside `class Text` it is the constructor.
                Rule(pattern: rx(#"^\s*const\s+([A-Za-z_][A-Za-z0-9_]*)(?:\.[A-Za-z_][A-Za-z0-9_]*)?\s*\([^;]*$"#), result: .constructor)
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

    func firstCaptured(in line: String) -> String? { firstCapturedWithEnd(in: line)?.name }

    /// The first group, and the UTF-8 offset where the whole match ends.
    func firstCapturedWithEnd(in line: String) -> (name: String, end: Int)? {
        guard let regex else { return nil }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, range: range),
              match.numberOfRanges > 1,
              let captured = Range(match.range(at: 1), in: line),
              let whole = Range(match.range, in: line)
        else { return nil }
        return (String(line[captured]), line.utf8.distance(from: line.startIndex, to: whole.upperBound))
    }
}

/// The head of a possible C-family function on one line: everything up to the
/// `(` of its parameters. Reads forward once, so no line is slow.
struct CDeclarator {
    /// `resize` for `void Widget::resize(`, `operator==`, `~Widget`.
    let name: String
    /// UTF-8 offset of the `(`.
    let parameters: Int
    /// A return type or specifier precedes the name.
    let hasType: Bool
    /// The name is qualified: `Widget::Widget(`.
    let qualified: Bool
    /// The type a constructor or destructor of this name belongs to.
    var typeName: String { name.hasPrefix("~") ? String(name.dropFirst()) : name }

    /// Words that start a statement, never a definition.
    private static let statements: Set<String> = ["if", "else", "while", "for", "switch", "return", "do", "case", "goto", "typedef", "using",
                                                  "throw", "new", "delete", "co_return", "co_await", "co_yield", "catch", "sizeof", "default"]
    /// Specifiers with arguments of their own.
    private static let specifiers: Set<String> = ["__attribute__", "__declspec", "alignas", "decltype", "explicit", "noexcept", "requires", "__asm__"]
    private static let builtins: Set<String> = ["int", "char", "void", "float", "double", "long", "short", "unsigned", "signed", "bool", "auto", "const", "static", "struct", "enum", "union"]

    init?(line: String) {
        let bytes = Array(line.utf8)
        func at(_ index: Int) -> UInt8 { index >= 0 && index < bytes.count ? bytes[index] : 0 }
        func word(_ c: UInt8) -> Bool { (97...122).contains(c) || (65...90).contains(c) || (48...57).contains(c) || c == 95 }
        func skipSpace(_ index: Int) -> Int { var p = index; while at(p) == 32 || at(p) == 9 { p += 1 }; return p }
        /// The offset after the bracket that matches the one at `index`.
        func skipPair(_ index: Int, _ open: UInt8, _ close: UInt8) -> Int? {
            var p = index, depth = 0
            while p < bytes.count {
                if bytes[p] == open { depth += 1 }
                if bytes[p] == close { depth -= 1; if depth == 0 { return p + 1 } }
                p += 1
            }
            return nil
        }
        var p = skipSpace(0), start = p, first = true
        let head = p
        if at(p) == 58 && at(p + 1) != 58 { return nil } // `: base_(value) {}` initializes members
        while p < bytes.count {
            let c = bytes[p]
            if word(c) || c == 126 {
                let from = p
                if c == 126 { p = skipSpace(p + 1) }
                let wordStart = p
                while word(at(p)) { p += 1 }
                let text = String(decoding: bytes[wordStart..<p], as: UTF8.self)
                if first && Self.statements.contains(text) { return nil }
                first = false
                if !(from >= 2 && at(from - 1) == 58 && at(from - 2) == 58 && from > start) { start = from }
                if text == "operator" {
                    var end = skipSpace(p)
                    if at(end) == 40 { end = skipSpace(end + 1); guard at(end) == 41 else { return nil }; end += 1 }
                    while end < bytes.count && at(end) != 40 { end += 1 }
                    guard at(end) == 40 else { return nil }
                    name = "operator" + String(decoding: bytes[p..<end], as: UTF8.self).filter { $0 != " " }
                    parameters = end; hasType = start > head; qualified = start < from
                    return
                }
                let next = skipSpace(p)
                guard at(next) == 40 else { continue }
                if Self.specifiers.contains(text) {
                    guard let after = skipPair(next, 40, 41) else { return nil }
                    p = after
                    continue
                }
                let inside = at(skipSpace(next + 1))
                guard !text.isEmpty, !(48...57).contains(at(wordStart)), inside != 42 && inside != 94,
                      !Self.builtins.contains(text), !Self.statements.contains(text) else { return nil }
                name = (c == 126 ? "~" : "") + text
                parameters = next; hasType = start > head; qualified = start < from
                return
            }
            switch c {
            case 32, 9, 42, 38, 58, 62: p += 1
            case 60: guard let after = skipPair(p, 60, 62) else { return nil }; p = after
            case 91 where at(p + 1) == 91: guard let after = skipPair(p, 91, 93) else { return nil }; p = after
            default: return nil
            }
        }
        return nil
    }
}
