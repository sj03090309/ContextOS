import Foundation

/// Resolves source-level references against indexed, allowed project files.
/// Relative imports use their actual directory, never a project-wide stem hit.
final class SourceDependencyResolver {
    struct Resolution {
        var files: [String: Set<String>] = [:]
        var issues: [String] = []
    }

    let files: [String: IndexedFile]
    // The project's tsconfig/jsconfig/go.mod files are read at most once per resolver.
    // Ranking may have read them already for the same query.
    private lazy var modules = ProjectModuleResolver(paths: Array(files.keys), scopes: preloadedScopes ?? access.map { access in
        ModuleConfiguration.loadScopes(access: access, paths: Array(files.keys)) { self.files[$0] != nil }
    } ?? ModuleScopes())
    private let preloadedScopes: ModuleScopes?
    let store: IndexStore
    let access: ProjectFileAccess?
    let wantsTests: Bool

    init(files: [String: IndexedFile], store: IndexStore, access: ProjectFileAccess? = nil,
         moduleScopes: ModuleScopes? = nil, wantsTests: Bool) {
        self.files = files; self.store = store; self.access = access; self.wantsTests = wantsTests
        preloadedScopes = moduleScopes
    }

    // Statements are read from the masked text, where a string is `0` and
    // comments are blank; `literal` then reads the string from the source.
    private static let jsFrom = try! NSRegularExpression(pattern: #"^\s*(import|export)\b\s*(?:type\b(?!\s*(?:,|from\s*0)))?\s*([\s\S]*?)\s*\bfrom\s*(0)"#)
    private static let commonJS = try! NSRegularExpression(pattern: #"(?:^\s*(?:const|let|var)\s+|,\s*)(\{[^{}]*\}|[A-Za-z_$][A-Za-z0-9_$]*)\s*=\s*(require)\s*\(\s*(0)\s*\)\s*(?:\.\s*([A-Za-z_$][A-Za-z0-9_$]*))?"#)
    private static let requireCall = try! NSRegularExpression(pattern: #"(?<![.\w$])(require)\s*\(\s*(0\s*\))?"#)
    private static let pythonFrom = try! NSRegularExpression(pattern: #"^\s*from\s+([.A-Za-z_][.A-Za-z0-9_]*)\s+import\b\s*([\s\S]+)"#)
    private static let pythonImport = try! NSRegularExpression(pattern: #"^\s*import\s+([\s\S]+)"#)
    private static let goBinding = try! NSRegularExpression(pattern: #"^\s*(?:var|const)\b"#)
    private static let member = try! NSRegularExpression(pattern: #"\b[A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)+"#)
    private static let call = try! NSRegularExpression(pattern: #"\b([A-Za-z_$][A-Za-z0-9_$]*)\s*(?:<[^;\n{}]*>)?\s*\("#)
    private static let goAlias = try! NSRegularExpression(pattern: #"([A-Za-z_.][A-Za-z0-9_]*)\s+""#)
    private static let typedValue = try! NSRegularExpression(pattern: #"\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*([A-Za-z_][A-Za-z0-9_]*)|=\s*(?:try[?!]?\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\()"#)

    private static let signatureStart = try! NSRegularExpression(pattern: #"\b(?:func\s+[A-Za-z_][A-Za-z0-9_]*(?:<[^>{}]*>)?|init[?!]?|subscript)\s*\("#)
    private static let parameter = try! NSRegularExpression(pattern: #"^\s*(?:[A-Za-z_][A-Za-z0-9_]*\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(?:(?:inout|borrowing|consuming|any|some)\s+)*([A-Za-z_][A-Za-z0-9_]*)"#)

    /// Bind only declaration parameters, not argument labels at call sites.
    /// Balanced signatures avoid confusing closure/tuple parameter types with
    /// the end of a declaration. Ambiguous receiver names stay unresolved.
    private func parameterTypes(_ code: String) -> [String: Set<String>] {
        let text = code as NSString
        var aliases: [String: Set<String>] = [:]
        for match in Self.signatureStart.matches(in: code, range: NSRange(location: 0, length: text.length)) {
            var depth = 1, brackets = 0, angles = 0, start = NSMaxRange(match.range), i = start
            while i < text.length && depth > 0 {
                let c = text.character(at: i)
                if c == 40 { depth += 1 }
                if c == 41 { depth -= 1 }
                if c == 91 { brackets += 1 }
                if c == 93 { brackets -= 1 }
                if c == 60 { angles += 1 }
                if c == 62 && angles > 0 { angles -= 1 }
                if depth == 0 || (c == 44 && depth == 1 && brackets == 0 && angles == 0) {
                    if let parts = captures(Self.parameter, text.substring(with: NSRange(location: start, length: i - start))) {
                        aliases[parts[0], default: []].insert(parts[1])
                    }
                    start = i + 1
                }
                i += 1
            }
        }
        return aliases
    }

    private func captures(_ regex: NSRegularExpression, _ text: String) -> [String]? {
        let string = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: string.length)) else { return nil }
        return (1..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? "" : string.substring(with: match.range(at: $0)) }
    }

    /// What the text of a slice says by itself, before anything is looked up.
    /// The same document is resolved again for each request merged into it
    /// and for the compact retry, usually over the same lines.
    private struct CodeFacts {
        /// Identifiers outside import statements.
        var identifiers: Set<String>
        /// `a.b.c` chains: each prefix and the member that follows it.
        var members: [String: Set<String>]
    }

    /// Swift-only readings of the same text, made the first time a Swift file needs them.
    private struct SwiftCodeFacts {
        /// Called names in source order, without `receiver.name(` calls.
        var callNames: [String]
        /// Declared or constructed types per local name.
        var aliases: [String: Set<String>]
    }

    private func codeFacts(_ code: String) -> CodeFacts {
        var depth = 0
        let activeCode = code.components(separatedBy: "\n").filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isImport = trimmed.hasPrefix("import ") || trimmed.hasPrefix("from ")
            let skip = isImport || depth > 0
            if skip {
                for c in line.utf8 {
                    if c == 123 || c == 40 { depth += 1 }
                    if c == 125 || c == 41 { depth -= 1 }
                }
            }
            return !skip
        }.joined(separator: "\n")
        let text = code as NSString
        var members: [String: Set<String>] = [:]
        for match in Self.member.matches(in: code, range: NSRange(location: 0, length: text.length)) {
            let parts = text.substring(with: match.range).split(separator: ".").map(String.init)
            for i in 1..<parts.count { members[parts[..<i].joined(separator: "."), default: []].insert(parts[i]) }
        }
        return CodeFacts(identifiers: SourceLexicon.identifiers(activeCode), members: members)
    }

    private func swiftCodeFacts(_ code: String) -> SwiftCodeFacts {
        let text = code as NSString
        var callNames: [String] = []
        for match in Self.call.matches(in: code, range: NSRange(location: 0, length: text.length)) {
            let range = match.range(at: 1)
            if range.location > 0 && text.substring(with: NSRange(location: range.location - 1, length: 1)) == "." { continue }
            callNames.append(text.substring(with: range))
        }
        // Track straightforward local/property type annotations and
        // constructor bindings. Do not guess the type of arbitrary values.
        var aliases = parameterTypes(code)
        for match in Self.typedValue.matches(in: code, range: NSRange(location: 0, length: text.length)) {
            let typeRange = match.range(at: 2).location == NSNotFound ? match.range(at: 3) : match.range(at: 2)
            aliases[text.substring(with: match.range(at: 1)), default: []].insert(text.substring(with: typeRange))
        }
        return SwiftCodeFacts(callNames: callNames, aliases: aliases)
    }

    /// Consecutive lines of one import, masked: up to the line that closes its
    /// brackets and is not continued. `end` is the line after the last one.
    private func statement(at start: Int, in lexicon: SourceLexicon, python: Bool) -> (masked: String, end: Int) {
        var lines: [String] = [], depth = 0
        for index in start..<lexicon.codeLines.count {
            let line = lexicon.codeLines[index]
            // A bracket left open while typing must not swallow the next import.
            if index > start, depth > 0, ["import ", "from ", "export ", "const ", "def ", "class "].contains(where: line.hasPrefix) {
                return (lines.joined(separator: "\n"), index)
            }
            lines.append(line)
            for c in line.utf8 {
                if c == 40 || c == 123 { depth += 1 }
                if c == 41 || c == 125 { depth -= 1 }
            }
            guard depth <= 0 else { continue }
            let tail = line.trimmingCharacters(in: .whitespaces)
            if python {
                if !tail.hasSuffix("\\") { return (lines.joined(separator: "\n"), index + 1) }
                continue
            }
            let next = lexicon.codeLines[(index + 1)...].lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
            let isOpen = tail.isEmpty || [",", "from", "import", "*", " as", " type"].contains(where: tail.hasSuffix)
            if !isOpen && !next.hasPrefix("from") && !(next.hasPrefix("{") && !tail.contains("}")) || tail.hasSuffix(";") {
                return (lines.joined(separator: "\n"), index + 1)
            }
        }
        return (lines.joined(separator: "\n"), lexicon.codeLines.count)
    }

    /// The string whose opening quote is at `offset` of a statement masked
    /// from line `start`: masking keeps every byte's position.
    private func literal(at offset: Int, of masked: String, start: Int, in lexicon: SourceLexicon) -> String? {
        let before = (masked as NSString).substring(to: offset).components(separatedBy: "\n")
        let line = start + before.count - 1, column = before[before.count - 1].utf8.count
        guard lexicon.lines.indices.contains(line) else { return nil }
        let bytes = Array(lexicon.lines[line].utf8)
        guard column < bytes.count, bytes[column] == 34 || bytes[column] == 39,
              let end = bytes[(column + 1)...].firstIndex(of: bytes[column]) else { return nil }
        return String(decoding: bytes[(column + 1)..<end], as: UTF8.self)
    }

    /// `a, b as c`, `type T, x as y`, `{ a: b, c = 1 }` as (exported, local) names.
    private func bindings(_ list: String, commonJS: Bool = false) -> [(remote: String, local: String)] {
        list.split { ",{}()".contains($0) }.compactMap { item in
            if commonJS {
                let names = (item.split(separator: "=", maxSplits: 1).first ?? "").split(separator: ":")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                guard let remote = names.first, let local = names.last, !remote.isEmpty else { return nil }
                return (remote, local)
            }
            var words = item.split { $0.isWhitespace || $0 == ";" }.map(String.init)
            // `import { type Token }` names Token; `{ type as kind }` names `type`.
            if words.count > 1, words[0] == "type", words[1] != "as" { words.removeFirst() }
            guard let remote = words.first else { return nil }
            return (remote, words.count > 2 && words[1] == "as" ? words[2] : remote)
        }
    }

    /// The names `path` can hand to an importer: its own, those it re-exports
    /// by name, and those of the files it re-exports whole.
    private func exports(_ name: String, from path: String, sources: (String) -> CodeSlicer.PreparedSource?,
                         availableNames: (String) -> Set<String>, visited: inout Set<String>) -> Bool {
        guard visited.count < 32, visited.insert(path).inserted else { return false }
        if availableNames(path).contains(name) { return true }
        guard let lexicon = sources(path)?.lexicon else { return false }
        var index = 0
        while index < lexicon.codeLines.count {
            let line = lexicon.codeLines[index].trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("export") else { index += 1; continue }
            let (masked, end) = statement(at: index, in: lexicon, python: false)
            defer { index = end }
            let text = masked as NSString
            guard let match = Self.jsFrom.firstMatch(in: masked, range: NSRange(location: 0, length: text.length)),
                  text.substring(with: match.range(at: 2)) == "*" else {
                // Anything else names what it exports, before its value or body.
                let rest = line.dropFirst("export".count).drop { $0 == " " }
                let named = rest.hasPrefix("{") ? masked[...]
                    : ["const ", "let ", "var "].contains(where: rest.hasPrefix) ? masked.prefix { $0 != "=" }
                    : masked.prefix { !"{(=".contains($0) }
                if SourceLexicon.identifiers(String(named)).contains(name) { return true }
                continue
            }
            if let module = literal(at: match.range(at: 3).location, of: masked, start: index, in: lexicon),
               let target = resolveModule(module, from: path, language: .typescript),
               exports(name, from: target, sources: sources, availableNames: availableNames, visited: &visited) { return true }
        }
        return false
    }

    /// `var ErrNotFound = …` and `const ( Limit = 1 )` are not indexed as
    /// definitions: find the package files that declare `name` at file scope.
    private func goValueFiles(_ name: String, in files: [String], sources: (String) -> CodeSlicer.PreparedSource?) -> [String] {
        files.filter { path in
            guard (self.files[path]?.byteSize ?? 0) <= 256 * 1024,
                  let data = try? access?.read(path, maximumBytes: 256 * 1024),
                  data.range(of: Data(name.utf8)) != nil, let lexicon = sources(path)?.lexicon else { return false }
            var depth = 0, inGroup = false
            for line in lexicon.codeLines {
                let declares = Self.goBinding.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
                if depth == 0 { inGroup = declares }
                if (depth == 0 && declares) || (depth == 1 && inGroup) {
                    // Names come before the type and the `=`.
                    let left = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)[0]
                    if left.split(separator: ",").contains(where: { part in
                        part.split { $0.isWhitespace || $0 == "(" }.first { $0 != "var" && $0 != "const" }.map(String.init) == name
                    }) { return true }
                }
                for c in line.utf8 {
                    if c == 40 || c == 123 { depth += 1 }
                    if c == 41 || c == 125 { depth -= 1 }
                }
            }
            return false
        }
    }

    /// `sources` gives a file's prepared text within the delivery's read limit.
    func resolve(path: String, document: CodeSlicer.PreparedSource, code: String, requested: Set<String>,
                 sources: (String) -> CodeSlicer.PreparedSource? = { _ in nil },
                 availableNames: (String) -> Set<String>) throws -> Resolution {
        guard !code.isEmpty else { return Resolution() }
        let facts: CodeFacts = document.derived.value(forCode: code) { codeFacts(code) }
        let used = facts.identifiers.union(requested)
        var members = facts.members
        var result = Resolution()
        var bound = Set<String>()
        let isPython = document.language == .python
        func isLocal(_ module: String) -> Bool {
            module.hasPrefix(".") || module.hasPrefix("@/") || module.hasPrefix("~/")
                || modules.isLocal(module, language: document.language, from: path)
        }
        func add(_ module: String, names: Set<String>) {
            if let target = resolveModule(module, from: path, language: document.language) {
                // Data files and styles are not implementations; a file that
                // imports itself is already here.
                if target != path && files[target]?.language.isCode == true { result.files[target, default: []].formUnion(names) }
            } else if isLocal(module) && (isPython || !ProjectModuleResolver.isAsset(module)) {
                result.issues.append("로컬 의존 파일 확인 필요: \(path) → \(module)")
            }
        }

        if document.language.scriptHost == .typescript || document.language == .javascript || isPython {
            let lexicon = document.lexicon
            var starPaths: [String] = [], hasOpenStar = false
            var reexported = Set<String>()
            var index = 0
            while index < lexicon.codeLines.count {
                let start = index
                let masked = lexicon.codeLines[start].trimmingCharacters(in: .whitespaces)
                index += 1
                let keyword = String(masked.prefix { $0.isLetter })
                if isPython {
                    guard keyword == "import" || keyword == "from" else { continue }
                    let found = statement(at: start, in: lexicon, python: true)
                    index = found.end
                    let statement = found.masked.prefix { $0 != ";" }.replacingOccurrences(of: "\\\n", with: " \n")
                    if let values = captures(Self.pythonFrom, statement) {
                        let module = values[0]
                        for binding in bindings(values[1]) {
                            bound.insert(binding.local)
                            if binding.remote == "*" {
                                // Wildcards can export imported names and dynamic __all__ values.
                                // Keep the module intact and follow its re-exports instead of
                                // guessing that the local declaration index is the export list.
                                add(module, names: ["*"])
                                continue
                            }
                            guard used.contains(binding.local) || requested.contains("*") else { continue }
                            let package = resolveModule(module, from: path, language: .python)
                            if let submodule = resolveModule(module + (module.hasSuffix(".") ? "" : ".") + binding.remote,
                                                             from: path, language: .python), submodule != package {
                                if let fields = members[binding.local] {
                                    if submodule != path { result.files[submodule, default: []].formUnion(fields) }
                                    continue
                                }
                                // Passed on as a value: the submodule, unless
                                // the package gives that name to something else.
                                let mentions = package.flatMap { $0 == path ? nil : sources($0) }
                                    .map { SourceLexicon.identifiers($0.lexicon.codeLines.joined(separator: "\n")).contains(binding.remote) } ?? false
                                if !mentions {
                                    if submodule != path { result.files[submodule, default: []].insert("*") }
                                    continue
                                }
                            } else if package == path, !document.parsed.symbols.contains(where: { $0.name == binding.remote }) {
                                result.issues.append("로컬 의존 파일 확인 필요: \(path) → \(module)\(module.hasSuffix(".") ? "" : ".")\(binding.remote)")
                            }
                            add(module, names: [binding.remote])
                        }
                    } else if let values = captures(Self.pythonImport, statement) {
                        for binding in bindings(values[0]) {
                            bound.insert(binding.local)
                            if let fields = members[binding.local] { add(binding.remote, names: fields) }
                            else if requested.contains("*") { add(binding.remote, names: ["*"]) }
                        }
                    }
                    continue
                }
                if ["const", "let", "var"].contains(keyword) {
                    // Parse only real declarations, not require-like text in comments/literals.
                    let end = min(lexicon.declarationEnd(start: start), lexicon.codeLines.count)
                    let statement = lexicon.codeLines[start..<end].joined(separator: "\n")
                    guard statement.contains("require") else { continue }
                    let text = statement as NSString, whole = NSRange(location: 0, length: text.length)
                    func value(_ match: NSTextCheckingResult, _ group: Int) -> String {
                        match.range(at: group).location == NSNotFound ? "" : text.substring(with: match.range(at: group))
                    }
                    var bindingCalls = Set<Int>()
                    for match in Self.commonJS.matches(in: statement, range: whole) {
                        bindingCalls.insert(match.range(at: 2).location)
                        guard let module = literal(at: match.range(at: 3).location, of: statement, start: start, in: lexicon) else { continue }
                        let binding = value(match, 1), member = value(match, 4)
                        if binding.hasPrefix("{") {
                            for item in bindings(binding, commonJS: true) where used.contains(item.local) { add(module, names: [item.remote]) }
                        } else if used.contains(binding) {
                            if !member.isEmpty { add(module, names: [member]) }
                            else if let fields = members[binding], !fields.isEmpty { add(module, names: fields) }
                            else { add(module, names: ["default"]) }
                        }
                    }
                    // Any other call loads something this reading cannot bind,
                    // unless it names an installed package or sits in a
                    // declaration of its own further down.
                    let unread = Self.requireCall.matches(in: statement, range: whole).contains { match in
                        guard !bindingCalls.contains(match.range(at: 1).location) else { return false }
                        let line = text.substring(to: match.range.location).components(separatedBy: "\n")
                        let ownLine = (line[line.count - 1] as NSString).trimmingCharacters(in: .whitespaces)
                        if line.count > 1 && ["const ", "let ", "var "].contains(where: ownLine.hasPrefix) { return false }
                        guard match.range(at: 2).location != NSNotFound,
                              let module = literal(at: match.range(at: 2).location, of: statement, start: start, in: lexicon) else { return true }
                        return isLocal(module)
                    }
                    if unread {
                        let lhs = String(statement.split(separator: "=", maxSplits: 1).first ?? "")
                        if !SourceLexicon.identifiers(lhs).subtracting(["const", "let", "var"]).isDisjoint(with: used) {
                            result.issues.append("동적 CommonJS 의존 구현 확인 필요: \(path)")
                        }
                    }
                    continue
                }
                guard keyword == "import" || keyword == "export" else { continue }
                let rest = masked.dropFirst(keyword.count).drop { $0 == " " || $0 == "\t" }
                let isExport = keyword == "export"
                // `import(`, `import.meta` and `export const …` bind no import.
                if isExport ? !(rest.hasPrefix("{") || rest.hasPrefix("*") || rest.hasPrefix("type ") || rest.hasPrefix("type{"))
                    : rest.hasPrefix("(") || rest.hasPrefix(".") { continue }
                let found = statement(at: start, in: lexicon, python: false)
                index = found.end
                let text = found.masked as NSString
                guard let match = Self.jsFrom.firstMatch(in: found.masked, range: NSRange(location: 0, length: text.length)),
                      let module = literal(at: match.range(at: 3).location, of: found.masked, start: start, in: lexicon) else { continue }
                let list = text.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                if list == "*" {
                    guard isExport, !requested.isEmpty else { continue }
                    if requested.contains("*") { add(module, names: requested) }
                    else if let target = resolveModule(module, from: path, language: document.language) {
                        if target != path && files[target]?.language.isCode == true { starPaths.append(target) }
                    } else { hasOpenStar = true; add(module, names: requested) }
                } else if list.hasPrefix("*") {
                    // `* as name`
                    guard let local = list.split(whereSeparator: \.isWhitespace).last.map(String.init) else { continue }
                    bound.insert(local)
                    if let fields = members[local] { add(module, names: fields) }
                } else {
                    var named = list
                    if let brace = list.firstIndex(where: { $0 == "{" || $0 == "*" }), list[..<brace].contains(",") {
                        let local = list[..<brace].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
                        bound.insert(local)
                        if used.contains(local) { add(module, names: ["default"]) }
                        named = String(list[brace...])
                        if named.hasPrefix("*"), let space = named.split(whereSeparator: \.isWhitespace).last.map(String.init) {
                            bound.insert(space)
                            if let fields = members[space] { add(module, names: fields) }
                            continue
                        }
                    }
                    for binding in bindings(named) {
                        bound.insert(binding.local)
                        if isExport { reexported.insert(binding.local) }
                        if isExport ? requested.contains(binding.local) : used.contains(binding.local) {
                            add(module, names: [named.contains("{") ? binding.remote : "default"])
                        }
                    }
                }
            }
            // `export *` offers every name of its target. Only the targets that
            // have a requested name are its implementation.
            if !starPaths.isEmpty {
                let own = Set(document.parsed.symbols.map(\.name)).union(reexported).union(["default"])
                for name in requested.subtracting(own).sorted() {
                    var found = false
                    for target in starPaths {
                        var visited: Set<String> = [path]
                        guard exports(name, from: target, sources: sources, availableNames: availableNames, visited: &visited) else { continue }
                        result.files[target, default: []].insert(name)
                        found = true
                    }
                    if !found && !hasOpenStar && !availableNames(path).contains(name) {
                        result.issues.append("로컬 의존 파일 확인 필요: \(path) → \(name)")
                    }
                }
            }
        }

        // A Go import names a package directory. `pkg.Name` resolves to the
        // package file that declares Name; never another directory's file.
        if document.language == .go {
            var uses: [(module: String, package: (directory: String, files: [String]), names: Set<String>)] = []
            for edge in document.parsed.imports {
                guard let package = modules.goPackage(edge.module, from: path), document.lexicon.lines.indices.contains(edge.line - 1) else { continue }
                let alias = captures(Self.goAlias, document.lexicon.lines[edge.line - 1])?.first.flatMap { $0 == "import" ? nil : $0 }
                if alias == "_" { continue }
                if alias == "." {
                    if !package.files.isEmpty { result.issues.append("로컬 의존 파일 확인 필요: \(path) → \(edge.module)") }
                    continue
                }
                let local = alias ?? String(edge.module.split(separator: "/").last ?? "")
                bound.insert(local)
                if let names = members[local], !names.isEmpty { uses.append((edge.module, package, names)) }
            }
            let definitions = try store.definitions(named: uses.reduce(into: Set<String>()) { $0.formUnion($1.names) })
            for use in uses {
                for name in use.names.sorted() {
                    let declared = Set(definitions.filter { definition in
                        definition.name == name && files[definition.path]?.language == .go
                            && (definition.path as NSString).deletingLastPathComponent == use.package.directory
                            && (wantsTests || !Self.isTest(definition.path))
                    }.map(\.path)).filter { availableNames($0).contains(name) }
                    if declared.count == 1, let target = declared.first { result.files[target, default: []].insert(name) }
                    else if declared.count > 1 { result.issues.append("동명 의존 구현 확인 필요: \(name) (\(declared.sorted().joined(separator: ", ")))") }
                    else if use.package.files.count == 1 { result.files[use.package.files[0], default: []].insert(name) }
                    else if case let values = goValueFiles(name, in: use.package.files, sources: sources), values.count == 1 {
                        result.files[values[0], default: []].insert(name)
                    } else { result.issues.append("로컬 의존 파일 확인 필요: \(path) → \(use.module).\(name)") }
                }
            }
        }

        // Swift files in a module do not import one another. Resolve unique
        // free calls and explicit `Type.member` uses using targeted index lookups.
        if document.language == .swift {
            let local = Set(document.parsed.symbols.map(\.name))
            let swift: SwiftCodeFacts = document.derived.value(forCode: code) { swiftCodeFacts(code) }
            var calls = Set<String>()
            for name in swift.callNames where !local.contains(name) && !bound.contains(name) { calls.insert(name) }
            // `self.format()` may be declared in another file's extension.
            let ownMembers = (members["self"] ?? []).union(members["Self"] ?? []).subtracting(local)
            // The types this file declares or extends, and what they inherit.
            let ownTypes = document.parsed.symbols.filter { $0.kind == .type && document.lexicon.codeLines.indices.contains($0.line - 1) }
                .reduce(into: Set<String>()) { types, symbol in
                    let header = document.lexicon.codeLines[symbol.line - 1].prefix { $0 != "{" }
                    types.formUnion(SourceLexicon.identifiers(String(header)))
                }
            let aliases = swift.aliases
            let ambiguous = aliases.filter { alias, types in
                types.count > 1 && !(members[alias] ?? []).union(members["self." + alias] ?? []).isEmpty
            }
            for (alias, types) in aliases where types.count == 1 {
                if let type = types.first {
                    let fields = (members[alias] ?? []).union(members["self." + alias] ?? [])
                    members[type, default: []].formUnion(fields)
                }
            }
            let qualifiers = Set(members.keys.filter { !$0.contains(".") && !local.contains($0) })
            let sourceParts = path.split(separator: "/")
            let targetPrefix = files["Package.swift"] != nil && sourceParts.count > 2 && sourceParts[0] == "Sources" ? "Sources/\(sourceParts[1])/" : nil
            let importedTargets = Set(document.parsed.imports.map { "Sources/" + $0.module + "/" })
            let ambiguousTypes = Set(ambiguous.values.flatMap { $0 })
            let definitions = try store.definitions(named: calls.union(qualifiers).union(ambiguousTypes).union(ownMembers))
                .filter { definition in
                    definition.path != path && files[definition.path]?.language == .swift
                        && (wantsTests || !Self.isTest(definition.path))
                        && (targetPrefix == nil || definition.path.hasPrefix(targetPrefix!) || importedTargets.contains(where: { definition.path.hasPrefix($0) }))
                }
            for (alias, types) in ambiguous.sorted(by: { $0.key < $1.key }) {
                if definitions.contains(where: { $0.kind == .type && types.contains($0.name) }) {
                    result.issues.append("동명 수신자 타입 확인 필요: \(path)#\(alias) (\(types.sorted().joined(separator: ", ")))")
                }
            }
            for name in calls.union(qualifiers).union(ownMembers).sorted() {
                let matches = definitions.filter { $0.name == name }
                let typePaths = Set(matches.filter { $0.kind == .type }.map(\.path))
                if !typePaths.isEmpty {
                    for target in typePaths.sorted() {
                        let declared = availableNames(target)
                        var wanted = Set((members[name] ?? []).map { name + "." + $0 })
                        if calls.contains(name) { wanted.insert(name + ".init") }
                        let actual = wanted.intersection(declared)
                        if !actual.isEmpty { result.files[target, default: []].formUnion(actual) }
                    }
                } else {
                    // A free function, or a member of this file's own types.
                    let free = calls.contains(name) || qualifiers.contains(name)
                    var wanted: [String: Set<String>] = [:]
                    for target in Set(matches.map(\.path)) {
                        let declared = availableNames(target)
                        let members = ownTypes.map { $0 + "." + name }.filter(declared.contains)
                        if !members.isEmpty { wanted[target] = Set(members) }
                        else if free && declared.contains(name) { wanted[target] = [name] }
                    }
                    let paths = wanted.keys
                    if paths.count == 1, let target = paths.first { result.files[target, default: []].formUnion(wanted[target]!) }
                    else if paths.count > 1 { result.issues.append("동명 의존 구현 확인 필요: \(name) (\(paths.sorted().joined(separator: ", ")))") }
                }
            }
        }
        return result
    }

    private func resolveModule(_ module: String, from path: String, language: Language) -> String? {
        modules.resolve(module, from: path, language: language)
    }

    /// Test files by folder (`Tests/`, `AppUITests/`, `__tests__/`) or by a
    /// name only a test has. `SpeedTest.swift` and `TestRunner.swift` among
    /// the sources are not tests.
    static func isTest(_ path: String) -> Bool {
        var parts = path.split(separator: "/").map(String.init)
        guard let name = parts.popLast()?.lowercased() else { return false }
        if parts.contains(where: { folder in
            ["test", "tests", "spec", "specs", "__tests__"].contains(folder.lowercased()) || TextTokens.subwords(of: folder).last == "tests"
        }) { return true }
        return name.hasSuffix("tests.swift") || name.hasSuffix("_test.go") || name.hasPrefix("test_")
            || name.contains(".test.") || name.contains(".spec.")
    }
}
