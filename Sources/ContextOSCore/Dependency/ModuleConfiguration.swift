import Foundation

/// Root import settings: tsconfig/jsconfig `baseUrl`/`paths` and the go.mod
/// module path. Parsing is pure; the platform adapter supplies bounded,
/// no-follow reads. Anything unparseable leaves resolution as without it.
struct ModuleConfiguration: Sendable, Equatable {
    struct PathAlias: Sendable, Equatable {
        var key: String
        /// Project-relative patterns; at most one `*`.
        var targets: [String]
    }

    /// Project-relative directory ("" is the root).
    var baseURL: String?
    var aliases: [PathAlias] = []
    var goModule: String?

    static let none = ModuleConfiguration()
    static let maximumBytes = 256 * 1024
    static let typeScriptFiles = ["tsconfig.json", "jsconfig.json"]

    /// TypeScript precedence: an exact key, else the wildcard key with the
    /// longest prefix. Nil when no alias applies to `module`.
    func aliasTargets(for module: String) -> [String]? {
        if let exact = aliases.first(where: { !$0.key.contains("*") && $0.key == module }) { return exact.targets }
        var best: (length: Int, targets: [String])?
        for alias in aliases {
            guard let star = alias.key.firstIndex(of: "*") else { continue }
            let prefix = alias.key[..<star], suffix = alias.key[alias.key.index(after: star)...]
            guard module.count >= prefix.count + suffix.count, module.hasPrefix(prefix), module.hasSuffix(suffix),
                  prefix.count > (best?.length ?? -1) else { continue }
            let capture = String(module.dropFirst(prefix.count).dropLast(suffix.count))
            best = (prefix.count, alias.targets.map { $0.replacingOccurrences(of: "*", with: capture) })
        }
        return best?.targets
    }

    /// `compilerOptions.baseUrl` and `paths` from JSONC (comments, trailing commas).
    static func typeScript(_ data: Data) -> ModuleConfiguration? {
        guard data.count <= maximumBytes,
              let object = try? JSONSerialization.jsonObject(with: Data(jsonWithoutComments(Array(data)))),
              let root = object as? [String: Any] else { return nil }
        var configuration = ModuleConfiguration()
        guard let options = root["compilerOptions"] as? [String: Any] else { return configuration }
        if let base = options["baseUrl"] as? String {
            // An absolute or out-of-root baseUrl cannot name project files.
            guard let normalized = normalize(base) else { return ModuleConfiguration() }
            configuration.baseURL = normalized
        }
        // `paths` targets are relative to baseUrl, else to the config's directory.
        for (key, value) in (options["paths"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard key.filter({ $0 == "*" }).count <= 1, let list = value as? [String] else { continue }
            let targets = list.filter { $0.filter { $0 == "*" }.count <= 1 }
                .compactMap { normalize($0, in: configuration.baseURL ?? "") }
            if !targets.isEmpty { configuration.aliases.append(PathAlias(key: key, targets: targets)) }
        }
        return configuration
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
