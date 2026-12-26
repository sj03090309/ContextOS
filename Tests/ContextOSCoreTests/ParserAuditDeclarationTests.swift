import Foundation
import Testing
@testable import ContextOSCore

/// Which lines declare something, and under which name.
@Suite("Parser audit: declarations")
struct ParserAuditDeclarationTests {
    private func imports(_ source: String, _ language: Language) -> [String] {
        HeuristicParser().parse(source: source, language: language).imports.map(\.module)
    }
    private func types(_ source: String, _ language: Language) -> [String] {
        HeuristicParser().parse(source: source, language: language).symbols.filter { $0.kind == .type }.map(\.name)
    }

    @Test("Java methods, constructors and records")
    func java() {
        let source = """
        package shop;
        import java.util.List;
        public class Ledger<T extends Row> {
            private final int total = compute(1);
            Ledger() { this(0); }
            public Ledger(int total) {
                super(total);
            }
            @Override
            public int calculateTotal(List<? extends Row> rows) throws IOException {
                for (Row row : rows) { add(row); }
                if (rows.isEmpty()) { return 0; }
                else if (ready()) { return 1; }
                return new Ledger(1).size();
            }
            static <K, V> Map<K, V> index(
                    List<V> rows,
                    Function<V, K> key) {
                return null;
            }
            abstract void restock(int amount);
            int[] sizes() { return null; }
            public record LineItem(String sku, int count) {}
            @interface Marker {}
            enum Status { OPEN("open") { }, CLOSED("closed"); }
        }
        """
        #expect(parserAuditOutline(source, .java) == [
            "Ledger 3-26", "Ledger 5-5", "Ledger 6-8", "calculateTotal 10-15", "index 16-20", "sizes 22-22",
            "LineItem 23-23", "Marker 24-24", "Status 25-25"
        ])
        #expect(imports(source, .java) == ["java.util.List"])
    }

    @Test("Kotlin enum classes, objects, extension and generic functions")
    func kotlin() {
        let source = """
        enum class Color { RED }
        object Registry
        data class User(val name: String)
        fun String.toSlug(): String = trim()
        fun <T> List<T>.second(): T = this[1]
        fun <T : Comparable<T>> maxOf(a: T, b: T): T = a
        fun com.shop.Cart?.total(): Int = 1
        suspend fun fetch() {
            handler(Order::class to 1)
        }
        """
        #expect(parserAuditOutline(source, .kotlin) == [
            "Color 1-1", "Registry 2-2", "User 3-3", "toSlug 4-4", "second 5-5", "maxOf 6-6", "total 7-7", "fetch 8-10"
        ])
    }

    @Test("C++ definitions with qualified names, references, templates and operators")
    func cpp() {
        let source = """
        namespace app {
        class Widget final : public Base
        {
        public:
            Widget() : count_{0}, name_("x") {}
            ~Widget();
            int value() const { return count_; }
            void prototype(int a);
            explicit operator bool() const { return true; }
        };
        }
        void app::Widget::resize(int w,
                                 int h) {
            helper(w);
            if (check(h)) { return; }
        }
        app::Widget::~Widget() {
        }
        std::vector<std::string> names(const std::map<int, int>& a) {
            return {};
        }
        const Foo& lookup(int id) { return table[id]; }
        bool operator==(const A& a, const A& b) {
            return true;
        }
        [[nodiscard]] static inline auto area(int w) -> decltype(w) {
            return w;
        }
        template <> struct hash<Widget> {
        };
        enum class Mode : int { on };
        int prototype(int a,
                      int b);
        """
        #expect(parserAuditOutline(source, .cpp) == [
            "app 1-11", "Widget 2-10", "Widget 5-5", "value 7-7", "operatorbool 9-9", "resize 12-16", "~Widget 17-18",
            "names 19-21", "lookup 22-22", "operator== 23-25", "area 26-28", "hash 29-30", "Mode 31-31"
        ])
    }

    @Test("C one-line, GNU-style and old-style functions, and Allman structs")
    func c() {
        let source = """
        typedef int (*compare_fn)(const void *a,
                                  const void *b);
        struct ring
        {
            int head;
        };
        typedef struct node {
            int value;
        } node_t;
        struct ring *make_ring(int n) { return 0; }
        static int
        gnu_style (int a)
        {
          return a;
        }
        int old_style(a, b)
            int a;
            char *b;
        {
            return a;
        }
        int prototype(int a);
        int split_prototype(int a,
                            int b);
        void caller(void) {
            split_prototype(1,
                2);
            while (ready(1)) { step(2); }
        }
        struct ring global;
        """
        #expect(parserAuditOutline(source, .c) == [
            "compare_fn 1-2", "ring 3-6", "node 7-9", "node_t 7-9", "make_ring 10-10", "gnu_style 12-15", "old_style 16-21", "caller 25-29"
        ])
    }

    @Test("Objective-C types reach @end, and NS_ENUM names its type")
    func objectiveC() {
        let source = """
        typedef NS_ENUM(NSInteger, Mode) {
            ModeA
        };
        @protocol Loading;
        @interface Cache : NSObject
        @property (nonatomic) NSInteger count;
        - (void)store:(id)value;
        @end
        @implementation Cache {
            NSMutableDictionary *_items;
        }
        - (void)store:(id)value {
            _items = value;
        }
        - (NSInteger)hitCount {
            return 1;
        }
        @end
        """
        let symbols = HeuristicParser().parse(source: source, language: .objectiveC).symbols
        #expect(symbols.filter { $0.kind == .type }.map { "\($0.name) \($0.line)-\($0.endLine)" }
                == ["Mode 1-3", "Loading 4-4", "Cache 5-8", "Cache 9-18"])
        #expect(symbols.contains { $0.name == "hitCount" && $0.line == 15 && $0.endLine == 17 })
        #expect(!symbols.contains { $0.name == "NS_ENUM" })
    }

    @Test("C# query clauses and loop variables declare nothing, tuples are return types")
    func csharp() {
        let source = """
        public class Report
        {
            public (int total, string name) Tally() { return (1, "x"); }
            public void Run(List<Row> records)
            {
                foreach (var record in records)
                {
                    var names = from u in users
                                where IsActive(u)
                                orderby Rank(u)
                                select u;
                }
            }
        }
        public record struct Size(int W, int H);
        """
        #expect(parserAuditOutline(source, .csharp) == ["Report 1-14", "Tally 3-3", "Run 4-13", "Size 15-15"])
    }

    @Test("Dart widget calls and function-typed parameters declare nothing")
    func dart() {
        let source = """
        class Badge extends StatelessWidget {
          const Badge({super.key});
          const Badge.small(
            this.size,
          ) : super(key: null);
          Widget build(BuildContext context) {
            return Column(children: [
              const Text('a'),
              const SizedBox(
                height: 1,
              ),
            ]);
          }
        }
        void listen(
          void Function(int) callback,
        ) {
          callback(1);
        }
        """
        let names = HeuristicParser().parse(source: source, language: .dart).symbols.map(\.name)
        #expect(names == ["Badge", "Badge", "build", "listen"]) // the type, then `Badge.small`
    }

    @Test("Ruby visibility prefixes, singleton methods and namespaced classes")
    func ruby() {
        let source = """
        class Admin::OrdersController < Base
          private def secret
            1
          end
          def self.build(a) = new(a)
          def ship!(order,
            force: false
          )
            order.ship
          rescue Timeout::Error
            retry_later
          ensure
            close
          end
        end
        """
        #expect(parserAuditOutline(source, .ruby) == ["OrdersController 1-15", "secret 2-4", "build 5-5", "ship! 6-14"])
    }

    @Test("TypeScript methods with generics, callbacks, private names and long signatures")
    func scriptMethods() {
        let source = """
        class Client {
          constructor(
            private readonly db: Db,
          ) {
            this.db = db
          }
          async request<T extends { id: string }>(path: string): Promise<T> {
            return load(path)
          }
          subscribe(fn: () => void): () => void {
            if (fn) { return fn }
            return () => {}
          }
          update(options: { force: boolean; name: string }) {
            this.request('a')
          }
          #hidden() {
            return 1
          }
          *walk() {
            yield 1
          }
          delete(key: string): void {
          }
          abstract find(id: string): Promise<T>
        }
        """
        #expect(parserAuditOutline(source, .typescript) == [
            "Client 1-26", "constructor 2-6", "request 7-9", "subscribe 10-13", "update 14-16", "hidden 17-19", "walk 20-22", "delete 23-24"
        ])
        // A call with a callback, and `return (function () {`, are not methods.
        let calls = "test('name', function () {\n  run()\n})\nfunction a() {\n  return (function () {\n    return 1\n  })()\n}\nschedule(() => {\n})\n"
        #expect(parserAuditOutline(calls, .javascript) == ["a 4-8"])
        #expect(parserAuditOutline("exports.load = async () => {\n  return 1\n}\nmodule.exports.save = function () {\n}\nfunction* gen() {\n}\n", .javascript)
                == ["load 1-3", "save 4-5", "gen 6-7"])
        #expect(parserAuditOutline("register({\n  addItem: function (item) {\n    use(item)\n  },\n  size: 1\n})\n", .javascript) == ["addItem 2-4"])
    }

    @Test("A word after `type`, `class` or `of` is a type only in a declaration")
    func phantomTypes() {
        let source = "import {\n  type Clock,\n  type Logger,\n} from './runtime'\nexport type Id = string\nconst Base = class extends Root {\n}\nfor (const type of kinds) {\n}\nexport default class Panel {\n}\n"
        #expect(types(source, .typescript) == ["Id", "Panel"])
        #expect(imports(source, .typescript) == ["./runtime"])
        #expect(types("const A = class Named {\n}\nclass B extends A {\n}\n", .javascript) == ["Named", "B"])
    }

    @Test("Swift class members keep their own names, and import modifiers keep the module")
    func swift() {
        let source = """
        open class Box {
            class func makeDefault() -> Box {
                Box()
            }
            class var shared: Box { Box() }
            func drain() async {
                for await actor in actors { use(actor) }
            }
        }
        """
        #expect(parserAuditOutline(source, .swift) == ["Box 1-9", "makeDefault 2-4", "drain 6-8"])
        let modules = "import Core\ninternal import Net\n@preconcurrency import Store\n@testable import App\npublic import struct Tax.Rate\n@_spi(Private) import Extra\n"
        #expect(imports(modules, .swift) == ["Core", "Net", "Store", "App", "Tax", "Extra"])
    }

    @Test("Python relative imports are edges")
    func pythonImports() {
        #expect(imports("from . import a\nfrom .tariff import rate\nfrom ..core import x\nimport os.path\n", .python) == [".", ".tariff", "..core", "os.path"])
    }

    @Test("Headers without `class` or `#import` still tell C, C++ and Objective-C apart")
    func headers() {
        func detect(_ source: String) -> Language { Language.detect(fromExtension: "h", source: source) }
        #expect(detect("struct Vec3 {\n  float x;\n  Vec3 operator+(const Vec3& o) const;\n};\n") == .cpp)
        #expect(detect("constexpr int kMax = 3;\n") == .cpp)
        #expect(detect("inline void *none() { return nullptr; }\n") == .cpp)
        #expect(detect("typedef NS_ENUM(NSInteger, Mode) { ModeA };\n") == .objectiveC)
        #expect(detect("#include <Foundation/Foundation.h>\nextern int x;\n") == .objectiveC)
        #expect(detect("struct class *lookup(const char *name);\n") == .c)
        #expect(detect("int operator;\nint a = b & c;\n") == .c)
        #expect(detect("/* NS_ENUM nullptr */\nstruct point { int x; };\n") == .c)
    }
}
