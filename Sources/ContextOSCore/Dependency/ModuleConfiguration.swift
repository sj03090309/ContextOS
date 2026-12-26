import Foundation

/// Root import settings: tsconfig/jsconfig `baseUrl`/`paths` and the go.mod
/// module path. Parsing is pure; the platform adapter supplies bounded,
/// no-follow reads. Anything unparseable leaves resolution as without it.
/// Nested configs by the project-relative directory they govern ("" is the root).
struct ModuleScopes: Sendable, Equatable {
    var typeScript: [String: ModuleConfiguration] = [:]
    var goModules: [String: String] = [:]
    /// JS/TS monorepo packages from the root workspace declaration.
    var workspaces = WorkspacePackages()
    /// Directories whose tsconfig, or a file it extends, could not be read:
    /// an alias may be missing from `typeScript` there.
    var incompleteTypeScript: Set<String> = []
    /// What each `package.json` says about import names, by its directory.
    var packages: [String: PackageNames] = [:]

    var root: ModuleConfiguration {
        var configuration = typeScript[""] ?? ModuleConfiguration()
        configuration.goModule = goModules[""]
        return configuration
    }
}

/// The import names a `package.json` settles: what it installs, which is not
/// project code, and its own `imports` map (`#internal/*`), which is.
struct PackageNames: Sendable, Equatable {
    var installed: Set<String> = []
    var imports: [String] = []

    init?(packageJSON data: Data) {
        guard data.count <= ModuleConfiguration.maximumBytes,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        for key in ["dependencies", "devDependencies", "peerDependencies", "optionalDependencies"] {
            for (name, version) in root[key] as? [String: Any] ?? [:] {
                // These point back into the repository.
                guard let version = version as? String, !["workspace:", "file:", "link:", "portal:"].contains(where: version.hasPrefix) else { continue }
                installed.insert(name)
            }
        }
        imports = (root["imports"] as? [String: Any] ?? [:]).keys.filter { $0.hasPrefix("#") }.sorted()
    }

    func isInstalled(_ module: String) -> Bool {
        installed.contains(module.split(separator: "/").prefix(module.hasPrefix("@") ? 2 : 1).joined(separator: "/"))
    }

    func declaresImport(_ module: String) -> Bool { ModuleConfiguration.bestKey(imports, for: module) != nil }
}

struct ModuleConfiguration: Sendable, Equatable {
    struct PathAlias: Sendable, Equatable {
        var key: String
        /// Project-relative patterns; at most one `*`.
        var targets: [String]
    }

    /// Project-relative directory ("" is the root).
    var baseURL: String?
    var aliases: [PathAlias] = []
    /// `paths` keys without a usable target: all of them outside the project,
    /// or referenced configs that disagree.
    var unresolvableKeys: [String] = []
    var goModule: String?

    static let none = ModuleConfiguration()
    static let maximumBytes = 256 * 1024
    static let typeScriptFiles = ["tsconfig.json", "jsconfig.json"]

    /// TypeScript precedence: an exact key, else the wildcard key with the
    /// longest prefix. Nil when no alias applies to `module`.
    func aliasTargets(for module: String) -> [String]? { alias(for: module)?.targets }

    /// The alias that applies to `module`, its targets with `*` filled in.
    func alias(for module: String) -> PathAlias? {
        guard let (index, capture) = Self.bestKey(aliases.map(\.key), for: module) else { return nil }
        let alias = aliases[index]
        return capture.map { capture in
            PathAlias(key: alias.key, targets: alias.targets.map { $0.replacingOccurrences(of: "*", with: capture) })
        } ?? alias
    }

    /// True when the key that applies to `module` is one whose targets were
    /// dropped: a project name, but not one that can be placed.
    func isUnresolvable(_ module: String) -> Bool {
        guard !unresolvableKeys.isEmpty,
              let (index, _) = Self.bestKey(aliases.map(\.key) + unresolvableKeys, for: module) else { return false }
        return index >= aliases.count
    }

