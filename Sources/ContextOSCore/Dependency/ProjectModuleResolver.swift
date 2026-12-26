import Foundation

/// Shared by ranking and delivery so an import cannot name different files in
/// the plan and the actual body. Only indexed project-relative paths resolve.
struct ProjectModuleResolver {
    let paths: Set<String>
    let stems: [String: [String]]
    /// The root configuration, used where no nested config governs a file.
    let configuration: ModuleConfiguration
    /// Nested tsconfig/jsconfig and go.mod files by directory.
    let scopes: ModuleScopes
    /// Non-test `.go` files per directory, only when a go.mod names a module.
    private let goFiles: [String: [String]]
    init(paths: [String], configuration: ModuleConfiguration = .none, scopes: ModuleScopes = ModuleScopes()) {
        self.paths = Set(paths)
        var root = configuration
        if let own = scopes.typeScript[""] { root = own; root.goModule = configuration.goModule }
        if let module = scopes.goModules[""] { root.goModule = module }
        self.configuration = root
        self.scopes = scopes
        var byStem: [String: [String]] = [:]
        for path in paths { byStem[PathResolution.stem(of: path).lowercased(), default: []].append(path) }
        stems = byStem
        var packages: [String: [String]] = [:]
        if root.goModule != nil || !scopes.goModules.isEmpty {
            for path in paths.sorted() where path.hasSuffix(".go") && !path.hasSuffix("_test.go") && !SensitiveFilePolicy.isSensitivePath(path) {
                packages[(path as NSString).deletingLastPathComponent, default: []].append(path)
            }
        }
        goFiles = packages
    }

    func resolve(_ module: String, from path: String, language: Language) -> String? {
        let language = language.scriptHost
        switch language {
        case .python, .typescript, .javascript: return resolveScript(module, from: path, language: language)
        case .java, .kotlin: return resolveQualified(module)
        case .rust: return resolveRust(module, from: path)
        case .go where goModule(for: path) != nil:
            // A package is a directory; only a single-file package names one file.
            guard let files = goPackage(module, from: path)?.files, files.count == 1 else { return nil }
            return files[0]
        case .scala: return resolveQualified(module)
        case .c, .cpp, .objectiveC, .php, .ruby, .dart: return resolveIncluded(module, from: path, language: language)
        // Swift, C# and Go without a go.mod name modules, not files. A file
        // that only shares the name is not what they import.
        default: return nil
        }
    }

    /// `#include "a/b.h"`, `require_relative 'x'`, `import 'x.dart'`: a path
    /// from the importing file's directory, else from a directory above it or
    /// the conventional include folder there.
    private func resolveIncluded(_ module: String, from path: String, language: Language) -> String? {
        guard !module.contains(":") else { return nil } // `dart:core`, `package:http/http.dart`
        var name = module
        // PHP's `__DIR__ . '/x.php'` starts at the importing file's directory.
        if name.hasPrefix("/") {
            guard language == .php else { return nil }
            name.removeFirst()
        }
        if language == .ruby && !name.hasSuffix(".rb") { name += ".rb" }
        let relative = name.split(separator: "/").map(String.init)
        let ancestors = Self.ancestors(of: path)
        var bases = [ancestors[0]]
        if relative.first != "." && relative.first != ".." {
            let folder = language == .ruby ? "lib" : language == .php || language == .dart ? nil : "include"
            for directory in ancestors {
                bases.append(directory)
                if let folder { bases.append(Self.join(directory, folder)) }
            }
        }
        for base in bases {
            if let candidate = normalize(base.split(separator: "/").map(String.init) + relative), allowed(candidate) { return candidate }
        }
        return nil
    }

    private static func join(_ directory: String, _ name: String) -> String {
        directory.isEmpty ? name : name.isEmpty ? directory : directory + "/" + name
    }

    /// The package directory and its files for an import inside the go.mod
    /// module. Nil for standard-library and third-party imports.
    /// `path` is the importing file; its nearest go.mod decides the module,
    /// and package directories are relative to that go.mod. Without a path the
    /// root go.mod is used.
    func goPackage(_ module: String, from path: String? = nil) -> (directory: String, files: [String])? {
        guard let (scope, root) = goModule(for: path), module == root || module.hasPrefix(root + "/") else { return nil }
        let inner = String(module.dropFirst(root.count).drop { $0 == "/" })
        let directory = [scope, inner].filter { !$0.isEmpty }.joined(separator: "/")
        return (directory, goFiles[directory] ?? [])
    }

