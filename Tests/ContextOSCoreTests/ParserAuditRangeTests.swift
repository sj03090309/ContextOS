import Foundation
import Testing
@testable import ContextOSCore

/// Where a declaration ends, what a slice keeps of it, and how long that takes.
@Suite("Parser audit: ranges, slices and time")
struct ParserAuditRangeTests {
    private func slice(_ source: String, _ language: Language, names: Set<String>, terms: [String] = []) -> CodeSlicer.SliceResult {
        let slicer = CodeSlicer()
        return slicer.slice(slicer.prepare(source: source, language: language), terms: terms, exactNames: names, compact: true, collectReferences: true)
    }

    @Test("A `{` inside a signature's types does not open the body")
    func typeBraces() {
        let go = """
        type Store struct {
        	data map[string]interface{}
        }
        func (s *Store) Load(key string) map[string]interface{} {
        	return nil
        }
        func Done() <-chan struct{} {
        	return nil
        }
        func Keys(m map[string]interface{}) []interface{} {
        	return nil
        }
        func Pair() (interface{}, error) {
        	return nil, nil
        }
        type Level int
        type Options struct {
        	Name string
        }
        """
        #expect(parserAuditOutline(go, .go) == ["Store 1-3", "Load 4-6", "Done 7-9", "Keys 10-12", "Pair 13-15", "Level 16-16", "Options 17-19"])
        let ts = """
        export function pick<T extends { id: string }>(items: T[]): T | undefined {
          return items[0]
        }
        export class Panel extends React.Component<{ title: string }> {
          state = {}
        }
        export function check(): { ok: boolean } {
          return { ok: true }
        }
        export function nested(value: { a: { b: number } } = {}): value is { a: any } {
          return true
        }
        export function plain() {
          return 1
        }
        """
        #expect(parserAuditOutline(ts, .typescript).filter { !$0.hasPrefix("state") } == ["pick 1-3", "Panel 4-6", "check 7-9", "nested 10-12", "plain 13-15"])
    }

    @Test("An expression body runs to the end of its chain, condition or operator")
    func continuedExpressions() {
        let source = """
        export const selectVisible = (state: State) =>
          state.items
            .filter(i => i.visible)
            .map(i => i.id)
        export const canEdit = (u: User) =>
          u.active &&
          u.role === 'admin' ||
          u.owner
        export const label = (n: number) =>
          n > 10
            ? 'big'
            : 'small'
        export const area = (w: number) => w
          * 2
        export const next = (n: number) => n
        export const last = (n: number) => n
        """
        #expect(parserAuditOutline(source, .typescript) == ["selectVisible 1-4", "canEdit 5-8", "label 9-12", "area 13-14", "next 15-15", "last 16-16"])
        // An object member ends at its comma.
        #expect(parserAuditOutline("const t = {\n  save: () => {\n    a()\n  },\n  load: () => 1,\n  size: 2\n}\n", .javascript).suffix(2) == ["save 2-4", "load 5-5"])
    }

