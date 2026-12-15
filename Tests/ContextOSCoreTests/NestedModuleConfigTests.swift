import Foundation
import Testing
@testable import ContextOSCore

/// Monorepos keep a tsconfig or go.mod per package. In a typical TypeScript
/// monorepo, the packages extend `tsconfig.base.json`, which alone declares the
/// `@example/shared` alias, and a Go repository may keep every go.mod in a
/// subdirectory. A file follows the nearest config above it.
@Suite("Nested module configurations")
struct NestedModuleConfigTests {
    private let service = ContextService(useGitSignals: false)
    private func project(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-nested-\(UUID())")
        for (path, body) in files {
            let target = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: target, atomically: true, encoding: .utf8)
        }
        return root
    }
    private var tsNoise: String { (0..<70).map { "\nfunction unused\($0)() { return 'UNRELATED_NOISE'; }\n" }.joined() }
    private var goNoise: String { (0..<70).map { "\nfunc unused\($0)() string { return \"UNRELATED_NOISE\" }\n" }.joined() }

    @Test("a package tsconfig that extends a base config uses the base's paths")
    func extendedPathsResolve() throws {
        let root = try project([
            "package.json": "{}",
            "tsconfig.base.json": "{ \"compilerOptions\": { \"paths\": { \"@team/shared\": [\"./packages/shared/src/index.ts\"], \"@team/shared/*\": [\"./packages/shared/src/*\"] } } }",
            "packages/web/tsconfig.json": "{ // JSONC\n \"extends\": \"../../tsconfig.base.json\", \"compilerOptions\": { \"jsx\": \"react\" }, }",
            "packages/web/src/app.ts": "import { formatPrice } from '@team/shared';\nimport { round } from '@team/shared/math';\nexport function checkoutTotal(amount: number) { return formatPrice(round(amount)); }\n" + tsNoise,
            "packages/shared/src/index.ts": "export function formatPrice(value: number) { return 'REQUIRED_SHARED_FORMAT' + value; }\n" + tsNoise,
            "packages/shared/src/math.ts": "export function round(value: number) { return Math.round(value) + 0 /* REQUIRED_SHARED_ROUND */; }\n" + tsNoise,
            "packages/other/index.ts": "export function formatPrice(value: number) { return 'WRONG_SAME_NAME'; }\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "checkoutTotal", projectRoot: root, tokenBudget: 600)
        #expect(result.bundle.contains("REQUIRED_SHARED_FORMAT"))
        #expect(result.bundle.contains("REQUIRED_SHARED_ROUND"))
        #expect(!result.bundle.contains("WRONG_SAME_NAME"))
        #expect(result.selection.omissions.isEmpty, "\(result.selection.omissions)")
    }

    @Test("the nearest config wins; a nested config that does not extend the root drops the root's aliases")
    func nearestConfigWins() throws {
        let files: [String: String] = [
            "tsconfig.json": "{ \"compilerOptions\": { \"baseUrl\": \".\", \"paths\": { \"@/*\": [\"src/*\"] } } }",
            "src/util.ts": "export function helper() { return 'ROOT_HELPER'; }\n",
            "src/app.ts": "import { helper } from '@/util';\nexport function rootEntry() { return helper(); }\n" + tsNoise,
            "apps/admin/tsconfig.json": "{ \"compilerOptions\": { \"baseUrl\": \".\", \"paths\": { \"@/*\": [\"lib/*\"] } } }",
            "apps/admin/lib/util.ts": "export function helper() { return 'ADMIN_HELPER'; }\n",
            "apps/admin/main.ts": "import { helper } from '@/util';\nexport function adminEntry() { return helper(); }\n" + tsNoise,
            "apps/plain/tsconfig.json": "{ \"compilerOptions\": { \"strict\": true } }",
            "apps/plain/main.ts": "import { helper } from '@/util';\nexport function plainEntry() { return helper(); }\n" + tsNoise
        ]
        let root = try project(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let rootResult = try service.optimizedBundle(query: "rootEntry", projectRoot: root, tokenBudget: 500)
        #expect(rootResult.bundle.contains("ROOT_HELPER") && !rootResult.bundle.contains("ADMIN_HELPER"))
        let admin = try service.optimizedBundle(query: "adminEntry", projectRoot: root, tokenBudget: 500)
        #expect(admin.bundle.contains("ADMIN_HELPER") && !admin.bundle.contains("ROOT_HELPER"))
        let plain = try service.optimizedBundle(query: "plainEntry", projectRoot: root, tokenBudget: 500)
        #expect(!plain.bundle.contains("ROOT_HELPER") && !plain.bundle.contains("ADMIN_HELPER"))
    }

    @Test("extends chains are bounded: cycles, missing files and paths outside the project contribute nothing")
    func extendsIsBounded() throws {
        let root = try project([
            "a/tsconfig.json": "{ \"extends\": \"../b/tsconfig\" }",
            "b/tsconfig.json": "{ \"extends\": \"../a/tsconfig.json\", \"compilerOptions\": { \"paths\": { \"#x/*\": [\"../shared/*\"] } } }",
            "shared/x.ts": "export const X = 1;\n",
            "c/tsconfig.json": "{ \"extends\": \"../../outside.json\" }",
            "d/tsconfig.json": "{ \"extends\": \"./missing\" }",
            "e/tsconfig.json": "{ \"extends\": \"some-package/tsconfig\" }"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let access = try ProjectFileAccess(root: root)
        let paths = ["a/tsconfig.json", "b/tsconfig.json", "shared/x.ts", "c/tsconfig.json", "d/tsconfig.json", "e/tsconfig.json"]
        let scopes = ModuleConfiguration.loadScopes(access: access, paths: paths) { paths.contains($0) }
        // a extends b; b's paths are relative to b's directory.
        #expect(scopes.typeScript["a"]?.aliasTargets(for: "#x/y") == ["shared/y"])
        #expect(scopes.typeScript["b"]?.aliasTargets(for: "#x/y") == ["shared/y"])
        #expect(scopes.typeScript["c"] == ModuleConfiguration())
        #expect(scopes.typeScript["d"] == ModuleConfiguration())
        #expect(scopes.typeScript["e"] == ModuleConfiguration())
        // An unindexed (for example ignored) base is never read.
        let hidden = ModuleConfiguration.loadScopes(access: access, paths: paths) { $0 != "b/tsconfig.json" }
        #expect(hidden.typeScript["a"] == ModuleConfiguration())
    }

    @Test("a go.mod in a subdirectory governs the packages below it")
    func nestedGoModule() throws {
        let root = try project([
            "README.md": "monorepo\n",
            "svc/server/go.mod": "module example.com/svc\n\ngo 1.22\n",
            "svc/server/cmd/main.go": "package main\n\nimport (\n\t\"fmt\"\n\tauthz \"example.com/svc/internal/auth\"\n)\n\nfunc Serve(token string) {\n\tfmt.Println(authz.Verify(token))\n}\n" + goNoise,
            "svc/server/internal/auth/verify.go": "package auth\n\nfunc Verify(token string) bool {\n\treturn token == \"REQUIRED_NESTED_VERIFY\"\n}\n" + goNoise,
            "svc/server/internal/auth/other.go": "package auth\n\nfunc Other() string {\n\treturn \"WRONG_SAME_PACKAGE_FILE\"\n}\n",
            "copy/server/go.mod": "module example.com/svc\n\ngo 1.22\n",
            "copy/server/internal/auth/verify.go": "package auth\n\nfunc Verify(token string) bool {\n\treturn token == \"WRONG_OTHER_COPY\"\n}\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "Serve", projectRoot: root, tokenBudget: 300)
        #expect(result.bundle.contains("REQUIRED_NESTED_VERIFY"))
        #expect(!result.bundle.contains("WRONG_OTHER_COPY"))
        #expect(!result.bundle.contains("WRONG_SAME_PACKAGE_FILE"))
        #expect(result.selection.omissions.isEmpty, "\(result.selection.omissions)")

        let resolver = ProjectModuleResolver(paths: ["svc/server/internal/auth/verify.go", "copy/server/internal/auth/verify.go"],
                                             scopes: ModuleScopes(goModules: ["svc/server": "example.com/svc", "copy/server": "example.com/svc"]))
        #expect(resolver.goPackage("example.com/svc/internal/auth", from: "svc/server/cmd/main.go")?.files == ["svc/server/internal/auth/verify.go"])
        #expect(resolver.goPackage("example.com/svc/internal/auth", from: "copy/server/main.go")?.files == ["copy/server/internal/auth/verify.go"])
        #expect(resolver.goPackage("example.com/svc/internal/auth", from: "elsewhere/main.go") == nil)
        #expect(resolver.isLocal("example.com/svc/missing", language: .go, from: "svc/server/main.go"))
    }
}
