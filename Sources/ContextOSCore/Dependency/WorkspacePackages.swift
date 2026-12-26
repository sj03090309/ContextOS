import Foundation

/// A package of a JS/TS monorepo, as its `package.json` names it. Only the
/// root `package.json` `workspaces` and `pnpm-workspace.yaml` `packages`
/// decide which directories are packages. Parsing is pure; the platform
/// adapter supplies bounded, no-follow reads of indexed files.
struct WorkspacePackage: Sendable, Equatable {
    /// Project-relative package directory.
    var directory: String
    /// Project-relative entry points to try in order: the manifest's
    /// `exports`/`module`/`main`/`types`, then `src/index` and `index`.
    var entries: [String]
    /// `exports` subpaths (`./button`, `./*`) to project-relative targets.
    var subpaths: [(key: String, target: String)]
    /// The manifest has an `exports` field, whatever could be read from it.
    var hasExports = false

    static func == (lhs: WorkspacePackage, rhs: WorkspacePackage) -> Bool {
        lhs.directory == rhs.directory && lhs.entries == rhs.entries && lhs.hasExports == rhs.hasExports
            && lhs.subpaths.map(\.key) == rhs.subpaths.map(\.key) && lhs.subpaths.map(\.target) == rhs.subpaths.map(\.target)
    }
}

/// Workspace packages by `name`. A name two packages claim is kept only in
/// `ambiguous`: it is a local import that cannot be resolved without guessing.
struct WorkspacePackages: Sendable, Equatable {
    var byName: [String: WorkspacePackage] = [:]
    var ambiguous: Set<String> = []

    var isEmpty: Bool { byName.isEmpty && ambiguous.isEmpty }

    /// The package `module` names (`@scope/pkg` or `@scope/pkg/sub/path`) and
    /// the subpath after its name ("" for the package itself). Nil when no
    /// workspace package has that name.
    func package(for module: String) -> (name: String, package: WorkspacePackage?, subpath: String)? {
        let parts = module.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let nameLength = module.hasPrefix("@") ? 2 : 1
        guard parts.count >= nameLength, !parts[..<nameLength].contains(where: \.isEmpty) else { return nil }
        let name = parts[..<nameLength].joined(separator: "/")
        let subpath = parts[nameLength...].joined(separator: "/")
        if ambiguous.contains(name) { return (name, nil, subpath) }
        guard let package = byName[name] else { return nil }
        return (name, package, subpath)
    }

    /// Project-relative bases to try for `module`, most specific first. Empty
    /// for a workspace name that is ambiguous or whose subpath has no target.
    func targets(for module: String) -> [String]? {
        guard let (_, package, subpath) = package(for: module) else { return nil }
        guard let package else { return [] }
        if subpath.isEmpty { return package.entries }
        let key = "./" + subpath
        if let exact = package.subpaths.first(where: { $0.key == key }) { return [exact.target] }
        var best: (length: Int, target: String)?
        for entry in package.subpaths {
            let parts = entry.key.split(separator: "*", omittingEmptySubsequences: false)
            guard parts.count == 2, key.count >= parts[0].count + parts[1].count,
                  key.hasPrefix(parts[0]), key.hasSuffix(parts[1]), parts[0].count > (best?.length ?? -1) else { continue }
            let capture = String(key.dropFirst(parts[0].count).dropLast(parts[1].count))
            best = (parts[0].count, entry.target.replacingOccurrences(of: "*", with: capture))
        }
        if let best { return [best.target] }
        // With an `exports` map, anything it does not list is not importable.
        guard !package.hasExports else { return [] }
        return ModuleConfiguration.normalize(subpath, in: package.directory).map { [$0] } ?? []
    }

    static let maximumPackages = 128
    static let maximumGlobs = 256

    // MARK: - Parsing

    /// `workspaces` of a root `package.json`: an array of globs, or
    /// `{ "packages": [...] }` (Yarn). Nil when there is none.
    static func patterns(packageJSON data: Data) -> [String]? {
        guard data.count <= ModuleConfiguration.maximumBytes,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let list = root["workspaces"] as? [String] { return list }
        if let object = root["workspaces"] as? [String: Any], let list = object["packages"] as? [String] { return list }
        return nil
    }

    /// The `packages` list of `pnpm-workspace.yaml`, block (`- 'apps/*'`) or
    /// flow (`['apps/*']`) style. Anything else in the file is ignored.
    static func patterns(pnpmWorkspace text: String) -> [String] {
        func unquote(_ value: Substring) -> String {
            var item = value
            if let comment = item.range(of: " #") { item = item[..<comment.lowerBound] }
            return item.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        var result: [String] = [], inList = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let indented = raw.first == " " || raw.first == "\t" || line.hasPrefix("-")
            if !indented { inList = false }
            if !indented && line.hasPrefix("packages:") {
                let rest = line.dropFirst("packages:".count).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("[") {
                    let body = rest.dropFirst().prefix { $0 != "]" }
                    result += body.split(separator: ",").map(unquote).filter { !$0.isEmpty }
                } else { inList = rest.isEmpty }
                continue
            }
            if inList, line.hasPrefix("-") {
                let item = unquote(line.dropFirst())
                if !item.isEmpty { result.append(item) }
            }
        }
        return result
    }

