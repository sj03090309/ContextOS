import Foundation
import Testing
@testable import ContextOSCore

@Suite("Expanded real-project context regressions")
struct ExpandedContextQualityTests {
    private let slicer = CodeSlicer(minLinesToSlice: 5, maxKeepFraction: 0.9)
    private let noise = "\ndef unrelated():\n" + String(repeating: "    print('UNRELATED_BODY')\n", count: 80)

    @Test("Python decorators, annotations and transitive property bodies survive compact retries")
    func decoratedProperties() {
        let source = """
        from dataclasses import dataclass
        @dataclass(frozen=True)
        class Account:
            cash: float
            @property
            def equity(self):
                return self.cash + 42
            @staticmethod
            def helper():
                return 7
            def weight(self):
                return self.equity + self.helper()
        """ + noise
        for compact in [false, true] {
            let result = slicer.slice(slicer.prepare(source: source, language: .python), terms: [], exactNames: ["account.weight"], compact: compact)
            #expect(result.content.contains("@dataclass(frozen=True)\nclass Account:"))
            #expect(result.content.contains("cash: float"))
            #expect(result.content.contains("@property\n    def equity(self):"))
            #expect(result.content.contains("@staticmethod\n    def helper():"))
            #expect(!result.content.contains("UNRELATED_BODY"))
        }
    }

    @Test("Multiline decorators retain local decorator dependencies and callback scope")
    func nestedDecorators() {
        let source = """
        def register(
            app,
        ):
            @app.exception_handler(
                AppError,
            )
            @decorate
            async def handler(request, exc):
                return exc.detail
        def decorate(callback):
            return wrap(callback)
        def wrap(callback):
            return callback
        class AppError(Exception):
            detail: str
        """ + noise
        let result = slicer.slice(slicer.prepare(source: source, language: .python), terms: [], exactNames: ["handler"], compact: true, collectReferences: true)
        #expect(result.content.contains("def register(\n    app,\n):"))
        #expect(result.content.contains("@app.exception_handler(\n        AppError,\n    )\n    @decorate"))
        #expect(result.content.contains("return wrap(callback)"))
        #expect(result.content.contains("detail: str"))
        #expect(result.dependencyCode.contains("AppError"))
    }

    @Test("An enclosing class decorator is retained with its implementation")
    func parentDecorator() {
        let source = """
        def decorate(cls):
            cls.enabled = True
            return cls
        @decorate
        class Account:
            def value(self):
                return 42
        """ + noise
        let result = slicer.slice(slicer.prepare(source: source, language: .python), terms: [], exactNames: ["account.value"], compact: true, collectReferences: true)
        #expect(result.content.contains("@decorate\nclass Account:"))
        #expect(result.content.contains("cls.enabled = True"))
        #expect(result.dependencyCode.contains("@decorate"))
    }

    @Test("Object members do not pull same-named free functions; self and bare calls still do")
    func memberCollisions() {
        let source = """
        def get(key):
            return 'WRONG_GLOBAL_GET'
        def verify():
            return 'REQUIRED_FREE_CALL'
        class Package:
            mapping: dict
            def verify(self):
                return 'REQUIRED_SELF_CALL'
            def role(self):
                return self.mapping.get('role') + self.verify()
        def free_call(mapping):
            return mapping.get('key') + verify()
        """ + noise
        let document = slicer.prepare(source: source, language: .python)
        let member = slicer.slice(document, terms: [], exactNames: ["package.role"], compact: true)
        #expect(member.content.contains("REQUIRED_SELF_CALL"))
        #expect(!member.content.contains("WRONG_GLOBAL_GET"))
        #expect(!member.content.contains("REQUIRED_FREE_CALL"))
        let free = slicer.slice(document, terms: [], exactNames: ["free_call"], compact: true)
        #expect(free.content.contains("REQUIRED_FREE_CALL"))
        #expect(!free.content.contains("WRONG_GLOBAL_GET"))
    }

    @Test("Typed receiver parameters retain their own class properties")
    func typedSelfReceiver() {
        let source = """
        class Regime:
            @property
            def defensiveness(self):
                return 42
            @staticmethod
            def more_defensive(a: Regime, b: Regime | None):
                return a if b is None or a.defensiveness > b.defensiveness else b
        """ + noise
        let result = slicer.slice(slicer.prepare(source: source, language: .python), terms: [], exactNames: ["regime.more_defensive"], compact: true)
        #expect(result.content.contains("@property\n    def defensiveness(self):\n        return 42"))
    }

    @Test("Self selectors can continue onto the next line in Swift and Python")
    func multilineMember() {
        let swift = """
        struct Counter {
            func candidate() -> Int {
                return self
                    .amount()
            }
            func amount() -> Int {
                return 947231
            }
        }
        """ + String(repeating: "\n// unrelated lines", count: 60)
        let python = """
        class Counter:
            def candidate(self):
                return (self
                        .amount())
            def amount(self):
                return 947231
        """ + noise
        for (source, language) in [(swift, Language.swift), (python, Language.python)] {
            for compact in [true, false] {
                let result = slicer.slice(slicer.prepare(source: source, language: language),
                                          terms: [], exactNames: ["counter.candidate"], compact: compact)
                #expect(result.content.contains("return 947231"))
                #expect(result.sliced)
            }
        }
    }

    @Test("Python forward annotations remain visible only at a live code colon")
    func quotedPeerAndLiteralNoise() {
        let source = """
        class Runner:
            def step(self, peer: "Runner", external):
                hint = "external: 'Runner'"
                return peer.amount() + external.unrelated()
            def amount(self):
                return 928374
            def unrelated(self):
                return 123123
        """ + noise
        let result = slicer.slice(slicer.prepare(source: source, language: .python),
                                  terms: [], exactNames: ["runner.step"], compact: true)
        #expect(result.content.contains("return 928374"))
        #expect(!result.content.contains("return 123123"))
    }