    static func bestKey(_ keys: [String], for module: String) -> (index: Int, capture: String?)? {
        if let exact = keys.firstIndex(where: { !$0.contains("*") && $0 == module }) { return (exact, nil) }
        var best: (length: Int, index: Int, capture: String)?
        for (index, key) in keys.enumerated() {
            guard let star = key.firstIndex(of: "*") else { continue }
            let prefix = key[..<star], suffix = key[key.index(after: star)...]
            guard module.count >= prefix.count + suffix.count, module.hasPrefix(prefix), module.hasSuffix(suffix),
                  prefix.count > (best?.length ?? -1) else { continue }
            best = (prefix.count, index, String(module.dropFirst(prefix.count).dropLast(suffix.count)))
        }
        return best.map { ($0.index, $0.capture) }
    }

    /// `compilerOptions.baseUrl` and `paths` from JSONC (comments, trailing commas)
    /// of a config at the project root. `extends` is not followed here; see `TypeScriptLayer`.
    static func typeScript(_ data: Data) -> ModuleConfiguration? {
        guard let layer = TypeScriptLayer(data, directory: "") else { return nil }
        return layer.invalid ? ModuleConfiguration() : layer.resolved(over: [])
    }

    /// One tsconfig/jsconfig file as written, before `extends` is applied.
    struct TypeScriptLayer {
        /// Project-relative directory of the file.
        var directory: String
        /// `baseUrl`, already relative to the project root.
        var baseURL: String?
        /// `paths` as written: their targets depend on the effective baseUrl.
        var paths: [String: Any]?
        /// `extends` entries as written, in order: relative paths and package
        /// names (`@acme/tsconfig/base.json`). Later entries take precedence.
        var extends: [String] = []
        /// `references[].path` entries as written.
        var references: [String] = []
        /// An absolute or out-of-root `baseUrl` makes the whole config unusable.
        var invalid = false

        init?(_ data: Data, directory: String) {
            guard data.count <= ModuleConfiguration.maximumBytes,
                  let object = try? JSONSerialization.jsonObject(with: Data(ModuleConfiguration.jsonWithoutComments(Array(data)))),
                  let root = object as? [String: Any] else { return nil }
            self.directory = directory
            let declared: [String] = (root["extends"] as? String).map { [$0] } ?? (root["extends"] as? [String] ?? [])
            extends = declared.filter { !$0.isEmpty }
            references = (root["references"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["path"] as? String }
            guard let options = root["compilerOptions"] as? [String: Any] else { return }
            if let base = options["baseUrl"] as? String {
                guard let normalized = ModuleConfiguration.normalize(base, in: directory) else { invalid = true; return }
                baseURL = normalized
            }
            paths = options["paths"] as? [String: Any]
        }

        /// This layer over the layers it extends (nearest parent first): the
        /// nearest `baseUrl` and the nearest `paths` win, and `paths` targets
        /// are relative to the effective baseUrl, else to the directory of the
        /// config that declared them, as TypeScript resolves them.
        func resolved(over parents: [TypeScriptLayer]) -> ModuleConfiguration {
            let chain = [self] + parents
            var configuration = ModuleConfiguration()
            configuration.baseURL = chain.first { $0.baseURL != nil }?.baseURL
            guard let declaring = chain.first(where: { $0.paths != nil }), let paths = declaring.paths else { return configuration }
            let base = configuration.baseURL ?? declaring.directory
            for (key, value) in paths.sorted(by: { $0.key < $1.key }) {
                guard key.filter({ $0 == "*" }).count <= 1, let list = value as? [String] else { continue }
                let targets = list.filter { $0.filter { $0 == "*" }.count <= 1 }
                    .compactMap { ModuleConfiguration.normalize($0, in: base) }
                if !targets.isEmpty { configuration.aliases.append(PathAlias(key: key, targets: targets)) }
                else if key != "*" { configuration.unresolvableKeys.append(key) }
            }
            return configuration
        }
    }

