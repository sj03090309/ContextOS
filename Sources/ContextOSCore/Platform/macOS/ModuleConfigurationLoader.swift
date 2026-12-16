import Foundation

extension ModuleConfiguration {
    /// Reads only indexed root config files, bounded, through the no-follow
    /// access layer. A missing or unparseable file contributes nothing.
    static func load(access: ProjectFileAccess, indexed: (String) -> Bool) -> ModuleConfiguration {
        loadScopes(access: access, paths: typeScriptFiles + ["go.mod"], indexed: indexed).root
    }

    /// The configuration of every indexed tsconfig/jsconfig and go.mod, by the
    /// directory it governs. A source file uses the nearest one above it, as a
    /// monorepo's packages each have their own. A tsconfig's relative
    /// `extends` chain is followed through indexed files only, at most
    /// `maximumExtends` deep. Bounded to `maximumScopes` files of each kind.
    static func loadScopes(access: ProjectFileAccess, paths: [String], indexed: (String) -> Bool) -> ModuleScopes {
        var scopes = ModuleScopes()
        let names = Set(typeScriptFiles + ["go.mod"])
        let candidates = paths.filter { names.contains(($0 as NSString).lastPathComponent) && indexed($0) }
            // Shallow first so the bound keeps the configs that govern the most files.
            .sorted { ($0.split(separator: "/").count, $0) < ($1.split(separator: "/").count, $1) }
        var layers: [String: TypeScriptLayer?] = [:]
        func layer(_ path: String) -> TypeScriptLayer? {
            if let known = layers[path] { return known }
            let directory = (path as NSString).deletingLastPathComponent
            let parsed = indexed(path) ? (try? access.read(path, maximumBytes: maximumBytes)).flatMap { TypeScriptLayer($0, directory: directory) } : nil
            layers[path] = parsed
            return parsed
        }
        var typeScriptCount = 0, goCount = 0
        for path in candidates {
            let directory = (path as NSString).deletingLastPathComponent
            let name = (path as NSString).lastPathComponent
            if name == "go.mod" {
                guard goCount < maximumScopes, scopes.goModules[directory] == nil,
                      let data = try? access.read(path, maximumBytes: maximumBytes),
                      let text = String(data: data, encoding: .utf8), let module = goModule(text) else { continue }
                scopes.goModules[directory] = module
                goCount += 1
                continue
            }
            // tsconfig.json wins over jsconfig.json in the same directory.
            guard typeScriptCount < maximumScopes, scopes.typeScript[directory] == nil, let own = layer(path) else { continue }
            guard !own.invalid else { scopes.typeScript[directory] = ModuleConfiguration(); typeScriptCount += 1; continue }
            var parents: [TypeScriptLayer] = []
            var visited: Set<String> = [path]
            var next = own.extends.last.flatMap { extendsPath($0, from: own.directory) }
            while let target = next, parents.count < maximumExtends, visited.insert(target).inserted, let parent = layer(target), !parent.invalid {
                parents.append(parent)
                next = parent.extends.last.flatMap { extendsPath($0, from: parent.directory) }
            }
            scopes.typeScript[directory] = own.resolved(over: parents)
            typeScriptCount += 1
        }
        scopes.workspaces = loadWorkspaces(access: access, paths: paths, indexed: indexed)
        return scopes
    }

    /// Packages selected by the root `package.json` `workspaces` and
    /// `pnpm-workspace.yaml` `packages`, read from their indexed manifests,
    /// at most `WorkspacePackages.maximumPackages`, shallow first.
    static func loadWorkspaces(access: ProjectFileAccess, paths: [String], indexed: (String) -> Bool) -> WorkspacePackages {
        func read(_ path: String) -> Data? {
            indexed(path) ? try? access.read(path, maximumBytes: maximumBytes) : nil
        }
        var globs = read("package.json").flatMap(WorkspacePackages.patterns(packageJSON:)) ?? []
        if let data = read("pnpm-workspace.yaml"), let text = String(data: data, encoding: .utf8) {
            globs += WorkspacePackages.patterns(pnpmWorkspace: text)
        }
        guard !globs.isEmpty else { return WorkspacePackages() }
        let manifests = paths.filter { $0.hasSuffix("/package.json") && indexed($0) }.map { ($0 as NSString).deletingLastPathComponent }
        let directories = WorkspacePackages.directories(matching: globs, among: manifests)
            .sorted { ($0.split(separator: "/").count, $0) < ($1.split(separator: "/").count, $1) }
            .prefix(WorkspacePackages.maximumPackages)
        var result = WorkspacePackages()
        for directory in directories {
            guard let data = read(directory + "/package.json"),
                  let (name, package) = WorkspacePackages.manifest(data, directory: directory) else { continue }
            if result.ambiguous.contains(name) { continue }
            if result.byName[name] != nil {
                result.byName[name] = nil
                result.ambiguous.insert(name)
            } else {
                result.byName[name] = package
            }
        }
        return result
    }

    static let maximumScopes = 64
    static let maximumExtends = 8

    /// A relative `extends` as a project-relative file; `.json` is implied.
    private static func extendsPath(_ value: String, from directory: String) -> String? {
        guard let path = normalize(value, in: directory), !path.isEmpty else { return nil }
        return path.hasSuffix(".json") ? path : path + ".json"
    }
}
