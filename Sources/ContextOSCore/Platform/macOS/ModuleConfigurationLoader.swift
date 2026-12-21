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
        // Workspace packages first: a tsconfig may extend one by its name.
        scopes.workspaces = loadWorkspaces(access: access, paths: paths, indexed: indexed)
        /// The layers `start` extends, nearest first: the last `extends` entry
        /// and its own bases, then the entry before it, as TypeScript merges
        /// them. At most `maximumExtends` layers; a cycle is followed once.
        func bases(of start: TypeScriptLayer, at startPath: String) -> [TypeScriptLayer] {
            var result: [TypeScriptLayer] = []
            var visited: Set<String> = [startPath]
            func visit(_ current: TypeScriptLayer) {
                for entry in current.extends.reversed() {
                    guard result.count < maximumExtends,
                          let target = extendsPath(entry, from: current.directory, workspaces: scopes.workspaces),
                          visited.insert(target).inserted, let parent = layer(target), !parent.invalid else { continue }
                    result.append(parent)
                    visit(parent)
                }
            }
            visit(start)
            return result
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
            var configuration = own.resolved(over: bases(of: own, at: path))
            // A solution-style config (`"files": []` with `references`, as in
            // Vite's templates) leaves the aliases to the configs it refers to
            // beside it. Configs in other directories govern their own files.
            if configuration == ModuleConfiguration(), !own.references.isEmpty {
                var referenced: [ModuleConfiguration] = []
                for reference in own.references.prefix(maximumReferences) {
                    guard let target = normalize(reference, in: directory), target.hasSuffix(".json"), target != path,
                          (target as NSString).deletingLastPathComponent == directory,
                          let sibling = layer(target), !sibling.invalid else { continue }
                    referenced.append(sibling.resolved(over: bases(of: sibling, at: target)))
                }
                configuration = agreed(referenced)
            }
            scopes.typeScript[directory] = configuration
            typeScriptCount += 1
        }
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
    static let maximumReferences = 8

    /// An `extends` entry as a project-relative file; `.json` is implied. A
    /// package name resolves only to a workspace package of this project
    /// (`@acme/tsconfig` → its `tsconfig.json`, `@acme/tsconfig/base` → its
    /// `base.json`); packages installed under `node_modules` are not read.
    private static func extendsPath(_ value: String, from directory: String, workspaces: WorkspacePackages) -> String? {
        if value.hasPrefix("./") || value.hasPrefix("../") {
            guard let path = normalize(value, in: directory), !path.isEmpty else { return nil }
            return path.hasSuffix(".json") ? path : path + ".json"
        }
        guard !value.hasPrefix("/"), !value.hasPrefix("."), case let (_, package?, subpath)? = workspaces.package(for: value) else { return nil }
        let file = subpath.isEmpty ? "tsconfig.json" : subpath.hasSuffix(".json") ? subpath : subpath + ".json"
        return normalize(file, in: package.directory)
    }
}

extension ModuleScopes {
    /// The module settings of an indexed project, for ranking. Empty when the
    /// project cannot be opened through the no-follow access layer.
    static func load(projectRoot: URL, files: [IndexedFile]) -> ModuleScopes {
        guard let access = try? ProjectFileAccess(root: projectRoot) else { return ModuleScopes() }
        let paths = files.map(\.relativePath)
        let indexed = Set(paths)
        return ModuleConfiguration.loadScopes(access: access, paths: paths) { indexed.contains($0) }
    }
}