    /// The configurations a solution-style tsconfig refers to in its own
    /// directory (Vite's `tsconfig.app.json` and `tsconfig.node.json`), as one.
    /// Which file a referenced config governs depends on its `include`, which
    /// is not read, so only what they agree on is kept: an alias declared with
    /// different targets, or differing baseUrls, resolve to nothing and the
    /// alias stays known as one that could not be placed.
    static func agreed(_ configurations: [ModuleConfiguration]) -> ModuleConfiguration {
        var result = ModuleConfiguration()
        let bases = Set(configurations.compactMap(\.baseURL))
        if bases.count == 1 { result.baseURL = bases.first }
        var targets: [String: [String]] = [:], conflicting = Set<String>(), order: [String] = []
        for alias in configurations.flatMap(\.aliases) {
            if let known = targets[alias.key] {
                if known != alias.targets { conflicting.insert(alias.key) }
            } else {
                targets[alias.key] = alias.targets
                order.append(alias.key)
            }
        }
        result.aliases = order.filter { !conflicting.contains($0) }.map { PathAlias(key: $0, targets: targets[$0]!) }
        result.unresolvableKeys = Set(configurations.flatMap(\.unresolvableKeys)).union(conflicting)
            .filter { key in !result.aliases.contains { $0.key == key } }.sorted()
        return result
    }

    /// The `module` directive of a go.mod file.
    static func goModule(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            var directive = line.trimmingCharacters(in: .whitespaces)
            if let comment = directive.range(of: "//") { directive = String(directive[..<comment.lowerBound]).trimmingCharacters(in: .whitespaces) }
            guard directive.hasPrefix("module"), directive.dropFirst(6).first?.isWhitespace == true else { continue }
            let path = directive.dropFirst(6).trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"`")))
            return path.isEmpty || path.contains(where: \.isWhitespace) ? nil : path
        }
        return nil
    }

    /// Project-relative and "/"-separated; nil when absolute or above the root.
    static func normalize(_ path: String, in base: String = "") -> String? {
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { return nil }
        var parts = base.split(separator: "/").map(String.init)
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { guard !parts.isEmpty else { return nil }; parts.removeLast() }
            else { parts.append(String(part)) }
        }
        return parts.joined(separator: "/")
    }

    /// Drops `//` and `/* */` comments, trailing commas and a BOM outside strings.
    static func jsonWithoutComments(_ input: [UInt8]) -> [UInt8] {
        let bytes = input.starts(with: [0xEF, 0xBB, 0xBF]) ? Array(input.dropFirst(3)) : input
        var stripped: [UInt8] = [], i = 0, inString = false
        stripped.reserveCapacity(bytes.count)
        while i < bytes.count {
            let c = bytes[i], next: UInt8 = i + 1 < bytes.count ? bytes[i + 1] : 0
            if inString {
                stripped.append(c)
                if c == 92 && i + 1 < bytes.count { stripped.append(next); i += 2; continue }
                if c == 34 { inString = false }
                i += 1
            } else if c == 47 && next == 47 {
                while i < bytes.count && bytes[i] != 10 { i += 1 }
            } else if c == 47 && next == 42 {
                i += 2
                while i < bytes.count && !(bytes[i] == 42 && i + 1 < bytes.count && bytes[i + 1] == 47) { i += 1 }
                i += 2
            } else {
                if c == 34 { inString = true }
                stripped.append(c); i += 1
            }
        }
        var output: [UInt8] = [], escaped = false
        output.reserveCapacity(stripped.count)
        inString = false
        for (index, c) in stripped.enumerated() {
            if inString {
                if escaped { escaped = false } else if c == 92 { escaped = true } else if c == 34 { inString = false }
            } else if c == 34 {
                inString = true
            } else if c == 44, let following = stripped[(index + 1)...].first(where: { $0 != 32 && $0 != 9 && $0 != 10 && $0 != 13 }),
                      following == 125 || following == 93 {
                continue
            }
            output.append(c)
        }
        return output
    }
}