    /// Package directories among `manifestDirectories` (directories holding an
    /// indexed `package.json`) that the globs select. A glob segment may use
    /// `*` within a name; a `**` segment spans any number of directories. A
    /// `!` glob removes what it matches. The root itself is never a package.
    static func directories(matching globs: [String], among manifestDirectories: [String]) -> [String] {
        func segments(_ glob: String) -> [String] {
            var value = glob.trimmingCharacters(in: .whitespaces)
            while value.hasPrefix("./") { value.removeFirst(2) }
            return value.split(separator: "/").map(String.init).filter { $0 != "." }
        }
        let globs = globs.prefix(maximumGlobs)
        let include = globs.filter { !$0.hasPrefix("!") }.map(segments).filter { !$0.isEmpty && !$0.contains("..") }
        let exclude = globs.filter { $0.hasPrefix("!") }.map { segments(String($0.dropFirst())) }
        return manifestDirectories.filter { directory in
            guard !directory.isEmpty else { return false }
            let parts = directory.split(separator: "/").map(String.init)
            return include.contains { matches($0, parts) } && !exclude.contains { matches($0, parts) }
        }.sorted()
    }

    /// Row by row over the glob, so repeated `**` cost no more than one:
    /// `reached[i]` says whether the glob so far can match the first `i` names.
    private static func matches(_ glob: [String], _ path: [String]) -> Bool {
        var reached = [true] + Array(repeating: false, count: path.count)
        for pattern in glob {
            if pattern == "**" {
                guard let first = reached.firstIndex(of: true) else { return false }
                for i in first...path.count { reached[i] = true }
                continue
            }
            var next = Array(repeating: false, count: path.count + 1)
            for i in path.indices where reached[i] { next[i + 1] = segment(pattern, matches: path[i]) }
            reached = next
        }
        return reached[path.count]
    }

    /// `*` matches any run of characters within one name; other glob syntax is literal.
    private static func segment(_ pattern: String, matches name: String) -> Bool {
        let pieces = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        guard pieces.count > 1 else { return pattern == name }
        let fixed = pieces.reduce(0) { $0 + $1.count }
        guard name.hasPrefix(pieces[0]), name.count >= fixed else { return false }
        var rest = Substring(name.dropFirst(pieces[0].count))
        for (index, piece) in pieces.enumerated().dropFirst() {
            if index == pieces.count - 1 { return rest.hasSuffix(piece) }
            guard let found = rest.range(of: piece) else { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }

    /// Conditions read from an `exports` object, in the order a source-reading
    /// tool prefers them. Other conditions (`node`, `browser`, …) are skipped.
    private static let conditions = ["source", "import", "module", "default", "require", "types"]

    /// A package's `name` and entry points from its `package.json` in `directory`.
    static func manifest(_ data: Data, directory: String) -> (name: String, package: WorkspacePackage)? {
        guard data.count <= ModuleConfiguration.maximumBytes,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let name = root["name"] as? String, !name.isEmpty, !name.contains(" ") else { return nil }
        func inside(_ value: String) -> String? {
            guard let path = ModuleConfiguration.normalize(value, in: directory),
                  path == directory || path.hasPrefix(directory + "/") else { return nil }
            return path
        }
        func target(_ value: Any?) -> String? {
            if let string = value as? String { return inside(string) }
            if let object = value as? [String: Any] {
                for condition in conditions { if let found = target(object[condition]) { return found } }
            }
            return nil
        }
        var entries: [String] = []
        var subpaths: [(key: String, target: String)] = []
        let exports = root["exports"]
        if let object = exports as? [String: Any], object.keys.contains(where: { $0.hasPrefix(".") }) {
            if let main = target(object["."]) { entries.append(main) }
            for key in object.keys.sorted() where key.hasPrefix("./") && key.filter({ $0 == "*" }).count <= 1 {
                if let found = target(object[key]), found.filter({ $0 == "*" }).count == key.filter({ $0 == "*" }).count {
                    subpaths.append((key, found))
                }
            }
        } else if let main = target(exports) {
            entries.append(main)
        }
        for key in ["module", "main", "types", "typings"] {
            if let value = root[key] as? String, let path = inside(value) { entries.append(path) }
        }
        let base = directory.isEmpty ? "" : directory + "/"
        entries += [base + "src/index", base + "index"]
        var seen = Set<String>()
        return (name, WorkspacePackage(directory: directory, entries: entries.filter { seen.insert($0).inserted }, subpaths: subpaths,
                                       hasExports: exports != nil && !(exports is NSNull)))
    }
}
