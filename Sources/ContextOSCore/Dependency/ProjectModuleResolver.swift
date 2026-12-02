import Foundation

/// Shared by ranking and delivery so an import cannot name different files in
/// the plan and the actual body. Only indexed project-relative paths resolve.
struct ProjectModuleResolver {
    let paths: Set<String>
    let stems: [String: [String]]
    let configuration: ModuleConfiguration
    /// Non-test `.go` files per directory, only when go.mod names the module.
    private let goFiles: [String: [String]]
    init(paths: [String], configuration: ModuleConfiguration = .none) {
        self.paths = Set(paths)
        self.configuration = configuration
        var byStem: [String: [String]] = [:]
        for path in paths { byStem[PathResolution.stem(of: path).lowercased(), default: []].append(path) }
        stems = byStem
        var packages: [String: [String]] = [:]
        if configuration.goModule != nil {
            for path in paths.sorted() where path.hasSuffix(".go") && !path.hasSuffix("_test.go") && !SensitiveFilePolicy.isSensitivePath(path) {
                packages[(path as NSString).deletingLastPathComponent, default: []].append(path)
            }
        }
        goFiles = packages
    }

    func resolve(_ module: String, from path: String, language: Language) -> String? {
        switch language {
        case .python, .typescript, .javascript: return resolveScript(module, from: path, language: language)
        case .java, .kotlin: return resolveQualified(module)
        case .rust: return resolveRust(module, from: path)
        case .go where configuration.goModule != nil:
            // A package is a directory; only a single-file package names one file.
            guard let files = goPackage(module)?.files, files.count == 1 else { return nil }
            return files[0]
        default:
            let matches = stems[PathResolution.moduleStem(module)] ?? []
            return matches.count == 1 ? matches.first : nil
        }
    }

    /// The package directory and its files for an import inside the go.mod
    /// module. Nil for standard-library and third-party imports.
    func goPackage(_ module: String) -> (directory: String, files: [String])? {
        guard let root = configuration.goModule, module == root || module.hasPrefix(root + "/") else { return nil }
        let directory = String(module.dropFirst(root.count).drop { $0 == "/" })
        return (directory, goFiles[directory] ?? [])
    }

    /// A configured or module-local specifier: failing to resolve it means
    /// missing context, not an external package.
    func isLocal(_ module: String, language: Language) -> Bool {
        switch language {
        case .typescript, .javascript: return configuration.aliasTargets(for: module) != nil
        case .go: return goPackage(module) != nil
        case .rust: return ["crate::", "self::", "super::"].contains(where: module.hasPrefix)
        default: return false
        }
    }

    private func normalize(_ parts: [String]) -> String? {
        var result: [String] = []
        for part in parts where !part.isEmpty && part != "." {
            if part == ".." { guard !result.isEmpty else { return nil }; result.removeLast() }
            else { result.append(part) }
        }
        return result.joined(separator: "/")
    }

    private func allowed(_ path: String) -> Bool { paths.contains(path) && !SensitiveFilePolicy.isSensitivePath(path) }

