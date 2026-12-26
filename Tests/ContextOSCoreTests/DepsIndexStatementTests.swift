import Foundation
import Testing
@testable import ContextOSCore

/// Import statements as people write them: comments, continued lines, long
/// lists and re-exports must neither hide a dependency nor invent one.
@Suite("Dependencies: how an import is read")
struct DepsIndexStatementTests {
    private let service = ContextService(useGitSignals: false)

    private func deliver(_ query: String, _ files: [String: String], budget: Int = 4000) throws -> (bundle: String, omissions: [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-stmt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, body) in files {
            let target = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: target, atomically: true, encoding: .utf8)
        }
        let result = try service.optimizedBundle(query: query, projectRoot: root, tokenBudget: budget)
        return (result.bundle, result.selection.omissions)
    }

    @Test("Python: comments, brackets and continued lines", arguments: [
        "from .auth import verify  # type: ignore",
        "from .auth import other, verify  # noqa: F401",
        "from .auth import (  # (legacy)\n    other,  # first) one\n    verify,  # second\n)",
        "from .auth import other, \\\n    verify",
        "from .auth \\\n    import verify",
        "from .auth import verify; import os"
    ])
    func pythonForms(statement: String) throws {
        let result = try deliver("login_user", [
            "app/__init__.py": "", "app/login.py": statement + "\n\ndef login_user(token):\n    return verify(token)\n",
            "app/auth.py": "def other():\n    return 1\n\ndef verify(token):\n    return 'REQUIRED_VERIFY'\n"
        ])
        #expect(result.bundle.contains("REQUIRED_VERIFY"))
        #expect(result.omissions.isEmpty, "\(result.omissions)")
    }

    @Test("JS/TS: comments, inline types, names containing `from`, and lists longer than a screen", arguments: [
        "import { type Token, verify } from './auth'; // from './old'",
        "import {\n  fromToken,\n  verify,\n} from './auth';",
        "import {\n  // legacy (v1) from before\n  verify, /* kept) */\n} from './auth';",
        "import {\n" + (0..<60).map { "  name\($0),\n" }.joined() + "  verify\n}\nfrom './auth'",
        "import{verify}from'./auth'",
        "import type from './auth'\nimport { verify } from './auth'"
    ])
    func scriptForms(statement: String) throws {
        let result = try deliver("loginUser", [
            "src/login.ts": statement + "\nexport function loginUser(token: string) { return verify(token); }\n",
            "src/auth.ts": "export type Token = string;\nexport function fromToken() { return 1; }\nexport function verify(token: string) { return 'REQUIRED_VERIFY'; }\n"
        ])
        #expect(result.bundle.contains("REQUIRED_VERIFY"))
        #expect(result.omissions.isEmpty, "\(result.omissions)")
    }

    @Test("a type re-export is followed")
    func typeReexport() throws {
        let result = try deliver("loginUser", [
            "src/login.ts": "import { Token } from './index';\nexport function loginUser(token: Token) { return token; }\n",
            "src/index.ts": "export type { Token } from './types';\n",
            "src/types.ts": "export interface Token { value: 'REQUIRED_TOKEN'; }\n"
        ])
        #expect(result.bundle.contains("REQUIRED_TOKEN"))
    }

    @Test("a barrel's `export *` leads only to the files that have the name")
    func starExports() throws {
        var files = [
            "src/app.ts": "import { beta, delta } from './lib';\nexport function runApp() { return beta() + delta(); }\n",
            "src/lib/index.ts": "export * from './alpha';\nexport * from './beta';\nexport * from './nested';\nexport * from './gamma';\n",
            "src/lib/alpha.ts": "import { heavy } from './heavy';\nexport function alpha() { return heavy() + 'UNRELATED_ALPHA'; }\n",
            "src/lib/heavy.ts": "export function heavy() { return 'UNRELATED_HEAVY'; }\n",
            "src/lib/beta.ts": "export function beta() { return 'REQUIRED_BETA'; }\n",
            "src/lib/gamma.ts": "export function gamma() { const beta = 1; return beta + 'UNRELATED_GAMMA'; }\n",
            "src/lib/nested/index.ts": "export * from './delta';\n",
            "src/lib/nested/delta.ts": "export function delta() { return 'REQUIRED_DELTA'; }\n"
        ]
        let result = try deliver("runApp", files)
        #expect(result.bundle.contains("REQUIRED_BETA") && result.bundle.contains("REQUIRED_DELTA"))
        #expect(!result.bundle.contains("UNRELATED"))
        #expect(result.omissions.isEmpty, "\(result.omissions)")
        // A name none of them has is reported, not dropped.
        files["src/lib/beta.ts"] = "export function renamed() { return 1; }\n"
        #expect(try !deliver("runApp", files).omissions.isEmpty)
    }

    @Test("only a call of `require` is one", arguments: [
        "const required = props.required;", "const userId = requireUserId(token);", "const view = render({ required: true });",
        "const load = () => require('fs');", "const make = () => {\n  const helper = require('./helper');\n  return helper.run();\n};"
    ])
    func requireLookalikes(statement: String) throws {
        let name = statement.split(separator: " ")[1]
        let result = try deliver("submitForm", [
            "src/form.js": statement + "\nfunction submitForm(props) { return \(name); }\nmodule.exports = { submitForm };\n",
            "src/helper.js": "function run() { return 1; }\nmodule.exports = { run };\n"
        ])
        #expect(result.omissions.isEmpty, "\(result.omissions)")
        #expect(result.bundle.contains("submitForm"))
    }

    @Test("a computed or wrapped local require is still reported, and several in one statement are all read")
    func requireForms() throws {
        for statement in ["const helper = require(name);", "const helper = wrap(require('./helper'));"] {
            let result = try deliver("submitForm", ["src/form.js": statement + "\nfunction submitForm() { return helper.run(); }\n",
                                                    "src/helper.js": "function run() { return 1; }\n"])
            #expect(!result.omissions.isEmpty, "\(statement)")
        }
        let both = try deliver("submitForm", [
            "src/form.js": "const { a: first = 1 } = require('./one'), two = require('./two').second;\nfunction submitForm() { return first() + two(); }\n",
            "src/one.js": "function a() { return 'REQUIRED_ONE'; }\nmodule.exports = { a };\n",
            "src/two.js": "function second() { return 'REQUIRED_TWO'; }\nmodule.exports = { second };\n"
        ])
        #expect(both.bundle.contains("REQUIRED_ONE") && both.bundle.contains("REQUIRED_TWO"))
        #expect(both.omissions.isEmpty, "\(both.omissions)")
    }

    @Test("Python: a submodule used as a value is the submodule, in the package and beside it", arguments: ["pkg/__init__.py", "pkg/app.py"])
    func submoduleValues(path: String) throws {
        var files = ["pkg/__init__.py": "", "pkg/handlers.py": "def on_event():\n    return 'REQUIRED_HANDLER'\n"]
        files[path] = "from . import handlers\n\ndef start_app(bus):\n    return bus.register(handlers)\n"
        let result = try deliver("start_app", files)
        #expect(result.bundle.contains("REQUIRED_HANDLER"))
        #expect(result.omissions.isEmpty, "\(result.omissions)")
    }

    @Test("Python: a package that gives a submodule's name to a function is followed to the function")
    func shadowedSubmodule() throws {
        let result = try deliver("login_user", [
            "app/login.py": "from auth import verify\n\ndef login_user(token):\n    return verify(token)\n",
            "auth/__init__.py": "from .verify import verify\n",
            "auth/verify.py": "def verify(token):\n    return 'REQUIRED_VERIFY'\n\ndef unrelated():\n" + (0..<60).map { "    x\($0) = 'NOISE'\n" }.joined() + "    return x0\n"
        ])
        #expect(result.bundle.contains("REQUIRED_VERIFY"))
        #expect(!result.bundle.contains("NOISE"))
    }

    @Test("a file that imports itself is complete")
    func selfImport() throws {
        let result = try deliver("walkTree", ["src/tree.ts": "import { walkTree as again } from './tree';\nexport function walkTree(n: number): number { return n ? again(n - 1) : 0; }\n"])
        #expect(result.omissions.isEmpty, "\(result.omissions)")
    }

    @Test("Go: package variables and constants are found in the file that declares them")
    func goValues() throws {
        let result = try deliver("LoadCart", [
            "go.mod": "module example.com/shop\n",
            "cmd/main.go": "package main\n\nimport \"example.com/shop/store\"\n\nfunc LoadCart() error {\n\tif store.MaxItems > 1 {\n\t\treturn store.ErrNotFound\n\t}\n\treturn nil\n}\n",
            "store/errors.go": "package store\n\nimport \"errors\"\n\nvar ErrNotFound = errors.New(\"REQUIRED_ERROR\")\n",
            "store/limits.go": "package store\n\nconst (\n\tMinItems = 1\n\tMaxItems = 77001\n)\n",
            "store/use.go": "package store\n\nfunc find() error { return ErrNotFound }\n"
        ])
        #expect(result.bundle.contains("REQUIRED_ERROR") && result.bundle.contains("77001"))
        #expect(result.omissions.isEmpty, "\(result.omissions)")
    }

    @Test("Swift: a method of the same type in another file is found with and without self", arguments: ["", "self."])
    func swiftExtensions(receiver: String) throws {
        let result = try deliver("renderInvoice", [
            "Sources/Invoice.swift": "struct Invoice {\n    func renderInvoice() -> String { \(receiver)formattedTotal() }\n}\n",
            "Sources/Invoice+Format.swift": "extension Invoice {\n    func formattedTotal() -> String { \"REQUIRED_FORMAT\" }\n}\n",
            "Sources/Other.swift": "struct Other {\n    func formattedTotal() -> String { \"WRONG_TYPE\" }\n}\n"
        ])
        #expect(result.bundle.contains("REQUIRED_FORMAT"))
        #expect(!result.bundle.contains("WRONG_TYPE"))
        #expect(result.omissions.isEmpty, "\(result.omissions)")
    }

    @Test("sources whose name holds the word test or spec are sources")
    func testNames() throws {
        let result = try deliver("startMeasuring", [
            "Sources/Run.swift": "func startMeasuring() -> String { SpeedTest.measure() }\n",
            "Sources/SpeedTest.swift": "enum SpeedTest {\n    static func measure() -> String { \"REQUIRED_SPEED\" }\n}\n",
            "Tests/AppTests/SpeedTest.swift": "enum SpeedTest {\n    static func measure() -> String { \"WRONG_TEST_DOUBLE\" }\n}\n"
        ])
        #expect(result.bundle.contains("REQUIRED_SPEED") && !result.bundle.contains("WRONG_TEST_DOUBLE"))
        for path in ["Tests/ATests/x.swift", "src/__tests__/a.ts", "a/b_test.go", "AppUITests/Flow.swift", "src/a.test.ts", "test_a.py", "Sources/ATests.swift"] {
            #expect(SourceDependencyResolver.isTest(path), "\(path)")
        }
        for path in ["Sources/TestRunnerHint.swift", "Sources/HostSpec.swift", "net/speedtest.go", "Sources/Contests/a.swift"] {
            #expect(!SourceDependencyResolver.isTest(path), "\(path)")
        }
    }
}
