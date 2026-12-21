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

    private static let jsFrom = try! NSRegularExpression(pattern: #"^\s*(import|export)\s+([\s\S]*?)\s+from\s*['"]([^'"]+)['"]"#)
    private static let commonJS = try! NSRegularExpression(pattern: #"^\s*(?:const|let|var)\s+(\{[\s\S]*?\}|[A-Za-z_$][A-Za-z0-9_$]*)\s*=\s*require\s*\(\s*['"]([^'"\n]+)['"]\s*\)\s*(?:\.\s*([A-Za-z_$][A-Za-z0-9_$]*))?"#)
    private static let pythonFrom = try! NSRegularExpression(pattern: #"^\s*from\s+([.A-Za-z_][.A-Za-z0-9_]*)\s+import\s+([\s\S]+)"#)
    private static let pythonImport = try! NSRegularExpression(pattern: #"^\s*import\s+(.+)"#)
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

    func resolve(path: String, document: CodeSlicer.PreparedSource, code: String,
                 requested: Set<String>, availableNames: (String) -> Set<String>) throws -> Resolution {
        guard !code.isEmpty else { return Resolution() }
        let facts: CodeFacts = document.derived.value(forCode: code) { codeFacts(code) }
        let used = facts.identifiers.union(requested)
        var members = facts.members
        var result = Resolution()
        var bound = Set<String>()
        func add(_ module: String, names: Set<String>) {
            if let target = resolveModule(module, from: path, language: document.language), target != path {
                result.files[target, default: []].formUnion(names)
            } else if module.hasPrefix(".") || module.hasPrefix("@/") || module.hasPrefix("~/")
                        || modules.isLocal(module, language: document.language, from: path) {
                result.issues.append("로컬 의존 파일 확인 필요: \(path) → \(module)")
            }
        }
        func bindings(_ list: String, separator: String) -> [(remote: String, local: String)] {
            list.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
                .replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")
                .split(separator: ",").compactMap { item in
                    let words = item.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: separator)
                    let remote = words[0].trimmingCharacters(in: .whitespacesAndNewlines)
                    let local = (words.last ?? remote).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !remote.isEmpty else { return nil }
                    return (remote, local)
                }
        }

        if document.language.scriptHost == .typescript || document.language == .javascript || document.language == .python {
            let lines = document.lexicon.lines
            for index in lines.indices {
                let masked = document.lexicon.codeLines[index].trimmingCharacters(in: .whitespaces)
                let commonJSBinding = document.language != .python
                    && ["const ", "let ", "var "].contains(where: masked.hasPrefix)
                guard commonJSBinding || masked.hasPrefix("import ") || masked.hasPrefix("export ") || masked.hasPrefix("from ") else { continue }
                if masked.hasPrefix("export ") && !masked.hasPrefix("export {") && !masked.hasPrefix("export *") { continue }
                var statement = lines[index]
                // Multiline named imports are bounded independently of file size.
                if !commonJSBinding && !statement.contains("from") && (statement.contains("{") || statement.hasSuffix("(")) {
                    for next in (index + 1)..<min(lines.count, index + 32) {
                        statement += "\n" + lines[next]
                        if statement.contains("from") || lines[next].contains(")") { break }
                    }
                } else if document.language == .python && statement.contains("(") && !statement.contains(")") {
                    for next in (index + 1)..<min(lines.count, index + 32) {
                        statement += "\n" + lines[next]
                        if lines[next].contains(")") { break }
                    }
                }
                if commonJSBinding {
                    // Parse only real declarations, not require-like text in comments/literals.
                    let end = min(document.lexicon.declarationEnd(start: index), lines.count)
                    statement = lines[index..<end].joined(separator: "\n")
                    let maskedStatement = document.lexicon.codeLines[index..<end].joined(separator: "\n")
                    guard maskedStatement.contains("require") else { continue }
                    guard let values = captures(Self.commonJS, statement) else {
                        let lhs = String(maskedStatement.split(separator: "=", maxSplits: 1).first ?? "")
                        let names = SourceLexicon.identifiers(lhs).subtracting(["const", "let", "var"])
                        if !names.isDisjoint(with: used) {
                            result.issues.append("동적 CommonJS 의존 구현 확인 필요: \(path)")
                        }
                        continue
                    }
                    let binding = values[0], module = values[1], member = values[2]
                    if binding.hasPrefix("{") {
                        for item in bindings(binding, separator: ":") where used.contains(item.local) {
                            add(module, names: [item.remote])
                        }
                    } else if used.contains(binding) {
                        if !member.isEmpty { add(module, names: [member]) }
                        else if let fields = members[binding], !fields.isEmpty { add(module, names: fields) }
                        else { add(module, names: ["default"]) }
                    }
                } else if document.language == .python {
                    if let values = captures(Self.pythonFrom, statement) {
                        for binding in bindings(values[1], separator: " as ") {
                            bound.insert(binding.local)
                            if binding.remote == "*" {
                                // Wildcards can export imported names and dynamic __all__ values.
                                // Keep the module intact and follow its re-exports instead of
                                // guessing that the local declaration index is the export list.
                                add(values[0], names: ["*"])
                            } else if used.contains(binding.local) || requested.contains("*") {
                                if let submodule = resolveModule(values[0] + (values[0].hasSuffix(".") ? "" : ".") + binding.remote,
                                                                 from: path, language: .python), let fields = members[binding.local] {
                                    result.files[submodule, default: []].formUnion(fields)
                                } else { add(values[0], names: [binding.remote]) }
                            }
                        }
                    } else if let values = captures(Self.pythonImport, statement) {
                        for binding in bindings(values[0], separator: " as ") {
                            bound.insert(binding.local)
                            if let fields = members[binding.local] { add(binding.remote, names: fields) }
                            else if requested.contains("*") { add(binding.remote, names: ["*"]) }
                        }
                    }
                } else if let values = captures(Self.jsFrom, statement) {
                    let isExport = values[0] == "export"
                    let list = values[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if list == "*" {
                        if isExport && !requested.isEmpty { add(values[2], names: requested) }
                    } else if list.hasPrefix("* as ") {
                        let local = String(list.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                        bound.insert(local)
                        if let fields = members[local] { add(values[2], names: fields) }
                    } else {
                        var named = list
                        if let brace = list.firstIndex(of: "{"), list[..<brace].contains(",") {
                            let local = list[..<brace].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
                            bound.insert(local)
                            if used.contains(local) { add(values[2], names: ["default"]) }
                            named = String(list[brace...])
                        }
                        if named.hasPrefix("type ") { named = String(named.dropFirst(5)) }
                        for binding in bindings(named, separator: " as ") {
                            bound.insert(binding.local)
                            if isExport ? requested.contains(binding.local) : used.contains(binding.local) {
                                let remote = named.contains("{") ? binding.remote : "default"
                                add(values[2], names: [remote])
                            }
                        }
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
                    else { result.issues.append("로컬 의존 파일 확인 필요: \(path) → \(use.module).\(name)") }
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
            let definitions = try store.definitions(named: calls.union(qualifiers).union(ambiguousTypes))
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
            for name in calls.union(qualifiers).sorted() {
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
                    let paths = Set(matches.map(\.path)).filter { availableNames($0).contains(name) }
                    if paths.count == 1, let target = paths.first { result.files[target, default: []].insert(name) }
                    else if paths.count > 1 { result.issues.append("동명 의존 구현 확인 필요: \(name) (\(paths.sorted().joined(separator: ", ")))") }
                }
            }
        }
        return result
    }

    private func resolveModule(_ module: String, from path: String, language: Language) -> String? {
        modules.resolve(module, from: path, language: language)
    }

    static func isTest(_ path: String) -> Bool {
        let words = Set(TextTokens.subwords(of: path))
        return !words.isDisjoint(with: ["test", "tests", "spec", "specs"])
    }
}
