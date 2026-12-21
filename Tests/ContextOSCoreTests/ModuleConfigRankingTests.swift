import Foundation
import Testing
@testable import ContextOSCore

/// Ranking links files through the same module settings as delivery: an
/// import written through a tsconfig alias (`@/lib/pricing`), a workspace
/// package or a go.mod module path pulls in the file it names. TypeScript
/// configs are found where real projects keep them: a shared config package
/// of the workspace, and Vite's `tsconfig.app.json` beside a solution config.
@Suite("Module settings in ranking")
struct ModuleConfigRankingTests {
    private let service = ContextService(useGitSignals: false)
    private func project(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-modrank-\(UUID())")
        for (path, body) in files {
            let target = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: target, atomically: true, encoding: .utf8)
        }
        return root
    }
    private func scopes(_ root: URL, _ paths: [String]) throws -> ModuleScopes {
        ModuleConfiguration.loadScopes(access: try ProjectFileAccess(root: root), paths: paths) { paths.contains($0) }
    }

    @Test("a file imported through a tsconfig alias is linked to the file that matched")
    func aliasedImportLinksInRanking() throws {
        let root = try project([
            "package.json": "{}",
            "tsconfig.json": "{ \"compilerOptions\": { \"baseUrl\": \".\", \"paths\": { \"@/*\": [\"src/*\"] } } }",
            "src/pages/checkout.tsx": "import { totalWithTax } from '@/lib/pricing';\nexport function CheckoutPage() { return totalWithTax(1); }\n",
            "src/lib/pricing.ts": "export function totalWithTax(value: number) { return value * 1.1; }\n",
            "src/lib/unrelated.ts": "export function other() { return 0; }\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let selection = try service.relevantContext(query: "CheckoutPage", projectRoot: root, tokenBudget: 4000)
        let ranked = selection.included + selection.excluded
        let pricing = try #require(ranked.first { $0.path == "src/lib/pricing.ts" })
        #expect(pricing.reasons.contains("linked via src/pages/checkout.tsx"), "\(pricing.reasons)")
        #expect(!ranked.contains { $0.path == "src/lib/unrelated.ts" })
    }

    @Test("a go.mod module-path import is linked in ranking")
    func goModuleImportLinksInRanking() throws {
        let root = try project([
            "go.mod": "module example.com/shop\n\ngo 1.22\n",
            "cmd/server/main.go": "package main\n\nimport \"example.com/shop/billing\"\n\nfunc StartCheckout() { billing.Charge() }\n",
            "billing/charge.go": "package billing\n\nfunc Charge() {}\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let selection = try service.relevantContext(query: "StartCheckout", projectRoot: root, tokenBudget: 4000)
        let charge = try #require((selection.included + selection.excluded).first { $0.path == "billing/charge.go" })
        #expect(charge.reasons.contains("linked via cmd/server/main.go"), "\(charge.reasons)")
    }

    @Test("extends by a workspace package name: the shared config package's file is read")
    func packageExtendsResolvesWorkspace() throws {
        let files: [String: String] = [
            "package.json": "{ \"workspaces\": [\"packages/*\", \"apps/*\"] }",
            "packages/tsconfig/package.json": "{ \"name\": \"@acme/tsconfig\" }",
            "packages/tsconfig/tsconfig.json": "{ \"compilerOptions\": { \"paths\": { \"#default/*\": [\"./default/*\"] } } }",
            "packages/tsconfig/base.json": "{ \"compilerOptions\": { \"baseUrl\": \".\", \"paths\": { \"#shared/*\": [\"../shared/src/*\"] } } }",
            "apps/web/package.json": "{ \"name\": \"web\" }",
            "apps/web/tsconfig.json": "{ \"extends\": \"@acme/tsconfig/base.json\" }",
            "apps/api/package.json": "{ \"name\": \"api\" }",
            "apps/api/tsconfig.json": "{ \"extends\": \"@acme/tsconfig/base\" }",
            "apps/cli/package.json": "{ \"name\": \"cli\" }",
            "apps/cli/tsconfig.json": "{ \"extends\": \"@acme/tsconfig\" }",
            "apps/ext/package.json": "{ \"name\": \"ext\" }",
            "apps/ext/tsconfig.json": "{ \"extends\": \"@tsconfig/node20/tsconfig.json\" }"
        ]
        let root = try project(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try scopes(root, Array(files.keys))
        #expect(result.typeScript["apps/web"]?.aliasTargets(for: "#shared/money") == ["packages/shared/src/money"])
        #expect(result.typeScript["apps/api"]?.aliasTargets(for: "#shared/money") == ["packages/shared/src/money"])
        #expect(result.typeScript["apps/cli"]?.aliasTargets(for: "#default/x") == ["packages/tsconfig/default/x"])
        // Not a package of this workspace: node_modules is not read.
        #expect(result.typeScript["apps/ext"] == ModuleConfiguration())
    }

    @Test("an extends array: the later entry's paths win, an earlier one fills in")
    func extendsArrayPrecedence() throws {
        let files: [String: String] = [
            "a.json": "{ \"compilerOptions\": { \"baseUrl\": \"lib\", \"paths\": { \"#x\": [\"a-x\"] } } }",
            "b.json": "{ \"compilerOptions\": { \"paths\": { \"#x\": [\"b-x\"] } } }",
            "app/tsconfig.json": "{ \"extends\": [\"../a.json\", \"../b.json\"] }"
        ]
        let root = try project(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = try #require(try scopes(root, Array(files.keys)).typeScript["app"])
        // b.json declares paths, so its targets apply; a.json supplies baseUrl.
        #expect(config.baseURL == "lib")
        #expect(config.aliasTargets(for: "#x") == ["lib/b-x"])
    }

    @Test("a Vite solution config takes the aliases of the configs it references beside it")
    func viteReferences() throws {
        let files: [String: String] = [
            "package.json": "{}",
            "tsconfig.json": "{ \"files\": [], \"references\": [ { \"path\": \"./tsconfig.app.json\" }, { \"path\": \"./tsconfig.node.json\" } ] }",
            "tsconfig.app.json": "{ // Vite\n \"compilerOptions\": { \"baseUrl\": \".\", \"paths\": { \"@/*\": [\"./src/*\"] } }, \"include\": [\"src\"] }",
            "tsconfig.node.json": "{ \"compilerOptions\": { \"strict\": true }, \"include\": [\"vite.config.ts\"] }",
            "src/App.tsx": "import { formatWon } from '@/lib/format';\nexport function App() { return formatWon(1000); }\n",
            "src/lib/format.ts": "export function formatWon(value: number) { return value + '원'; }\n"
        ]
        let root = try project(files)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try scopes(root, Array(files.keys)).typeScript[""]?.aliasTargets(for: "@/lib/format") == ["src/lib/format"])
        let result = try service.optimizedBundle(query: "App", projectRoot: root, tokenBudget: 2000)
        #expect(result.bundle.contains("value + '원'"))
        #expect(result.selection.omissions.isEmpty, "\(result.selection.omissions)")
    }

    @Test("references that disagree, point elsewhere or are overridden contribute nothing")
    func referencesAreBounded() throws {
        let files: [String: String] = [
            // Two referenced configs give `@/*` different targets: no guess.
            "a/tsconfig.json": "{ \"files\": [], \"references\": [ { \"path\": \"./tsconfig.app.json\" }, { \"path\": \"./tsconfig.lib.json\" } ] }",
            "a/tsconfig.app.json": "{ \"compilerOptions\": { \"paths\": { \"@/*\": [\"./src/*\"], \"#ui\": [\"./ui\"] } } }",
            "a/tsconfig.lib.json": "{ \"compilerOptions\": { \"paths\": { \"@/*\": [\"./lib/*\"] } } }",
            // A reference into another package is that package's own scope.
            "b/tsconfig.json": "{ \"references\": [ { \"path\": \"../c\" }, { \"path\": \"../c/tsconfig.json\" } ] }",
            "c/tsconfig.json": "{ \"compilerOptions\": { \"paths\": { \"#c\": [\"./c\"] } } }",
            // A config's own paths are not replaced by its references.
            "d/tsconfig.json": "{ \"compilerOptions\": { \"paths\": { \"#own\": [\"./own\"] } }, \"references\": [ { \"path\": \"./tsconfig.app.json\" } ] }",
            "d/tsconfig.app.json": "{ \"compilerOptions\": { \"paths\": { \"#app\": [\"./app\"] } } }"
        ]
        let root = try project(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try scopes(root, Array(files.keys))
        #expect(result.typeScript["a"]?.aliasTargets(for: "@/x") == nil)
        #expect(result.typeScript["a"]?.aliasTargets(for: "#ui") == ["a/ui"])
        #expect(result.typeScript["b"] == ModuleConfiguration())
        #expect(result.typeScript["c"]?.aliasTargets(for: "#c") == ["c/c"])
        #expect(result.typeScript["d"]?.aliasTargets(for: "#own") == ["d/own"])
        #expect(result.typeScript["d"]?.aliasTargets(for: "#app") == nil)
    }
}