    /// The go.mod governing `path` and its directory: the nearest one above it.
    private func goModule(for path: String?) -> (directory: String, module: String)? {
        if let path {
            for directory in Self.ancestors(of: path) {
                // "" marks a go.mod that could not be read: its files are not the parent module's.
                if let module = scopes.goModules[directory] { return module.isEmpty ? nil : (directory, module) }
            }
        }
        return configuration.goModule.map { ("", $0) }
    }

    /// The tsconfig/jsconfig governing `path`: the nearest one above it.
    func scriptConfiguration(for path: String?) -> ModuleConfiguration {
        scriptScope(for: path).configuration
    }

    private func scriptScope(for path: String?) -> (directory: String, configuration: ModuleConfiguration) {
        if let path {
            for directory in Self.ancestors(of: path) where !directory.isEmpty {
                if let nested = scopes.typeScript[directory] { return (directory, nested) }
            }
        }
        return ("", configuration)
    }

    /// Directories containing `path`, nearest first, ending with "".
    private static func ancestors(of path: String) -> [String] {
        var parts = path.split(separator: "/").dropLast().map(String.init)
        var result: [String] = []
        while !parts.isEmpty { result.append(parts.joined(separator: "/")); parts.removeLast() }
        result.append("")
        return result
    }

    /// A configured or module-local specifier: failing to resolve it means
    /// missing context, not an external package.
    func isLocal(_ module: String, language: Language, from path: String? = nil) -> Bool {
        switch language.scriptHost {
        case .typescript, .javascript: return isLocalScript(Self.withoutQuery(module), from: path)
        case .go: return goPackage(module, from: path) != nil
        case .rust: return ["crate::", "self::", "super::"].contains(where: module.hasPrefix)
        default: return false
        }
    }

    private func isLocalScript(_ module: String, from path: String?) -> Bool {
        if scopes.workspaces.package(for: module) != nil { return true }
        let (directory, configuration) = scriptScope(for: path)
        let manifests = Self.ancestors(of: path ?? "").compactMap { scopes.packages[$0] }
        // `#name` is a key of the package's own `imports` map.
        if module.hasPrefix("#"), manifests.contains(where: { $0.declaresImport(module) }) { return true }
        let isInstalled = manifests.contains { $0.isInstalled(module) }
        if configuration.isUnresolvable(module) { return !isInstalled }
        // A bare `*` key matches every package name, so it says nothing by
        // itself; neither does an alias into node_modules or one that also
        // covers an installed package (`@company/*`).
        if let match = configuration.alias(for: module) {
            return match.key != "*" && !isInstalled
                && !match.targets.allSatisfy { $0.split(separator: "/").contains("node_modules") }
        }
        guard scopes.incompleteTypeScript.contains(directory), !isInstalled else { return false }
        // Part of this config could not be read. A name only an alias can
        // have, or one a config above declares, is a file we failed to find.
        if module.hasPrefix("$") { return !["$app/", "$env/", "$service-worker"].contains(where: module.hasPrefix) }
        if module.hasPrefix("#") {
            let root = module.split(separator: "/").first.map(String.init) ?? module
            return !["#app", "#imports", "#components", "#build", "#head"].contains(root) // Nuxt's virtual modules
        }
        return Self.ancestors(of: directory + "/x").contains { above in
            guard let alias = (above.isEmpty ? self.configuration : scopes.typeScript[above])?.alias(for: module) else { return false }
            return alias.key != "*"
        }
    }

    /// Vite's `./worker?worker` and `./schema.sql?raw` name the file before `?`.
    static func withoutQuery(_ module: String) -> String {
        module.firstIndex(of: "?").map { String(module[..<$0]) } ?? module
    }

    /// An import of an image, font, style sheet or data file: never code, and
    /// usually not indexed, so not finding it does not mean code is missing.
    static func isAsset(_ module: String) -> Bool {
        let name = withoutQuery(module).split(separator: "/").last ?? ""
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return assetExtensions.contains(name[name.index(after: dot)...].lowercased())
    }

