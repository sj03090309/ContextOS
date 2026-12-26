import Foundation

/// Reduces a file to only what a query needs: imports + every symbol's signature
/// (a "table of contents") + the full body of the symbols the query matches.
/// Everything else is elided with a marker.
///
/// This is the core token-saving lever: instead of a whole 500-line file, Claude
/// Code receives the 40 lines that matter plus the structure to orient itself.
public struct CodeSlicer: Sendable {

    public var parser: LanguageParser
    /// Files shorter than this are sent whole (slicing isn't worth it).
    public var minLinesToSlice: Int
    /// If slicing keeps more than this fraction of lines, send the whole file.
    public var maxKeepFraction: Double

    public init(
        parser: LanguageParser = HeuristicParser(),
        minLinesToSlice: Int = 40,
        maxKeepFraction: Double = 0.75
    ) {
        self.parser = parser
        self.minLinesToSlice = minLinesToSlice
        self.maxKeepFraction = maxKeepFraction
    }

    public struct SliceResult: Sendable {
        public var content: String
        public var sliced: Bool
        public var keptLines: Int
        public var totalLines: Int
        var dependencyCode = ""
        var omittedLocalNames = Set<String>()
    }

    struct PreparedSource {
        let source: String
        let language: Language
        let lexicon: SourceLexicon
        let parsed: ParsedFile
        var goReceivers: [Int: (name: String, type: String, headerEnd: Int)] = [:]
        /// Answers computed from this source alone. One query slices and
        /// resolves the same document many times; these live exactly as long
        /// as the document does, so dropping it drops them.
        let derived = DerivedFacts()
    }

    /// Per-document memo for pure functions of the document's text.
    final class DerivedFacts: @unchecked Sendable {
        private let lock = NSLock()
        private var symbolsByPass: [Int: [Symbol]] = [:]
        private var byCode: [ObjectIdentifier: [String: Any]] = [:]

        fileprivate func symbols(afterPasses passes: Int) -> [Symbol]? {
            lock.lock(); defer { lock.unlock() }
            return symbolsByPass[passes]
        }

        fileprivate func store(_ symbols: [Symbol], afterPasses passes: Int) {
            lock.lock(); defer { lock.unlock() }
            symbolsByPass[passes] = symbols
        }

        /// A value of one kind that depends only on `code`, a piece of this
        /// document's text. Computed outside the lock: the same answer twice
        /// is harmless.
        func value<Value>(forCode code: String, compute: () -> Value) -> Value {
            let kind = ObjectIdentifier(Value.self)
            lock.lock()
            let cached = byCode[kind]?[code] as? Value
            lock.unlock()
            if let cached { return cached }
            let value = compute()
            lock.lock(); defer { lock.unlock() }
            byCode[kind, default: [:]][code] = value
            return value
        }
    }

    /// `parsed.symbols` after `passes` rounds of `addBindings`. A round reads
    /// only the symbols it is given and the lexicon, and `slice` runs a second
    /// round over the first one's result, so each round's result is remembered.
    func symbols(of document: PreparedSource, bindingPasses passes: Int) -> [Symbol] {
        guard passes > 0 else { return document.parsed.symbols }
        if let cached = document.derived.symbols(afterPasses: passes) { return cached }
        var symbols = self.symbols(of: document, bindingPasses: passes - 1)
        addBindings(to: &symbols, lexicon: document.lexicon, language: document.language)
        document.derived.store(symbols, afterPasses: passes)
        return symbols
    }

    func prepare(source: String, language: Language) -> PreparedSource {
        let lexicon = SourceLexicon(source: source, language: language)
        let parsed = (parser as? HeuristicParser)?.parse(lexicon: lexicon, language: language)
            ?? parser.parse(source: source, language: language)
        var document = PreparedSource(source: source, language: language, lexicon: lexicon, parsed: parsed)
        if language == .go {
            for symbol in parsed.symbols where symbol.kind == .function && lexicon.codeLines.indices.contains(symbol.line - 1) {
                let header = lexicon.codeLines[symbol.line - 1] as NSString
                guard let match = Self.goReceiver.firstMatch(in: header as String, range: NSRange(location: 0, length: header.length)) else { continue }
                let name = match.range(at: 1).location == NSNotFound ? "" : header.substring(with: match.range(at: 1))
                document.goReceivers[symbol.line] = (name, header.substring(with: match.range(at: 2)), NSMaxRange(match.range))
            }
        }
        return document
    }