    private func resolveScript(_ module: String, from path: String, language: Language) -> String? {
        let directory = path.split(separator: "/").dropLast().map(String.init)
        var bases: [String] = []
        var aliased = false
        if language == .python {
            let dots = module.prefix(while: { $0 == "." }).count
            let suffix = module.dropFirst(dots).replacingOccurrences(of: ".", with: "/")
            if dots > 0 {
                guard dots - 1 <= directory.count else { return nil }
                bases = [(Array(directory.dropLast(dots - 1)) + [suffix]).filter { !$0.isEmpty }.joined(separator: "/")]
            } else { bases = [suffix, (directory + [suffix]).joined(separator: "/"), "src/" + suffix] } // src layout
        } else if module.hasPrefix(".") {
            guard let base = normalize(directory + module.split(separator: "/").map(String.init)) else { return nil }
            bases = [base]
        } else {
            // tsconfig/jsconfig `paths`, then `baseUrl`, then the root.
            if let targets = configuration.aliasTargets(for: module) {
                aliased = true
                bases += targets.compactMap { normalize($0.split(separator: "/").map(String.init)) }
            }
            if let baseURL = configuration.baseURL, let base = normalize((baseURL + "/" + module).split(separator: "/").map(String.init)) {
                bases.append(base)
            }
            bases.append(module)
        }
        for base in bases {
            var candidates = [base]
            if language == .python { candidates += [base + ".py", base + "/__init__.py"] }
            else {
                candidates += ["ts", "tsx", "js", "jsx"].map { base + "." + $0 }
                candidates += ["ts", "tsx", "js", "jsx"].map { base + "/index." + $0 }
                if base.hasSuffix(".js") { candidates += [String(base.dropLast(3)) + ".ts", String(base.dropLast(3)) + ".tsx"] }
            }
            if let match = candidates.first(where: allowed) { return match }
        }
        guard !aliased && !module.hasPrefix(".") && !module.contains("/") else { return nil }
        let stem = module.split(separator: ".").last.map(String.init) ?? module
        let matches = stems[stem.lowercased()] ?? []
        return matches.count == 1 ? matches.first : nil
    }

    /// `com.foo.Bar` names a file ending in `com/foo/Bar.java` or `.kt`; a
    /// member/nested import falls back to its enclosing class. Wildcards and
    /// ambiguous suffixes resolve to nothing.
    private func resolveQualified(_ module: String) -> String? {
        let parts = module.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !parts.contains(where: { $0.isEmpty || $0 == "*" }) else { return nil }
        for length in stride(from: parts.count, through: max(1, parts.count - 1), by: -1) {
            let suffix = parts[..<length].joined(separator: "/")
            let matches = (stems[parts[length - 1].lowercased()] ?? []).filter { candidate in
                allowed(candidate) && ["java", "kt"].contains { candidate == suffix + "." + $0 || candidate.hasSuffix("/" + suffix + "." + $0) }
            }
            if !matches.isEmpty { return matches.count == 1 ? matches[0] : nil }
        }
        return nil
    }

    /// `crate::`, `self::` and `super::` paths and `mod x;` declarations map to
    /// `a/b.rs` or `a/b/mod.rs` under the module's directory; the longest
    /// module prefix with a file wins. Both layouts present resolves to nothing.
    private func resolveRust(_ module: String, from path: String) -> String? {
        var segments = module.components(separatedBy: "::").filter { !$0.isEmpty }
        guard !segments.isEmpty else { return nil }
        let directory = path.split(separator: "/").dropLast().map(String.init)
        let stem = PathResolution.stem(of: path)
        // A non-mod.rs file owns the directory named after it (Rust 2018).
        var moduleDirectory = ["mod", "lib", "main"].contains(stem) ? directory : directory + [stem]
        var minimum = 1 // unprefixed: a child module, else an external crate
        switch segments[0] {
        case "crate":
            guard let source = directory.lastIndex(of: "src") else { return nil }
            moduleDirectory = Array(directory[...source]); segments.removeFirst(); minimum = 0
        case "self":
            segments.removeFirst(); minimum = 0
        case "super":
            while segments.first == "super" {
                guard !moduleDirectory.isEmpty else { return nil }
                moduleDirectory.removeLast(); segments.removeFirst()
            }
            minimum = 0
        default: break
        }
        // `use crate::{a, b}` names no single module file.
        guard segments.count >= max(minimum, module.hasSuffix("::") ? 1 : 0) else { return nil }
        for length in stride(from: segments.count, through: minimum, by: -1) {
            let base = (moduleDirectory + segments[..<length]).joined(separator: "/")
            var candidates = [base + ".rs", base + "/mod.rs"]
            if length == 0 && moduleDirectory.last == "src" { candidates += [base + "/lib.rs", base + "/main.rs"] }
            let found = candidates.filter(allowed)
            if !found.isEmpty { return found.count == 1 ? found[0] : nil }
        }
        return nil
    }
}