    private static let assetExtensions: Set<String> = [
        "svg", "png", "jpg", "jpeg", "gif", "webp", "avif", "ico", "bmp", "pdf",
        "mp4", "webm", "mov", "mp3", "wav", "ogg", "ttf", "otf", "woff", "woff2", "eot", "wasm",
        "css", "scss", "sass", "less", "styl", "json", "json5", "yaml", "yml", "csv", "xml",
        "txt", "md", "mdx", "html", "graphql", "gql", "glsl", "sql"
    ]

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
        if language == .python { return resolvePython(module, from: path) }
        let module = Self.withoutQuery(module)
        let directory = path.split(separator: "/").dropLast().map(String.init)
        var bases: [String] = []
        if module.hasPrefix(".") {
            guard let base = normalize(directory + module.split(separator: "/").map(String.init)) else { return nil }
            bases = [base]
        } else {
            // tsconfig/jsconfig `paths`, then `baseUrl`, then the root. A bare
            // name none of them places is a package, whatever files share it.
            let configuration = scriptConfiguration(for: path)
            guard !configuration.isUnresolvable(module) else { return nil }
            var aliased = false
            if let match = configuration.alias(for: module) {
                aliased = match.key != "*"
                bases += match.targets.compactMap { normalize($0.split(separator: "/").map(String.init)) }
            }
            // A monorepo package by its `package.json` name (`@scope/pkg`).
            if let targets = scopes.workspaces.targets(for: module) {
                aliased = true
                bases += targets
            }
            if let baseURL = configuration.baseURL, let base = normalize((baseURL + "/" + module).split(separator: "/").map(String.init)) {
                bases.append(base)
            }
            if !aliased && module.contains("/") { bases.append(module) }
        }
        for base in bases {
            var candidates = Self.scriptExtensions.map { base + "." + $0 }
            candidates += Self.scriptExtensions.map { base + "/index." + $0 }
            // ESM TypeScript imports the emitted name: `./a.js` is `a.ts`.
            for (emitted, sources) in Self.emittedExtensions where base.hasSuffix(emitted) {
                candidates += sources.map { String(base.dropLast(emitted.count)) + $0 }
            }
            candidates += Self.declarationExtensions.flatMap { [base + "." + $0, base + "/index." + $0] }
            // A name without an extension is a module before it is a file of that name.
            if base.split(separator: "/").last?.contains(".") == true { candidates.insert(base, at: 0) } else { candidates.append(base) }
            if let match = candidates.first(where: allowed) { return match }
        }
        return nil
    }

    /// Relative imports name a directory. Absolute ones start at an import
    /// root: a directory above the importing file that is not itself a
    /// package, or a `src` folder there. Anything else is an installed or
    /// standard-library module, even when some project file shares its name.
    private func resolvePython(_ module: String, from path: String) -> String? {
        let dots = module.prefix(while: { $0 == "." }).count
        let suffix = module.dropFirst(dots).replacingOccurrences(of: ".", with: "/")
        func file(_ base: String) -> String? {
            // `from . import x` is the package itself, not a file beside it.
            let candidates = (suffix.isEmpty ? [] : [base + ".py"]) + [Self.join(base, "__init__.py")]
                + (suffix.isEmpty ? [] : [base + ".pyi"]) + [Self.join(base, "__init__.pyi")]
            return candidates.first(where: allowed)
        }
        let ancestors = Self.ancestors(of: path)
        if dots > 0 {
            guard dots <= ancestors.count else { return nil }
            return file(Self.join(ancestors[dots - 1], suffix))
        }
        guard let first = suffix.split(separator: "/").first.map(String.init) else { return nil }
        var roots = ["", "src"]
        if !Self.pythonStandardLibrary.contains(first) {
            // A directory holding `__init__.py` is on no import path itself.
            let outside = ancestors.filter { !paths.contains(Self.join($0, "__init__.py")) }
            // `from app.db import x` inside `backend/app/` means that `app`.
            let around = ancestors.dropLast().filter { ($0 as NSString).lastPathComponent == first }
                .map { ($0 as NSString).deletingLastPathComponent }.filter(outside.contains)
            roots = around + [""] + outside + ["src"] + outside.map { Self.join($0, "src") }
        }
        var seen = Set<String>()
        for root in roots where seen.insert(root).inserted {
            if let match = file(Self.join(root, suffix)) { return match }
        }
        return nil
    }

    /// Top-level names of `sys.stdlib_module_names`, without private ones.
    private static let pythonStandardLibrary = Set("""
        abc antigravity argparse array ast asyncio atexit base64 bdb binascii bisect builtins bz2 cProfile calendar cgi cgitb \
        cmath cmd code codecs codeop collections colorsys compileall concurrent configparser contextlib contextvars copy \
        copyreg csv ctypes curses dataclasses datetime dbm decimal difflib dis distutils doctest email encodings ensurepip enum \
        errno faulthandler fcntl filecmp fileinput fnmatch fractions ftplib functools gc getopt getpass gettext glob \
        graphlib grp gzip hashlib heapq hmac html http idlelib imaplib imp importlib inspect io ipaddress itertools json \
        keyword linecache locale logging lzma mailbox marshal math mimetypes mmap modulefinder multiprocessing netrc \
        ntpath numbers opcode operator optparse os pathlib pdb pickle pickletools pkgutil platform plistlib poplib posix \
        posixpath pprint profile pstats pty pwd py_compile pyclbr pydoc queue quopri random re readline reprlib resource \
        rlcompleter runpy sched secrets select selectors shelve shlex shutil signal site smtplib socket socketserver \
        sqlite3 ssl stat statistics string stringprep struct subprocess symtable sys sysconfig syslog tabnanny tarfile \
        tempfile termios textwrap this threading time timeit tkinter token tokenize tomllib trace traceback tracemalloc \
        tty turtle types typing unicodedata unittest urllib uuid venv warnings wave weakref webbrowser wsgiref xml \
        xmlrpc zipapp zipfile zipimport zlib zoneinfo
        """.split(separator: " ").map(String.init))

    static let scriptExtensions = ["ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs"]
    /// Tried last: a declaration file beside its implementation says less.
    static let declarationExtensions = ["d.ts", "d.mts", "d.cts"]
    static let emittedExtensions: [(String, [String])] = [
        (".js", [".ts", ".tsx", ".d.ts"]), (".jsx", [".tsx"]), (".mjs", [".mts", ".d.mts"]), (".cjs", [".cts", ".d.cts"])
    ]

    /// `com.foo.Bar` names a file ending in `com/foo/Bar.java`, `.kt` or
    /// `.scala`; a member/nested import falls back to its enclosing class.
    /// Wildcards, ambiguous suffixes and a class name without its package
    /// resolve to nothing.
    private func resolveQualified(_ module: String) -> String? {
        let parts = module.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1, !parts.contains(where: { $0.isEmpty || $0 == "*" }) else { return nil }
        for length in stride(from: parts.count, through: max(2, parts.count - 1), by: -1) {
            let suffix = parts[..<length].joined(separator: "/")
            let matches = (stems[parts[length - 1].lowercased()] ?? []).filter { candidate in
                allowed(candidate) && ["java", "kt", "scala"].contains { candidate == suffix + "." + $0 || candidate.hasSuffix("/" + suffix + "." + $0) }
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
        // So does no file that is a crate root itself (`src/bin/tool.rs`).
        let source = directory.lastIndex(of: "src")
        let binary = source.map { $0 + 1 < directory.count && directory[$0 + 1] == "bin" } ?? false
        let isBinaryRoot = binary && directory.count == source! + 2
        var moduleDirectory = isBinaryRoot || ["mod", "lib", "main"].contains(stem) ? directory : directory + [stem]
        var crateRoots = ["lib", "main"]
        var minimum = 1 // unprefixed: a child module, else an external crate
        switch segments[0] {
        case "crate":
            guard let source else { return nil }
            // `src/bin/tool.rs` and `src/bin/tool/main.rs` are crates of their own.
            moduleDirectory = binary ? Array(directory.prefix(source + 3)) : Array(directory[...source])
            if binary { crateRoots = isBinaryRoot ? [stem] : ["main"] }
            segments.removeFirst(); minimum = 0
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
            if length == 0 && (moduleDirectory.last == "src" || crateRoots.count == 1) { candidates += crateRoots.map { base + "/" + $0 + ".rs" } }
            let found = candidates.filter(allowed)
            if !found.isEmpty { return found.count == 1 ? found[0] : nil }
        }
        return nil
    }
}