    func implementationNames(_ document: PreparedSource) -> Set<String> {
        let symbols = self.symbols(of: document, bindingPasses: 1)
        let types = symbols.filter { $0.kind == .type }
        return Set(symbols.map { qualifiedName($0, in: types, document: document) })
    }

    private func qualifiedName(_ symbol: Symbol, in types: [Symbol], document: PreparedSource) -> String {
        if let receiver = document.goReceivers[symbol.line] { return receiver.type + "." + symbol.name }
        let owner = types.filter { $0.line < symbol.line && $0.endLine >= symbol.endLine }
            .min { $0.endLine - $0.line < $1.endLine - $1.line }
        return owner.map { $0.name + "." + symbol.name } ?? symbol.name
    }

    public func slice(source: String, language: Language, terms: [String]) -> SliceResult {
        let total = source.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 } // "\r\n" is one Character
        guard parser.supports(language), total >= minLinesToSlice, !terms.isEmpty else {
            return SliceResult(content: source, sliced: false, keptLines: total, totalLines: total)
        }
        return slice(prepare(source: source, language: language), terms: terms)
    }

    /// A compact retry removes optional outlines, never a selected function's
    /// body. Prepared source is reused for budget retries and merged requests.
    func slice(_ document: PreparedSource, terms: [String], exactNames: Set<String> = [],
               compact: Bool = false, collectReferences: Bool = false, includeLocalHelpers: Bool = true,
               requireAllNames: Bool = false) -> SliceResult {
        let source = document.source, language = document.language
        let lexicon = document.lexicon, parsed = document.parsed
        let lines = lexicon.lines, total = lines.count
        func whole(references: String? = nil) -> SliceResult {
            var result = SliceResult(content: source, sliced: false, keptLines: total, totalLines: total)
            if collectReferences && !lexicon.uncertain { result.dependencyCode = references ?? lexicon.codeLines.joined(separator: "\n") }
            return result
        }
        guard parser.supports(language), !lexicon.uncertain, !terms.isEmpty || !exactNames.isEmpty else { return whole() }
        guard compact || total >= minLinesToSlice || !exactNames.isEmpty else { return whole() }
        var symbols = parsed.symbols
        var bindingPasses = 0
        let typeSymbols = symbols.filter { $0.kind == .type }
        let scopedNames = exactNames.contains { $0.contains(".") }
        func matchesExact(_ symbol: Symbol) -> Bool {
            exactNames.contains(symbol.name.lowercased()) || (scopedNames && exactNames.contains(qualifiedName(symbol, in: typeSymbols, document: document).lowercased()))
        }
        var exact = exactNames.isEmpty ? [] : symbols.indices.filter { matchesExact(symbols[$0]) }
        // Imported constants and properties also have implementation bodies.
        if (exact.isEmpty || requireAllNames) && !exactNames.isEmpty {
            bindingPasses = 1
            symbols = self.symbols(of: document, bindingPasses: bindingPasses)
            exact = symbols.indices.filter { matchesExact(symbols[$0]) }
        }
        // `load` in "validate the profile after load" is a word as much as a
        // name. Such a hit must not hide `validateProfile`, spelled out in full.
        if !exact.isEmpty && exact.allSatisfy({ TextTokens.subwords(of: symbols[$0].name).count == 1 }) {
            exact = symbols.indices.filter { matchesExact(symbols[$0]) || Self.isSpelledOut(symbols[$0], terms: terms) }
        }
        let matched = exact.isEmpty ? symbols.indices.filter { Self.matches(symbols[$0], terms: terms) } : exact
        guard !matched.isEmpty else { return whole() }
        let prefixes = declarationPrefixes(lexicon, language: language)
        func startLine(_ sym: Symbol) -> Int { prefixes[sym.line] ?? sym.line }

        // Lines to keep: imports, every signature, and relevant bodies in full.
        var keep = Set<Int>()
        for imp in parsed.imports { keep.formUnion(imp.line...lexicon.declarationEnd(start: imp.line - 1)) }
        // Multiline JS imports have `from` on a later line and therefore need
        // not appear in the line-oriented parser's import edge list.
        if language.scriptHost == .typescript || language == .javascript {
            for i in lines.indices where lexicon.codeLines[i].trimmingCharacters(in: .whitespaces).hasPrefix("import ") {
                keep.formUnion((i + 1)...lexicon.declarationEnd(start: i))
            }
        }
        if !compact { for sym in symbols { keep.insert(sym.line) } }
        // A matched enclosing type is structural context when the query also
        // names one of its methods. Keeping the entire type swallowed the
        // budget before the requested method could be sent.
        var selected = Set(matched.filter { index in
            let sym = symbols[index]
            return sym.kind != .type || !matched.contains { other in
                let child = symbols[other]
                // A constructor carries the type's own name: it names the type.
                return child.kind != .type && child.name != sym.name && child.line > sym.line && child.line <= sym.endLine
            }
        })
        for index in selected where symbols[index].kind != .type {
            let sym = symbols[index]
            if sym.line > 0 && sym.line <= total && sym.endLine >= sym.line {
                keep.formUnion(sym.line...min(sym.endLine, total))
            }
        }
        // Common broad queries already retain most functions. Return the
        // complete source before building dependency maps we would not use.
        if !compact && Double(keep.count) > maxKeepFraction * Double(total)
            && (!collectReferences || selected.count == symbols.count) { return whole() }
        symbols = self.symbols(of: document, bindingPasses: bindingPasses + 1)

        var byName: [String: [Int]] = [:]
        for (i, sym) in symbols.enumerated() { byName[sym.name, default: []].append(i) }
        let types = symbols.indices.filter { symbols[$0].kind == .type }
        func owner(_ sym: Symbol) -> Int? {
            types.filter { symbols[$0].line < sym.line && symbols[$0].endLine >= sym.endLine }
                .min { symbols[$0].endLine - symbols[$0].line < symbols[$1].endLine - symbols[$1].line }
        }
        let owners = symbols.map(owner)
        // `struct Cart` and `extension Cart` are two blocks of one type.
        func scope(_ index: Int?) -> [String] {
            var path: [String] = [], next = index
            while let current = next { path.append(symbols[current].name); next = owners[current] }
            return path
        }
        var pending = Array(selected).sorted()
        var visited = Set<Int>()
        var dependencyLines = Set<Int>()
        var omitted = Set<String>()
        while let index = pending.popLast() {
            guard visited.insert(index).inserted else { continue }
            let sym = symbols[index]
            guard sym.line > 0 && sym.endLine >= sym.line && sym.line <= total else { continue }
            if !includeLocalHelpers && sym.kind == .type && sym.endLine - sym.line > 12 {
                // A requested large type cannot be made complete by silently
                // dropping it. Return an explicitly incomplete outline plus
                // short entry points, never truncate a method in the middle.
                keep.insert(sym.line); keep.insert(min(total, sym.endLine))
                for child in symbols where child.line > sym.line && child.endLine <= sym.endLine && child.kind != .type {
                    keep.insert(child.line)
                    if child.endLine - child.line <= 6 { keep.formUnion(child.line...min(total, child.endLine)) }
                    else { omitted.insert(qualifiedName(child, in: typeSymbols, document: document)) }
                }
                continue
            }
            let lineRange = (startLine(sym) - 1)..<min(sym.endLine, total)
            let body = lexicon.codeLines[lineRange].joined(separator: "\n")
            let goReceiver = document.goReceivers[sym.line]
            // The method name in a Go declaration is not a call to a package
            // function of that name. Leave same-line statements after it visible.
            let references = SourceLexicon.references(goReceiver.map { (body as NSString).substring(from: $0.headerEnd) } ?? body)
            var identifiers = references.bare
            if let goReceiver { identifiers.insert(goReceiver.type) }
            let ownType = goReceiver?.type ?? (sym.kind == .type ? sym.name : owners[index].map { symbols[$0].name })
            var selfNames: Set<String> = language == .go ? [] : ["self", "cls", "this", "Self"]
            if let goReceiver, !goReceiver.name.isEmpty { selfNames.insert(goReceiver.name) }
            if let ownType {
                selfNames.insert(ownType)
                let text = body as NSString
                for match in Self.typedReceiver.matches(in: body, range: NSRange(location: 0, length: text.length))
                    where text.substring(with: match.range(at: 2)) == ownType {
                    selfNames.insert(text.substring(with: match.range(at: 1)))
                }
                if language == .python {
                    selfNames.formUnion(quotedPythonReceivers(of: ownType, in: lineRange, lexicon: lexicon))
                }
            }
            let memberNames = selfNames.reduce(into: Set<String>()) { $0.formUnion(references.members[$1] ?? []) }
            for l in startLine(sym)...min(sym.endLine, total) {
                // On an explicitly requested large type, discard filler
                // comments, not its implementation. Literal contents survive.
                let commentOnly = sym.kind == .type && lexicon.codeLines[l - 1].trimmingCharacters(in: .whitespaces).isEmpty
                    && !lexicon.literalLines.contains(l)
                if !commentOnly { keep.insert(l) }
                if collectReferences { dependencyLines.insert(l) }
            }
            if let parent = owners[index] {
                keep.formUnion(startLine(symbols[parent])...symbols[parent].line)
                // An indentation-delimited class has no closing line. Its
                // parser end points into the last member's implementation.
                if language != .python { keep.insert(min(total, symbols[parent].endLine)) }
                for l in startLine(symbols[parent])...symbols[parent].line {
                    identifiers.formUnion(SourceLexicon.references(lexicon.codeLines[l - 1]).bare.subtracting([symbols[parent].name]))
                    if collectReferences { dependencyLines.insert(l) }
                }
            }
            // A nested Python callback still needs its enclosing declaration
            // (including multiline parameters) to explain captured arguments.
            if language == .python {
                for parent in symbols where parent.kind == .function && parent.line < sym.line && parent.endLine >= sym.endLine {
                    let headerEnd = (parent.line...min(parent.endLine, sym.line - 1)).first {
                        lexicon.codeLines[$0 - 1].trimmingCharacters(in: .whitespaces).hasSuffix(":")
                    } ?? parent.line
                    keep.formUnion(startLine(parent)...headerEnd)
                    for l in startLine(parent)...headerEnd {
                        identifiers.formUnion(SourceLexicon.references(lexicon.codeLines[l - 1]).bare.subtracting([parent.name]))
                        if collectReferences { dependencyLines.insert(l) }
                    }
                }
            }
            for name in identifiers.union(memberNames) {
                let candidates = (byName[name] ?? []).filter { candidate in
                    guard language == .go else { return true }
                    // Go methods live at file scope. Calls on the declared
                    // receiver must not select another type's same-named method,
                    // and a bare call resolves only to a package declaration.
                    if let candidateReceiver = document.goReceivers[symbols[candidate].line] {
                        return memberNames.contains(name) && candidateReceiver.type == goReceiver?.type
                    }
                    return identifiers.contains(name)
                }
                var local = candidates.filter { owners[$0] == owners[index] }
                if local.isEmpty {
                    let types = [scope(owners[index]), sym.kind == .type ? scope(index) : []].filter { !$0.isEmpty }
                    local = candidates.filter {
                        types.contains(scope(owners[$0])) && !(symbols[$0].line >= sym.line && symbols[$0].endLine <= sym.endLine)
                    }
                }
                let resolved = local.isEmpty ? candidates.filter { owners[$0] == nil } : local
                for dependency in resolved where dependency != index && !visited.contains(dependency) {
                    // An enclosing type name in a signature must not expand
                    // back into all of its unrelated methods.
                    if symbols[dependency].kind == .type && symbols[dependency].line <= sym.line
                        && symbols[dependency].endLine >= sym.endLine { continue }
                    if !includeLocalHelpers && symbols[dependency].kind != .variable && !selected.contains(dependency) {
                        omitted.insert(qualifiedName(symbols[dependency], in: typeSymbols, document: document))
                        continue
                    }
                    if selected.insert(dependency).inserted { pending.append(dependency) }
                }
            }
        }
        // Keep the top-of-file preamble (module docstring / package line).
        for l in (compact ? [] : Array(1...min(3, total))) {
            // A short first function can put an unrelated body in lines 2–3.
            // Preamble retention must not silently pull those lines back in.
            if !parsed.symbols.contains(where: { $0.line < l && $0.endLine >= l }) {
                keep.formUnion(l...min(total, lexicon.literalEnd(startLine: l)))
            }
        }

        // Not enough elided to be worth it.
        if !compact && Double(keep.count) > maxKeepFraction * Double(total) {
            return whole(references: collectReferences ? dependencyLines.sorted().map { lexicon.codeLines[$0 - 1] }.joined(separator: "\n") : nil)
        }

        if compact {
            keep = keep.filter { !lexicon.codeLines[$0 - 1].trimmingCharacters(in: .whitespaces).isEmpty || lexicon.literalLines.contains($0) }
        }
        let marker = Self.commentPrefix(for: language)
        var out = ""
        var elided = 0
        for (i, line) in lines.enumerated() {
            let n = i + 1
            if keep.contains(n) {
                if elided > 0 { out += "\(marker) … (\(elided)줄 생략)\n"; elided = 0 }
                out += line + "\n"
            } else {
                elided += 1
            }
        }
        if elided > 0 { out += "\(marker) … (\(elided)줄 생략)\n" }

        var result = SliceResult(content: out, sliced: true, keptLines: keep.count, totalLines: total)
        result.omittedLocalNames = omitted
        if collectReferences { result.dependencyCode = dependencyLines.sorted().map { lexicon.codeLines[$0 - 1] }.joined(separator: "\n") }
        return result
    }

    func addBindings(to symbols: inout [Symbol], lexicon: SourceLexicon, language: Language) {
        // Local bindings already live inside retained function bodies. Only
        // module/type bindings need separate dependency retention.
        var functionEnds: [Int] = []
        var bindingEnd = 0
        var declarationLines = Set(symbols.map(\.line))
        var symbolAtLine: [Int: [Symbol]] = [:]
        for sym in symbols { symbolAtLine[sym.line, default: []].append(sym) }
        for i in lexicon.lines.indices {
            functionEnds.removeAll { $0 < i + 1 }
            for sym in symbolAtLine[i + 1] ?? [] where sym.kind == .function || sym.kind == .method {
                functionEnds.append(sym.endLine)
            }
            guard i + 1 > bindingEnd, functionEnds.isEmpty, !declarationLines.contains(i + 1),
                  let name = Self.bindingName(lexicon.codeLines[i], language: language) else { continue }
            bindingEnd = language == .csharp ? Self.csharpMemberEnd(lexicon, start: i) : lexicon.declarationEnd(start: i)
            // Keyword arguments and object fields inside an initializer are
            // not additional module variables with those same names.
            symbols.append(Symbol(name: name, kind: .variable, line: i + 1, endLine: bindingEnd))
            declarationLines.insert(i + 1)
        }

    }

    // MARK: - Helpers

    /// Decorators are executable parts of Python declarations. Keep symbol
    /// locations at `def`/`class` for navigation while extending slice ranges.
    private func declarationPrefixes(_ lexicon: SourceLexicon, language: Language) -> [Int: Int] {
        guard language == .python else { return [:] }
        var result: [Int: Int] = [:], first: Int?, indentation = "", i = 0
        while i < lexicon.codeLines.count {
            let line = lexicon.codeLines[i], trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { i += 1; continue }
            let prefix = String(line.prefix { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix("@") {
                if first == nil || prefix != indentation { first = i + 1; indentation = prefix }
                i = lexicon.declarationEnd(start: i)
                continue
            }
            if let start = first, prefix == indentation,
               trimmed.hasPrefix("def ") || trimmed.hasPrefix("async def ") || trimmed.hasPrefix("class ") {
                result[i + 1] = start
            }
            first = nil; i += 1
        }
        return result
    }

    static func matches(_ symbol: Symbol, terms: [String]) -> Bool {
        let words = TextTokens.subwords(of: symbol.name)
        for term in terms {
            if words.contains(term) { return true }
            if term.count >= 3, words.contains(where: { $0.contains(term) }) { return true }
        }
        return false
    }

    /// Every word of a compound name appears among the query terms.
    private static func isSpelledOut(_ symbol: Symbol, terms: [String]) -> Bool {
        let words = TextTokens.subwords(of: symbol.name)
        return words.count > 1 && words.allSatisfy { word in terms.contains { word == $0 || ($0.count >= 3 && word.contains($0)) } }
    }

    private static let swiftBinding = CompiledRegex(#"^\s*(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*(?:(?:public|private(?:\(set\))?|fileprivate|internal|package|static|class|lazy|final|nonisolated\(unsafe\)|nonisolated|weak|unowned|override)\s+)*(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\b"#)
    private static let pythonBinding = CompiledRegex(#"^\s*([A-Za-z_][A-Za-z0-9_]*+)\s*+(?::[^=]++)?="#)
    private static let pythonAnnotation = CompiledRegex(#"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*:\s*[^=\s]+"#)
    private static let goReceiver = try! NSRegularExpression(pattern: #"^\s*func\s*\(\s*(?:([A-Za-z_]\w*)\s+)?\*?\s*([A-Za-z_]\w*)(?:\s*\[[^\]]+\])?\s*\)\s*\w+"#)
    private static let quotedAnnotation = try! NSRegularExpression(pattern: #"\b([A-Za-z_]\w*)\s*(:)\s*(["'])([A-Za-z_]\w*)\3"#)
    private static let typedReceiver = try! NSRegularExpression(pattern: #"\b([A-Za-z_$][A-Za-z0-9_$]*)\s*:\s*([A-Za-z_$][A-Za-z0-9_$]*)\b"#)

    /// Read a quoted forward annotation only if its colon is live code.
    /// Masking preserves UTF-8 offsets even for non-ASCII text before it.
    private func quotedPythonReceivers(of type: String, in range: Range<Int>, lexicon: SourceLexicon) -> Set<String> {
        var receivers = Set<String>()
        for i in range where lexicon.literalLines.contains(i + 1) {
            let source = lexicon.lines[i]
            let text = source as NSString
            for match in Self.quotedAnnotation.matches(in: source, range: NSRange(location: 0, length: text.length)) {
                guard text.substring(with: match.range(at: 4)) == type,
                      let colon = Range(match.range(at: 2), in: source)?.lowerBound else { continue }
                let offset = source.utf8.distance(from: source.startIndex, to: colon)
                let masked = lexicon.codeLines[i].utf8
                if masked[masked.index(masked.startIndex, offsetBy: offset)] == 58 {
                    receivers.insert(text.substring(with: match.range(at: 1)))
                }
            }
        }
        return receivers
    }

    /// A C# field, constant, event or property: modifiers, a type, then the
    /// name followed by `=`, `;`, `{` or `=>`, or alone at the end of the line
    /// when an Allman-style accessor block follows. Statements such as
    /// `return x;` or `throw e;` start with a keyword and are not members.
    private static let csharpMember = CompiledRegex(#"^\s*(?:\[[^\]]*\]\s*)*(?:(?:public|private|protected|internal|static|readonly|const|volatile|new|required|override|virtual|abstract|sealed|unsafe|extern|event|file)\s+)*(?!(?:return|throw|await|yield|using|namespace|goto|else|case|break|continue|class|struct|interface|enum|record|delegate|operator|implicit|explicit|lock|if|while|for|foreach|switch|catch|do|fixed)\b)[A-Za-z_][A-Za-z0-9_.]*(?:<[^;=()]*>)?(?:\[[\s,]*\])*\??\s+([A-Za-z_@][A-Za-z0-9_]*)\s*(?:=|;|\{|$)"#)

    /// The last line of a C# member: its declaration, or the accessor block
    /// that opens on the next line (`int Count` / `{` / `get { … }` / `}`).
    private static func csharpMemberEnd(_ lexicon: SourceLexicon, start: Int) -> Int {
        let lines = lexicon.codeLines
        let tail = lines[start].trimmingCharacters(in: .whitespaces)
        guard !tail.contains("=") && !tail.contains(";") && !tail.contains("{") else { return lexicon.declarationEnd(start: start) }
        var next = start + 1
        while next < lines.count && lines[next].trimmingCharacters(in: .whitespaces).isEmpty { next += 1 }
        guard next < lines.count, lines[next].trimmingCharacters(in: .whitespaces).hasPrefix("{") else { return start + 1 }
        var depth = 0
        for i in next..<lines.count {
            for c in lines[i].utf8 {
                if c == 123 { depth += 1 }
                if c == 125 { depth -= 1; if depth == 0 { return i + 1 } }
            }
        }
        return start + 1
    }

    private static func bindingName(_ line: String, language: Language) -> String? {
        switch language.scriptHost {
        case .csharp: return csharpMember.firstCaptured(in: line)
        case .swift: return swiftBinding.firstCaptured(in: line)
        case .python: return pythonBinding.firstCaptured(in: line) ?? pythonAnnotation.firstCaptured(in: line)
        case .typescript, .javascript: return HeuristicParser.boundValuePattern.firstCaptured(in: line)
        default: return nil
        }
    }

    private static func commentPrefix(for language: Language) -> String {
        switch language {
        case .python, .ruby: return "#"
        default: return "//"
        }
    }
}
