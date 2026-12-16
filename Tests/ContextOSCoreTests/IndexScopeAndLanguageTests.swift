import Foundation
import Testing
@testable import ContextOSCore

private func makeProject(_ files: [String: String], prefix: String = "contextos-scope") throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID())")
    for (path, body) in files {
        let target = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try body.write(to: target, atomically: true, encoding: .utf8)
    }
    return root
}

/// Common folder names (`build`, `logs`, `vendor`, …) hold source in some
/// projects and output in others. Below the root they are skipped only where
/// the tool that writes them has left its mark.
@Suite("Context-dependent directory exclusion")
struct GeneratedDirectoryTests {
    @Test("source under logs/tmp/build/out/target/vendor/env is indexed unless an ecosystem marker says output")
    func nestedNamesNeedMarkers() throws {
        let root = try makeProject([
            // Excluded directly under the root, as before.
            "build/gen.swift": "func rootBuild() {}\n",
            "logs/x.py": "def root_logs(): pass\n",
            "tmp/t.ts": "export const ROOT_TMP = 1;\n",
            // Ordinary source folders with these names.
            "src/logs/logger.ts": "export function writeLog() {}\n",
            "src/tmp/scratch.py": "def scratch(): pass\n",
            "app/build/Plan.swift": "struct Plan {}\n",
            "lib/out/render.go": "package out\nfunc Render() {}\n",
            "core/target/Goal.kt": "class Goal\n",
            "core/vendor/legacy.rb": "def legacy; end\n",
            "config/env/settings.py": "DEBUG = True\n",
            // Output beside its project file or holding its marker.
            "web/package.json": "{}",
            "web/build/bundle.js": "function bundled() {}\n",
            "web/out/page.js": "function exported() {}\n",
            "crates/a/Cargo.toml": "[package]\n",
            "crates/a/target/debug/build.rs": "fn generated() {}\n",
            "android/app/build.gradle": "",
            "android/app/build/generated/R.java": "class R {}\n",
            "svc/go.mod": "module example.com/svc\n",
            "svc/vendor/dep/dep.go": "package dep\n",
            "py/env/pyvenv.cfg": "home = /usr/bin\n",
            "py/env/lib/site.py": "def site(): pass\n",
            "native/build/CMakeCache.txt": "",
            "native/build/gen.c": "int gen(void) { return 0; }\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = Set(try ProjectScanner().scan(root: root).map(\.relativePath))
        for kept in ["src/logs/logger.ts", "src/tmp/scratch.py", "app/build/Plan.swift", "lib/out/render.go",
                     "core/target/Goal.kt", "core/vendor/legacy.rb", "config/env/settings.py", "web/package.json"] {
            #expect(paths.contains(kept), "\(kept)")
        }
        for skipped in ["build/gen.swift", "logs/x.py", "tmp/t.ts", "web/build/bundle.js", "web/out/page.js",
                        "crates/a/target/debug/build.rs", "android/app/build/generated/R.java", "svc/vendor/dep/dep.go",
                        "py/env/lib/site.py", "native/build/gen.c"] {
            #expect(!paths.contains(skipped), "\(skipped)")
        }
    }

    @Test("a .gitignore still excludes these names at any depth, and always-generated folders stay excluded everywhere")
    func gitignoreAndAlwaysGenerated() throws {
        let root = try makeProject([
            ".gitignore": "logs/\n",
            "src/logs/logger.ts": "export function writeLog() {}\n",
            "src/node_modules/x/index.js": "module.exports = 1;\n",
            "src/__pycache__/a.py": "x = 1\n",
            "ios/Pods/P/p.swift": "func pod() {}\n",
            "src/dist/out.js": "function built() {}\n",
            "src/app.ts": "export const APP = 1;\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try ProjectScanner().scan(root: root).map(\.relativePath)
        #expect(paths == ["src/app.ts"])
    }

    @Test("the file watcher applies the same rule")
    func watcherMatchesScanner() throws {
        let root = try makeProject([
            "web/package.json": "{}",
            "web/build/bundle.js": "",
            "src/logs/logger.ts": "",
            "svc/go.mod": "module x\n",
            "svc/vendor/dep/dep.go": ""
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        #expect(FileWatcher.shouldReindex(path: base + "/src/logs/logger.ts", roots: [base]))
        #expect(FileWatcher.shouldReindex(path: base + "/src/logs", roots: [base], isDirectory: true))
        #expect(!FileWatcher.shouldReindex(path: base + "/web/build/bundle.js", roots: [base]))
        #expect(!FileWatcher.shouldReindex(path: base + "/svc/vendor/dep/dep.go", roots: [base]))
        #expect(!FileWatcher.shouldReindex(path: base + "/build/x.swift", roots: [base]))
        #expect(!FileWatcher.shouldReindex(path: base + "/logs/app.py", roots: [base]))
    }

    @Test("context-dependent names cost no stat unless they appear")
    func nameOnlyRuleUnchanged() {
        let filter = FileFilter()
        var asked = 0
        let skip = filter.shouldSkipDirectory(named: "Sources", atRoot: false,
                                              sibling: { _ in asked += 1; return true }, child: { _ in asked += 1; return true })
        #expect(!skip && asked == 0)
        #expect(filter.shouldSkipDirectory(named: "node_modules", atRoot: false, sibling: { _ in false }, child: { _ in false }))
        #expect(filter.shouldSkipDirectory(named: "logs", atRoot: true, sibling: { _ in false }, child: { _ in false }))
        #expect(!filter.shouldSkipDirectory(named: "logs", atRoot: false, sibling: { _ in true }, child: { _ in true }))
    }
}

@Suite("Module languages and extensions")
struct ScriptModuleTests {
    @Test(".mts/.cts are TypeScript; .vue/.svelte are their own languages read as TypeScript")
    func detection() {
        #expect(Language.detect(fromExtension: "mts") == .typescript)
        #expect(Language.detect(fromExtension: "cts") == .typescript)
        #expect(Language.detect(fromExtension: "vue") == .vue && Language.vue.displayName == "Vue")
        #expect(Language.detect(fromExtension: "svelte") == .svelte && Language.svelte.displayName == "Svelte")
        #expect(Language.vue.scriptHost == .typescript && Language.python.scriptHost == .python)
    }

    @Test("ESM specifiers name the emitted file; .mjs/.cjs/.mts/.cts resolve")
    func emittedExtensions() {
        let resolver = ProjectModuleResolver(paths: ["src/a.ts", "src/b.mts", "src/c.cts", "src/d.mjs", "src/e.cjs", "src/f.tsx", "src/g/index.mts", "src/App.vue"])
        #expect(resolver.resolve("./a.js", from: "src/main.ts", language: .typescript) == "src/a.ts")
        #expect(resolver.resolve("./b.mjs", from: "src/main.ts", language: .typescript) == "src/b.mts")
        #expect(resolver.resolve("./c.cjs", from: "src/main.ts", language: .typescript) == "src/c.cts")
        #expect(resolver.resolve("./d", from: "src/main.js", language: .javascript) == "src/d.mjs")
        #expect(resolver.resolve("./e", from: "src/main.js", language: .javascript) == "src/e.cjs")
        #expect(resolver.resolve("./f.jsx", from: "src/main.ts", language: .typescript) == "src/f.tsx")
        #expect(resolver.resolve("./g", from: "src/main.ts", language: .typescript) == "src/g/index.mts")
        #expect(resolver.resolve("./App.vue", from: "src/main.ts", language: .typescript) == "src/App.vue")
        #expect(resolver.resolve("./a", from: "src/Comp.vue", language: .vue) == "src/a.ts")
        #expect(resolver.resolve("./missing.js", from: "src/main.ts", language: .typescript) == nil)
    }
}

@Suite("Vue and Svelte components")
struct ComponentParsingTests {
    let parser = HeuristicParser()

    @Test("only <script> blocks are code; symbols and imports keep the file's line numbers")
    func vue() {
        let source = """
        <template>
          <div @click="save">function notCode() {}</div>
          <!-- <script>function commented() {}</script> -->
        </template>

        <script lang="ts">
        import { api } from './api'
        export default { name: 'Cart' }
        </script>

        <script setup lang="ts">
        import Item from './Item.vue'
        function addItem(id: string) {
          return api.add(id)
        }
        const total = computed(() => 1)
        </script>

        <script lang="coffee">
        hidden = -> 1
        </script>

        <style scoped>
        .function { color: red }
        </style>
        """
        let parsed = parser.parse(source: source, language: .vue)
        let symbols = Dictionary(parsed.symbols.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(symbols["addItem"]?.line == 13 && symbols["addItem"]?.endLine == 15)
        #expect(symbols["total"]?.line == 16)
        #expect(symbols["notCode"] == nil && symbols["commented"] == nil && symbols["hidden"] == nil)
        #expect(Set(parsed.imports.map(\.module)) == ["./api", "./Item.vue"])
        #expect(parsed.imports.first { $0.module == "./api" }?.line == 7)
    }

    @Test("Svelte module and instance scripts are both read")
    func svelte() {
        let source = """
        <script context="module">
          export function preload() { return 1 }
        </script>
        <script>
          import { format } from './format.js'
          export let price = 0
          function display(value) {
            return format(value)
          }
        </script>

        {#if price}
          <p>{display(price)}</p>
        {/if}
        """
        let parsed = parser.parse(source: source, language: .svelte)
        #expect(parsed.symbols.first { $0.name == "preload" }?.line == 2)
        #expect(parsed.symbols.first { $0.name == "display" }.map { ($0.line, $0.endLine) } ?? (0, 0) == (7, 9))
        #expect(parsed.imports.map(\.module) == ["./format.js"])
    }

    @Test("a component's function is delivered with the helper it imports")
    func componentDependency() throws {
        let noise = (0..<60).map { "\nexport function unused\($0)() { return 'UNRELATED_NOISE'; }\n" }.joined()
        let root = try makeProject([
            "package.json": "{}",
            "src/pricing.ts": "export function applyDiscount(value: number) { return value * 0.9 /* REQUIRED_DISCOUNT */; }\n" + noise,
            "src/Cart.vue": "<template>\n  <p>{{ total }}</p>\n</template>\n\n<script setup lang=\"ts\">\nimport { applyDiscount } from './pricing'\nfunction checkoutCartTotal(amount: number) {\n  return applyDiscount(amount)\n}\n</script>\n"
        ], prefix: "contextos-vue")
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try ContextService(useGitSignals: false).optimizedBundle(query: "checkoutCartTotal", projectRoot: root, tokenBudget: 600)
        #expect(result.bundle.contains("function checkoutCartTotal"))
        #expect(result.bundle.contains("REQUIRED_DISCOUNT"))
        #expect(result.selection.omissions.isEmpty, "\(result.selection.omissions)")
    }
}

@Suite("Workspace package imports")
struct WorkspacePackageTests {
    @Test("workspace globs from package.json and pnpm-workspace.yaml")
    func patterns() {
        #expect(WorkspacePackages.patterns(packageJSON: Data(#"{"workspaces":["packages/*","apps/**"]}"#.utf8)) == ["packages/*", "apps/**"])
        #expect(WorkspacePackages.patterns(packageJSON: Data(#"{"workspaces":{"packages":["libs/*"],"nohoist":["**/x"]}}"#.utf8)) == ["libs/*"])
        #expect(WorkspacePackages.patterns(packageJSON: Data(#"{"name":"root"}"#.utf8)) == nil)
        let yaml = "# monorepo\npackages:\n  - 'packages/*'\n  - \"apps/*\" # apps\n  - '!packages/legacy'\ncatalog:\n  - react\n"
        #expect(WorkspacePackages.patterns(pnpmWorkspace: yaml) == ["packages/*", "apps/*", "!packages/legacy"])
        #expect(WorkspacePackages.patterns(pnpmWorkspace: "packages: ['tools/*', \"web\"]\n") == ["tools/*", "web"])
        let directories = WorkspacePackages.directories(
            matching: ["packages/*", "apps/**", "!packages/legacy", "tools/cli", "ui-*"],
            among: ["", "packages/a", "packages/a/nested", "packages/legacy", "apps/web", "apps/group/admin", "tools/cli", "tools/other", "ui-kit", "../out"])
        #expect(directories == ["apps/group/admin", "apps/web", "packages/a", "tools/cli", "ui-kit"])
    }

    @Test("entry points: exports string or conditions, module/main/types, then src/index and index")
    func manifest() {
        let full = WorkspacePackages.manifest(Data(#"{"name":"@acme/ui","exports":{".":{"types":"./dist/index.d.ts","import":"./src/index.ts"},"./button":"./src/button.tsx","./icons/*":"./src/icons/*.tsx"},"main":"./dist/index.js"}"#.utf8), directory: "packages/ui")
        #expect(full?.name == "@acme/ui")
        #expect(full?.package.entries == ["packages/ui/src/index.ts", "packages/ui/dist/index.js", "packages/ui/src/index", "packages/ui/index"])
        let packages = WorkspacePackages(byName: ["@acme/ui": full!.package], ambiguous: ["dup"])
        #expect(packages.targets(for: "@acme/ui/button") == ["packages/ui/src/button.tsx"])
        #expect(packages.targets(for: "@acme/ui/icons/star") == ["packages/ui/src/icons/star.tsx"])
        #expect(packages.targets(for: "@acme/ui/unlisted") == [])
        #expect(packages.targets(for: "dup") == [] && packages.targets(for: "react") == nil)
        let outside = WorkspacePackages.manifest(Data(#"{"name":"x","main":"../../secret.js"}"#.utf8), directory: "packages/x")
        #expect(outside?.package.entries == ["packages/x/src/index", "packages/x/index"])
        #expect(WorkspacePackages.manifest(Data(#"{"version":"1.0.0"}"#.utf8), directory: "packages/y") == nil)
    }

    private var noise: String { (0..<70).map { "\nexport function unused\($0)() { return 'UNRELATED_NOISE'; }\n" }.joined() }

    @Test("an import of a workspace package by name delivers that package's implementation")
    func resolvesByName() throws {
        let root = try makeProject([
            "package.json": #"{ "private": true, "workspaces": ["packages/*", "apps/*"] }"#,
            "packages/shared/package.json": #"{ "name": "@acme/shared", "main": "./dist/index.js" }"#,
            "packages/shared/src/index.ts": "export function formatPrice(value: number) { return 'REQUIRED_SHARED_FORMAT' + value; }\n" + noise,
            "packages/utils/package.json": #"{ "name": "acme-utils", "exports": { ".": "./lib/main.mts", "./math": "./lib/math.ts" } }"#,
            "packages/utils/lib/main.mts": "export function clamp(value: number) { return value /* REQUIRED_CLAMP */; }\n" + noise,
            "packages/utils/lib/math.ts": "export function round(value: number) { return Math.round(value) /* REQUIRED_ROUND */; }\n" + noise,
            "apps/web/package.json": #"{ "name": "web" }"#,
            "apps/web/src/checkout.ts": "import { formatPrice } from '@acme/shared';\nimport { clamp } from 'acme-utils';\nimport { round } from 'acme-utils/math';\nexport function checkoutTotal(amount: number) { return formatPrice(round(clamp(amount))); }\n" + noise,
            "other/index.ts": "export function formatPrice(value: number) { return 'WRONG_SAME_NAME'; }\n"
        ], prefix: "contextos-workspace")
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try ContextService(useGitSignals: false).optimizedBundle(query: "checkoutTotal", projectRoot: root, tokenBudget: 800)
        #expect(result.bundle.contains("REQUIRED_SHARED_FORMAT"))
        #expect(result.bundle.contains("REQUIRED_CLAMP"))
        #expect(result.bundle.contains("REQUIRED_ROUND"))
        #expect(!result.bundle.contains("WRONG_SAME_NAME"))
        #expect(result.selection.omissions.isEmpty, "\(result.selection.omissions)")
    }

    @Test("pnpm workspaces resolve; a name two packages claim is reported, never guessed")
    func ambiguousNameIsReported() throws {
        let root = try makeProject([
            "package.json": #"{ "private": true }"#,
            "pnpm-workspace.yaml": "packages:\n  - 'libs/*'\n  - 'apps/*'\n",
            "libs/a/package.json": #"{ "name": "@acme/core" }"#,
            "libs/a/index.ts": "export function boot() { return 'FIRST_CORE'; }\n",
            "libs/b/package.json": #"{ "name": "@acme/core" }"#,
            "libs/b/index.ts": "export function boot() { return 'SECOND_CORE'; }\n",
            "apps/main/package.json": #"{ "name": "main" }"#,
            "apps/main/start.ts": "import { boot } from '@acme/core';\nexport function startApplication() { return boot(); }\n" + noise
        ], prefix: "contextos-workspace")
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try ContextService(useGitSignals: false).optimizedBundle(query: "startApplication", projectRoot: root, tokenBudget: 600)
        #expect(!result.bundle.contains("FIRST_CORE") && !result.bundle.contains("SECOND_CORE"))
        #expect(result.selection.omissions.joined().contains("확인 필요"), "\(result.selection.omissions)")
    }
}