    @Test("Go receiver methods and bare functions with the same name resolve separately")
    func goReceiver() {
        let source = """
        package service
        type Counter[T any] struct{}
        type Other struct{}
        func (s *Counter[T]) Compute() int {
            return s.value() + shared()
        }
        func (c Counter[T]) value() int {
            return 60123
        }
        func (x Other) value() int {
            return 69414
        }
        func value() int {
            return 91542
        }
        func shared() int {
            return 72348
        }
        func (x Counter[T]) shared() int {
            return 63532
        }
        """ + String(repeating: "\n// unrelated lines", count: 80)
        let doc = slicer.prepare(source: source, language: .go)
        #expect(slicer.implementationNames(doc).contains("Counter.Compute"))
        let result = slicer.slice(doc, terms: [], exactNames: ["counter.compute"], compact: true)
        #expect(result.content.contains("return 60123"))
        #expect(result.content.contains("return 72348"))
        for unrelated in ["return 69414", "return 91542", "return 63532"] {
            #expect(!result.content.contains(unrelated))
        }
    }

    @Test("Leading dots in spread and closed range operators keep bare operands")
    func operatorOperands() {
        let js = """
        const records = [123456];
        function collect() {
            return [...records];
        }
        """ + String(repeating: "\n// unrelated lines", count: 60)
        let swift = """
        let upper = 123456
        func collect() -> ClosedRange<Int> {
            return 0...upper
        }
        """ + String(repeating: "\n// unrelated lines", count: 60)
        for (source, language) in [(js, Language.javascript), (swift, Language.swift)] {
            let result = slicer.slice(slicer.prepare(source: source, language: language),
                                      terms: [], exactNames: ["collect"], compact: true)
            #expect(result.content.contains("123456"))
        }
    }

    @Test("Keyword arguments inside module initializers do not become standalone bindings")
    func initializerArguments() {
        let source = """
        class Package:
            roles: int
            def label(self):
                return {1: 'basic'}.get(self.roles)
        PACKAGES = [
            Package(
                roles=1,
                label='UNRELATED_PACKAGE_CONFIGURATION',
            ),
        ]
        def get(key):
            return PACKAGES[key]
        def check(package: Package):
            return package.roles
        """ + noise
        let result = slicer.slice(slicer.prepare(source: source, language: .python), terms: [], exactNames: ["check"], compact: true)
        #expect(result.content.contains("roles: int"))
        #expect(result.content.contains("return {1: 'basic'}.get(self.roles)"))
        #expect(!result.content.contains("UNRELATED_PACKAGE_CONFIGURATION"))
        #expect(!result.content.contains("return PACKAGES[key]"))
    }

    @Test("Exported multiline unions and intersections retain every member", arguments: ["export type", "declare type", "type"])
    func exportedAliases(_ prefix: String) {
        let alias = "\(prefix) Status =\n  | 'queued'\n  // a comment between union members\n  | 'running'\n  | 'finished';"
        let source = alias + "\nexport type Combined =\n  { id: string }\n  & { done: boolean };\n" + String(repeating: "function unrelated() { return 0; }\n", count: 80)
        let document = slicer.prepare(source: source, language: .typescript)
        let result = slicer.slice(document, terms: [], exactNames: ["status", "combined"], compact: true)
        #expect(result.content.contains("| 'queued'"))
        #expect(result.content.contains("| 'finished';"))
        #expect(result.content.contains("& { done: boolean };"))
        #expect(!result.content.contains("function unrelated"))
    }

    @Test("Multiline imports and module docstrings are never cut in the middle")
    func preambles() {
        let python = "\"\"\"Module description\nline two\nline three\nline four\n\"\"\"\nfrom helpers import (\n    verify,\n    normalize,\n)\ndef login(x):\n    return verify(x)\n" + noise
        let result = slicer.slice(source: python, language: .python, terms: ["login"])
        #expect(result.content.contains("line four\n\"\"\""))
        #expect(result.content.contains("from helpers import (\n    verify,\n    normalize,\n)"))
        let ts = "import {\n  verify,\n  normalize,\n} from './helpers';\nexport function login(x: string) { return verify(x); }\n" + String(repeating: "function unused() { return 0; }\n", count: 80)
        #expect(slicer.slice(source: ts, language: .typescript, terms: ["login"]).content.contains("import {\n  verify,\n  normalize,\n} from './helpers';"))
    }

    @Test("A file path scopes retrieval without requesting its same-named variable")
    func filenameIsNotSymbol() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-path-scope-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = "function requireEnvNumber(name: string, fallback: number) {\n  return Number(process.env[name] ?? fallback);\n}\nexport const config = {\n"
            + (0..<60).map { "  value\($0): requireEnvNumber('UNRELATED_CONFIG_\($0)', 10),\n" }.joined() + "};\n"
        try source.write(to: root.appendingPathComponent("config.ts"), atomically: true, encoding: .utf8)
        let service = ContextService(useGitSignals: false)
        let (_, bundle, _, _, _) = try service.optimizedBundle(query: "requireEnvNumber in config.ts", projectRoot: root, tokenBudget: 8000)
        #expect(bundle.contains("return Number(process.env[name] ?? fallback)"))
        #expect(!bundle.contains("UNRELATED_CONFIG_"))
        let (_, explicit, _, _, _) = try service.optimizedBundle(query: "config in config.ts", projectRoot: root, tokenBudget: 8000)
        #expect(explicit.contains("UNRELATED_CONFIG_59"))
    }
}