    @Test("Declarations without a brace body keep their fields and stop before the next one")
    func bracelessDeclarations() {
        let kotlin = """
        data class User(
            val name: String,
            val age: Int
        )
        fun count(): Int =
            items.size
        fun skus() = items
            .sortedBy { it.sku }
            .map { it.sku }
        fun addPair(a: Int, b: Int) = a + b
        sealed class Result
        interface Repo {
            fun find(id: Int): User
            fun save(user: User) {
                store(user)
            }
        }
        """
        #expect(parserAuditOutline(kotlin, .kotlin) == [
            "User 1-4", "count 5-6", "skus 7-9", "addPair 10-10", "Result 11-11", "Repo 12-17", "find 13-13", "save 14-16"
        ])
        let scala = """
        case class Address(
          street: String,
          city: String
        )
        object Catalog:
          def all(): List[Item] =
            items
              .sorted
          val limit = 3
        enum Category:
          case Food, Toys
        class Service(repo: Repo) {
          def run = 1
        }
        """
        #expect(parserAuditOutline(scala, .scala) == ["Address 1-4", "Catalog 5-9", "all 6-8", "Category 10-11", "Service 12-14", "run 13-13"])
        #expect(parserAuditOutline("protocol P {\n    func a()\n    func b(\n        x: Int\n    )\n    var c: Int { get }\n}\n", .swift) == ["P 1-7", "a 2-2", "b 3-5"])
    }

    @Test("A Python body survives text and brackets at the left margin")
    func pythonBodies() {
        let source = "class Cli:\n    def usage(self):\n        print(\"\"\"\nusage: x\n\"\"\".strip())\n        table = [\n1, 2,\n]\n        raise SystemExit(2)\n\n    def run(self):\n        return 0\n\nTOTAL = 1\n"
        #expect(parserAuditOutline(source, .python) == ["Cli 1-12", "usage 2-9", "run 11-12"])
    }

    @Test("A Swift optional does not swallow the next property")
    func swiftOptionals() {
        let source = """
        struct Cart {
            var coupon: String?
            var taxRate = 0.1
            var ready: Bool?

            func total() -> Double {
                return 1 + taxRate
            }
        \((0..<40).map { "    func unused\($0)() -> Int { \($0) }" }.joined(separator: "\n"))
        }
        """
        let content = slice(source, .swift, names: ["total"]).content
        #expect(content.contains("var taxRate = 0.1"))
        #expect(!content.contains("var coupon"))
    }

    @Test("A type requested by name comes whole although its constructor shares the name")
    func constructorsNameTheirType() {
        let source = "public class Account\n{\n    private decimal balance;\n    public Account(decimal start)\n    {\n        balance = start;\n    }\n    public void Deposit(decimal amount)\n    {\n        balance += amount;\n    }\n}\npublic class Other\n{\n    public void Unused()\n    {\n        Skip();\n    }\n}\n"
        let whole = slice(source, .csharp, names: ["account"]).content
        #expect(whole.contains("balance += amount;") && whole.contains("balance = start;"))
        #expect(!whole.contains("Skip();"))
        // Naming a member too still narrows the type to that member.
        let member = slice(source, .csharp, names: ["account", "deposit"]).content
        #expect(member.contains("balance += amount;"))
    }

    @Test("Helpers in another block of the same type are followed, or reported as omitted")
    func extensionHelpers() {
        let source = """
        struct Cart {
            func checkout() -> Int {
                applyTax(1)
            }
            func rounded(_ value: Int) -> Int {
                value * 10
            }
        }
        extension Cart {
            func applyTax(_ value: Int) -> Int {
                rounded(value) + 7
            }
        }
        extension Order {
            func applyTax(_ value: Int) -> Int {
                value + 99
            }
        }
        """
        let content = slice(source, .swift, names: ["checkout"]).content
        #expect(content.contains("rounded(value) + 7") && content.contains("value * 10"))
        #expect(!content.contains("value + 99"))
        let slicer = CodeSlicer()
        let short = slicer.slice(slicer.prepare(source: source, language: .swift), terms: [], exactNames: ["checkout"],
                                 compact: true, collectReferences: true, includeLocalHelpers: false)
        #expect(short.omittedLocalNames == ["Cart.applyTax"])
    }

    @Test("A plain word that names a function does not hide the function the words spell out")
    func plainWords() {
        let source = "def load():\n    return 'loaded'\n\ndef validate_profile(p):\n    return 'checked'\n\ndef profile_page():\n    return 'page'\n"
        let content = slice(source, .python, names: ["profile", "validate", "fails", "after", "load"], terms: ["profile", "validate", "fails", "load"]).content
        #expect(content.contains("'checked'") && content.contains("'loaded'"))
        #expect(!content.contains("'page'"))
        // A full identifier in the request stays the only match.
        let named = slice(source, .python, names: ["validate_profile", "load", "page"], terms: ["validate", "profile", "load", "page"]).content
        #expect(named.contains("'checked'") && !named.contains("'page'"))
    }

    @Test("Long lines, large enums and unclosed input stay far from quadratic time", .timeLimit(.minutes(2)))
    func boundedTime() {
        // Before: 14 s for the 80 KB line and 21 s for the enum in a release
        // build. Now well under a second in a debug build; the limit is loose.
        let inputs: [(Language, String)] = [
            (.typescript, "export enum Big {\n" + (0..<5_000).map { "  Item\($0) = \($0),\n" }.joined() + "}\n"),
            (.typescript, "export const table = {\n" + (0..<5_000).map { "  item\($0): () => \($0),\n" }.joined() + "};\n"),
            (.javascript, String(repeating: "foo(a): ", count: 10_000) + "\n"),
            (.typescript, "  description: '" + String(repeating: "x", count: 80_000) + "',\n"),
            (.java, "a" + String(repeating: " ", count: 80_000) + "b\n"),
            (.typescript, "const a = " + String(repeating: "<a ", count: 20_000) + "\n")
        ]
        for (language, source) in inputs {
            let start = Date()
            _ = HeuristicParser().parse(source: source, language: language)
            #expect(Date().timeIntervalSince(start) < 10, "\(language) \(source.prefix(30))")
        }
    }
}
