import Foundation
import Testing
@testable import ContextOSCore

/// Which project file an import names, and which it must not be taken for:
/// a file that only shares a package's name is never delivered as its code.
@Suite("Dependencies: what an import resolves to")
struct DepsIndexResolutionTests {
    private let service = ContextService(useGitSignals: false)

    private func project(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-deps-\(UUID())")
        for (path, body) in files {
            let target = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: target, atomically: true, encoding: .utf8)
        }
        return root
    }
    private func deliver(_ query: String, _ files: [String: String], budget: Int = 4000) throws -> (bundle: String, omissions: [String]) {
        let root = try project(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: query, projectRoot: root, tokenBudget: budget)
        return (result.bundle, result.selection.omissions)
    }

    @Test("a package that shares a project file's name is not that file", arguments: [
        ("import pytest\n\ndef checkout_total():\n    return pytest.approx(1)\n", "app/main.py", "pytest.ini", "WRONG=1\n"),
        ("import logging\n\ndef checkout_total():\n    return logging.getLogger()\n", "app/main.py", "app/core/logging.py", "def getLogger():\n    return 'WRONG'\n"),
        ("import logging\n\ndef checkout_total():\n    return logging.getLogger()\n", "app/core/main.py", "app/core/logging.py", "def getLogger():\n    return 'WRONG'\n"),
        ("from django.utils import timezone\n\ndef checkout_total():\n    return timezone.now()\n", "shop/main.py", "core/utils.py", "def timezone():\n    return 'WRONG'\n"),
        ("import React from 'react';\nexport function checkout_total() { return React.useState(1); }\n", "src/app.tsx", "src/icons/React.tsx", "export default function React() { return 'WRONG'; }\n"),
        ("import debounce from 'lodash.debounce';\nexport function checkout_total() { return debounce(1); }\n", "src/app.ts", "src/hooks/debounce.ts", "export default function debounce() { return 'WRONG'; }\n")
    ])
    func packagesAreNotGuessed(source: String, path: String, other: String, body: String) throws {
        let result = try deliver("checkout_total", [path: source, other: body])
        #expect(result.bundle.contains("checkout_total"))
        #expect(!result.bundle.contains("WRONG"), "\(other)")
        #expect(result.omissions.isEmpty, "\(result.omissions)")
    }

    @Test("Python: import roots are directories outside a package; the standard library wins below them")
    func pythonRoots() {
        let resolver = ProjectModuleResolver(paths: [
            "backend/app/__init__.py", "backend/app/main.py", "backend/app/db/session.py", "backend/tests/test_db.py",
            "lib/src/pkg/mod.py", "lib/tests/test_mod.py", "scripts/run.py", "scripts/helpers.py",
            "proj/__init__.py", "proj/celery.py", "proj/tasks.py", "types.py", "stubs/fast.pyi"
        ])
        func resolve(_ module: String, _ from: String) -> String? { resolver.resolve(module, from: from, language: .python) }
        #expect(resolve("app.db.session", "backend/app/main.py") == "backend/app/db/session.py")
        #expect(resolve("app.db.session", "backend/tests/test_db.py") == "backend/app/db/session.py")
        #expect(resolve("pkg.mod", "lib/tests/test_mod.py") == "lib/src/pkg/mod.py")
        #expect(resolve("helpers", "scripts/run.py") == "scripts/helpers.py")
        #expect(resolve("fast", "stubs/x.py") == "stubs/fast.pyi")
        // `proj` is a package, so `import celery` inside it is the installed one.
        #expect(resolve("celery", "proj/tasks.py") == nil)
        #expect(resolve("proj.celery", "proj/tasks.py") == "proj/celery.py")
        #expect(resolve("types", "main.py") == "types.py")
        #expect(resolve(".", "proj/tasks.py") == "proj/__init__.py")
        #expect(resolve("..x", "main.py") == nil)
    }

    @Test("C, PHP, Ruby and Dart paths resolve by directory, and module names of other languages to nothing")
    func includedPaths() {
        let resolver = ProjectModuleResolver(paths: [
            "src/a.c", "src/util.h", "include/api.h", "web/h.ts", "tools/php.py", "web/cart.php", "web/lib/tax.php",
            "lib/shop/cart.rb", "bin/run.rb", "lib/ui/button.dart", "lib/main.dart", "Foundation.swift", "x/Bar.java"
        ])
        #expect(resolver.resolve("util.h", from: "src/a.c", language: .c) == "src/util.h")
        #expect(resolver.resolve("api.h", from: "src/a.c", language: .cpp) == "include/api.h")
        #expect(resolver.resolve("stdio.h", from: "src/a.c", language: .c) == nil)
        #expect(resolver.resolve("/lib/tax.php", from: "web/cart.php", language: .php) == "web/lib/tax.php")
        #expect(resolver.resolve("missing.php", from: "web/cart.php", language: .php) == nil)
        #expect(resolver.resolve("shop/cart", from: "bin/run.rb", language: .ruby) == "lib/shop/cart.rb")
        #expect(resolver.resolve("ui/button.dart", from: "lib/main.dart", language: .dart) == "lib/ui/button.dart")
        #expect(resolver.resolve("package:ui/button.dart", from: "lib/main.dart", language: .dart) == nil)
        #expect(resolver.resolve("Foundation", from: "Sources/a.swift", language: .swift) == nil)
        #expect(resolver.resolve("Bar", from: "y/Main.java", language: .java) == nil)
    }

    @Test("Rust: a binary under src/bin is a crate of its own")
    func rustBinaries() {
        let resolver = ProjectModuleResolver(paths: ["src/lib.rs", "src/pricing.rs", "src/bin/cli/main.rs", "src/bin/cli/pricing.rs",
                                                     "src/bin/tool.rs", "src/bin/shared.rs"])
        #expect(resolver.resolve("crate::pricing", from: "src/bin/cli/main.rs", language: .rust) == "src/bin/cli/pricing.rs")
        #expect(resolver.resolve("crate::Options", from: "src/bin/cli/pricing.rs", language: .rust) == "src/bin/cli/main.rs")
        #expect(resolver.resolve("crate::pricing", from: "src/bin/tool.rs", language: .rust) == "src/bin/tool.rs")
        #expect(resolver.resolve("shared", from: "src/bin/tool.rs", language: .rust) == "src/bin/shared.rs")
        #expect(resolver.resolve("crate::pricing", from: "src/lib.rs", language: .rust) == "src/pricing.rs")
    }

    @Test("declaration files, `?raw` and `?worker` name indexed files")
    func scriptSuffixes() {
        let resolver = ProjectModuleResolver(paths: ["src/types.d.ts", "src/sync.worker.ts", "src/schema.sql", "src/both.js", "src/both.d.ts",
                                                     "src/config", "src/config.ts", "src/styles.css.ts"])
        func resolve(_ module: String) -> String? { resolver.resolve(module, from: "src/app.ts", language: .typescript) }
        #expect(resolve("./types") == "src/types.d.ts")
        #expect(resolve("./types.js") == "src/types.d.ts")
        #expect(resolve("./sync.worker?worker") == "src/sync.worker.ts")
        #expect(resolve("./schema.sql?raw") == "src/schema.sql")
        #expect(resolve("./both") == "src/both.js")
        #expect(resolve("./config") == "src/config.ts")
        #expect(resolve("./styles.css") == "src/styles.css.ts")
    }

    @Test("images, fonts and data files neither make a delivery incomplete nor join it")
    func assets() throws {
        let rows = (0..<600).map { "  \"key\($0)\": \"TRANSLATION_ROW\"" }.joined(separator: ",\n")
        let result = try deliver("CheckoutView", [
            "src/checkout.tsx": "import logo from './logo.svg';\nimport font from '../assets/a.woff2';\nimport raw from './schema.sql?raw';\nimport text from './en.json';\nimport styles from './checkout.module.css';\nimport { total } from './total';\nexport function CheckoutView() { return [logo, font, raw, text, styles.box, total(1)]; }\n",
            "src/total.ts": "export function total(value: number) { return 'REQUIRED_TOTAL'; }\n",
            "src/schema.sql": "select 1;\n",
            "src/en.json": "{\n\(rows)\n}\n",
            "src/checkout.module.css": ".box { color: red; }\n"
        ])
        #expect(result.omissions.isEmpty, "\(result.omissions)")
        #expect(result.bundle.contains("REQUIRED_TOTAL"))
        #expect(!result.bundle.contains("TRANSLATION_ROW"))
        // Code that is missing is still reported.
        let missing = try deliver("CheckoutView", ["src/checkout.tsx": "import { total } from './total';\nexport function CheckoutView() { return total(1); }\n"])
        #expect(!missing.omissions.isEmpty)
    }

    private func isLocal(_ module: String, _ files: [String: String], from path: String = "src/app.ts") throws -> Bool {
        let root = try project(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = Array(files.keys)
        let scopes = ModuleConfiguration.loadScopes(access: try ProjectFileAccess(root: root), paths: paths) { files[$0] != nil }
        return ProjectModuleResolver(paths: paths, scopes: scopes).isLocal(module, language: .typescript, from: path)
    }

    @Test("a catch-all alias, an alias into node_modules or an installed package is not missing project code")
    func aliasesThatCoverPackages() throws {
        let catchAll = ["tsconfig.json": #"{"compilerOptions": {"baseUrl": ".", "paths": {"*": ["node_modules/*", "src/types/*"], "vendor/*": ["node_modules/vendor/*"], "@company/*": ["packages/*"]}}}"#,
                        "package.json": #"{"dependencies": {"@company/sdk": "^1.0.0", "@company/ui": "workspace:*"}}"#]
        #expect(try !isLocal("express", catchAll))
        #expect(try !isLocal("vendor/x", catchAll))
        #expect(try !isLocal("@company/sdk/client", catchAll))
        #expect(try isLocal("@company/ui", catchAll))
        #expect(try isLocal("@company/unknown", catchAll))
    }

    @Test("aliases that cannot be placed stay known as project names and are never replaced")
    func unplacedAliases() throws {
        let outside = ["tsconfig.json": #"{"compilerOptions": {"paths": {"shared": ["../outside/shared.ts"], "@shared/*": ["../outside/*"]}}}"#,
                       "legacy/shared.ts": "export const x = 'WRONG';\n"]
        #expect(try isLocal("shared", outside) && isLocal("@shared/crypto", outside))
        #expect(try !isLocal("react", outside))
        let conflicting = ["tsconfig.json": #"{"files": [], "references": [{"path": "./tsconfig.app.json"}, {"path": "./tsconfig.lib.json"}]}"#,
                           "tsconfig.app.json": ##"{"compilerOptions": {"paths": {"#lib/*": ["./src/*"]}}}"##,
                           "tsconfig.lib.json": ##"{"compilerOptions": {"paths": {"#lib/*": ["./lib/*"]}}}"##]
        #expect(try isLocal("#lib/crypto", conflicting))
        let imports = ["package.json": ##"{"imports": {"#internal/*": "./src/internal/*.js"}}"##]
        #expect(try isLocal("#internal/db", imports))
        #expect(try !isLocal("#other", imports))
    }

    @Test("SvelteKit: `$lib` is src/lib although the generated tsconfig is not indexed")
    func svelteKit() throws {
        let files = [
            "tsconfig.json": #"{"extends": "./.svelte-kit/tsconfig.json"}"#,
            "src/routes/load.ts": "import { price } from '$lib/price';\nimport { env } from '$env/dynamic/private';\nexport function loadCart() { return price(env.X); }\n",
            "src/lib/price.ts": "export function price(value: number) { return 'REQUIRED_LIB'; }\n"
        ]
        let result = try deliver("loadCart", files)
        #expect(result.bundle.contains("REQUIRED_LIB"))
        #expect(result.omissions.isEmpty, "\(result.omissions)")
        #expect(try isLocal("$lib/missing", files) && isLocal("$components/x", files))
        #expect(try !isLocal("$app/stores", files) && !isLocal("svelte", files))
    }

    @Test("tsconfig.json wins over the jsconfig.json beside it; an unread config does not hand its files to the parent's aliases")
    func configPrecedence() throws {
        var files = [
            "tsconfig.json": #"{"compilerOptions": {"paths": {"@/*": ["./src/*"]}}}"#,
            "jsconfig.json": #"{"compilerOptions": {"paths": {"@/*": ["./js/*"]}}}"#,
            "broken/tsconfig.json": "{ \"compilerOptions\": ",
            "broken/go.mod": "nothing here\n", "go.mod": "module example.com/app\n"
        ]
        for i in 0..<70 { files[String(format: "apps/p%02d/tsconfig.json", i)] = "{}" }
        let root = try project(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let scopes = ModuleConfiguration.loadScopes(access: try ProjectFileAccess(root: root), paths: Array(files.keys)) { files[$0] != nil }
        let resolver = ProjectModuleResolver(paths: ["src/util.ts", "js/util.ts", "broken/pkg/a.go"], scopes: scopes)
        #expect(resolver.resolve("@/util", from: "src/app.ts", language: .typescript) == "src/util.ts")
        for path in ["broken/app.ts", "apps/p69/app.ts"] {
            #expect(resolver.resolve("@/util", from: path, language: .typescript) == nil)
            #expect(resolver.isLocal("@/util", language: .typescript, from: path))
            #expect(!resolver.isLocal("react", language: .typescript, from: path))
        }
        #expect(!resolver.isLocal("@/util", language: .typescript, from: "apps/p00/app.ts"))
        #expect(resolver.goPackage("example.com/app/broken/pkg", from: "broken/main.go") == nil)
    }

    @Test("a subpath an `exports` field does not list is not importable, whatever form the field has",
          arguments: [#"{".": "./src/index.ts"}"#, #""./src/index.ts""#, #"{"./button": "./src/button.ts"}"#])
    func exportsAreClosed(exports: String) throws {
        let (name, package) = try #require(WorkspacePackages.manifest(Data(#"{"name": "@acme/ui", "exports": \#(exports)}"#.utf8), directory: "packages/ui"))
        #expect(WorkspacePackages(byName: [name: package]).targets(for: "@acme/ui/src/secret") == [])
        let (_, open) = try #require(WorkspacePackages.manifest(Data(#"{"name": "@acme/ui"}"#.utf8), directory: "packages/ui"))
        #expect(WorkspacePackages(byName: [name: open]).targets(for: "@acme/ui/src/secret") == ["packages/ui/src/secret"])
    }

    @Test("repeated ** in a workspace glob match in linear time and as before")
    func globs() {
        let deep = (0..<40).map { _ in "a" }.joined(separator: "/")
        let started = Date()
        #expect(WorkspacePackages.directories(matching: [String(repeating: "**/", count: 12) + "b"], among: [deep]) == [])
        #expect(Date().timeIntervalSince(started) < 1)
        let all = ["apps/web", "apps/web/sub", "packages/ui", "packages/a/b/ui", "other"]
        #expect(WorkspacePackages.directories(matching: ["apps/*", "packages/**/ui", "!apps/web"], among: all) == ["packages/a/b/ui", "packages/ui"])
        #expect(WorkspacePackages.directories(matching: ["**"], among: all).count == 5)
        #expect(WorkspacePackages.directories(matching: ["packages/**"], among: all) == ["packages/a/b/ui", "packages/ui"])
    }
}
