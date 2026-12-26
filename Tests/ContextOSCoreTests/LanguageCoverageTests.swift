import Foundation
import Testing
@testable import ContextOSCore

@Suite("Language detection and declarations")
struct LanguageCoverageTests {
    private let parser = HeuristicParser()
    private func project(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-languages-\(UUID())")
        for (path, body) in files {
            let target = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: target, atomically: true, encoding: .utf8)
        }
        return root
    }
    private func names(_ parsed: ParsedFile, _ kind: SymbolKind) -> Set<String> {
        Set(parsed.symbols.filter { $0.kind == kind }.map(\.name))
    }

    @Test("C#, PHP, Dart and Scala are detected, named and parsed as code")
    func newExtensions() {
        #expect(Language.detect(fromExtension: "cs") == .csharp)
        #expect(Language.detect(fromExtension: "PHP") == .php)
        #expect(Language.detect(fromExtension: "dart") == .dart)
        #expect(Language.detect(fromExtension: "scala") == .scala)
        #expect(Language.detect(fromExtension: "sc") == .scala)
        #expect(Language.detect(fromExtension: "vue") == .vue)
        #expect([Language.csharp, .php, .dart, .scala].map(\.displayName) == ["C#", "PHP", "Dart", "Scala"])
        #expect(Language.allCases.filter { $0 != .unknown }.allSatisfy { parser.supports($0) && $0.isCode })
    }

    @Test("`.h` headers are classified from code, ignoring comments and literals")
    func headerClassification() {
        #expect(Language.detect(fromExtension: "h", source: "#import <Foundation/Foundation.h>\n") == .objectiveC)
        #expect(Language.detect(fromExtension: "h", source: "@protocol Loading\n@end\n") == .objectiveC)
        #expect(Language.detect(fromExtension: "H", source: "namespace core {\nclass Renderer;\n}\n") == .cpp)
        #expect(Language.detect(fromExtension: "h", source: "template <typename T> T largest(T a, T b);\n") == .cpp)
        #expect(Language.detect(fromExtension: "h", source: "struct Widget {\npublic:\n  int size;\n};\n") == .cpp)
        #expect(Language.detect(fromExtension: "h", source: "inline int pick() { return std::max(1, 2); }\n") == .cpp)
        let c = "#ifdef __cplusplus\nextern \"C\" {\n#endif\n// class Foo, namespace bar, @interface Baz\n/* template<T> */\nconst char *s = \"std::string\";\nint myclass ;\nstruct point { int x; };\nint add(int a, int b);\n"
        #expect(Language.detect(fromExtension: "h", source: c) == .c)
        #expect(Language.detect(fromExtension: "hpp", source: "int x;") == .cpp)
        #expect(Language.detect(fromExtension: "h") == .cpp) // the scanner's cheap default is unchanged
    }

    @Test("Indexed headers keep one content-derived language for stats, storage and parsing")
    func indexedHeaders() throws {
        let root = try project([
            "objc/Downloader.h": "#import <Foundation/Foundation.h>\n@interface Downloader : NSObject\n- (void)start;\n@end\n",
            "cpp/engine.h": "namespace core {\nclass Renderer {\npublic:\n    void draw();\n};\n}\n",
            "c/point.h": "struct point {\n    int x;\n};\nint add(int a, int b);\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let stats = try Indexer().index(projectRoot: root)
        #expect(stats.byLanguage == [.objectiveC: 1, .cpp: 1, .c: 1])
        let store = try Indexer.openStore(forProjectRoot: root)
        let stored = Dictionary(uniqueKeysWithValues: try store.allFiles().map { ($0.relativePath, $0.language) })
        #expect(stored == ["objc/Downloader.h": .objectiveC, "cpp/engine.h": .cpp, "c/point.h": .c])
        #expect(try store.fileCountByLanguage() == stats.byLanguage)
        #expect(try store.symbols(forPaths: ["objc/Downloader.h"])["objc/Downloader.h"]?.contains { $0.name == "Downloader" && $0.kind == .type } == true)
        #expect(try Indexer().index(projectRoot: root).byLanguage == stats.byLanguage) // unchanged files report the stored value
    }

    @Test("A previous parser revision reparses existing rows once")
    func parserRevisionRefresh() throws {
        let root = try project(["Downloader.h": "@interface Downloader : NSObject\n@end\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        try Indexer().index(projectRoot: root)
        // Simulate an index written before headers were classified by content.
        let store = try Indexer.openStore(forProjectRoot: root)
        var stale = try #require(try store.allFiles().first)
        try store.deleteFile(id: try #require(stale.id))
        stale.id = nil; stale.language = .cpp
        let id = try store.insertFile(stale)
        try store.setChangeStamp(try ProjectScanner().scan(root: root).first?.changeStamp, fileID: id)
        #expect(try Indexer().index(projectRoot: root).byLanguage == [.cpp: 1])
        try store.setParserRevision("lexical-declarations-5")
        #expect(try Indexer().index(projectRoot: root).byLanguage == [.objectiveC: 1])
        #expect(try store.allFiles().map(\.language) == [.objectiveC])
        #expect(try store.parserRevision() == HeuristicParser.cacheRevision)
    }

    @Test("C# usings, types and methods; calls, control flow and locals are not declarations")
    func csharp() {
        let source = """
        using System;
        using static System.Math;
        using Json = System.Text.Json;
        global using System.Linq;
        namespace App.Services
        {
            public record struct Point(int X, int Y);
            public sealed class AuthService : IAuthService
            {
                public AuthService(ILogger logger) { }
                public async Task<bool> VerifyAsync(string token)
                {
                    var result = Compute(token);
                    if (result) { return true; }
                    new Audit(token);
                    return await Task.FromResult(false);
                }
                public int Count() =>
                    42;
                Dictionary<string, int> Build() { return new(); }
            }
            interface IAuthService { }
        }
        """
        let parsed = parser.parse(source: source, language: .csharp)
        #expect(parsed.imports.map(\.module) == ["System", "System.Math", "System.Text.Json", "System.Linq"])
        #expect(names(parsed, .type) == ["Point", "AuthService", "IAuthService"])
        #expect(names(parsed, .method) == ["AuthService", "VerifyAsync", "Count", "Build"])
        let count = parsed.symbols.first { $0.name == "Count" }
        #expect(count.map { $0.endLine == $0.line + 1 } == true)
        let verify = parsed.symbols.first { $0.name == "VerifyAsync" }
        #expect(verify.map { $0.endLine == $0.line + 6 } == true)
    }

    @Test("PHP use/require imports, types and functions; `#` and `//` comments are masked")
    func php() {
        let source = """
        <?php
        namespace App\\Http;

        use App\\Models\\User;
        use function App\\Support\\helper;
        require_once __DIR__ . '/bootstrap.php';
        include 'config.php';

        # function commentedOut() {}
        // function alsoCommented() {}
        #[Attribute]
        final class UserController extends Controller
        {
            public static function show(int $id): User
            {
                return User::find($id); # trailing { comment
            }
            private function &reference() { return $this->x; }
        }
        interface Renderable {}
        trait Loggable {}
        enum Status: string {}
        function helper($x) { return array_map(function ($y) { return $y; }, $x); }
        """
        let parsed = parser.parse(source: source, language: .php)
        #expect(parsed.imports.map(\.module) == ["App\\Models\\User", "App\\Support\\helper", "/bootstrap.php", "config.php"])
        #expect(names(parsed, .type) == ["UserController", "Renderable", "Loggable", "Status"])
        #expect(names(parsed, .function) == ["show", "reference", "helper"])
        let show = parsed.symbols.first { $0.name == "show" }
        #expect(show.map { $0.endLine == $0.line + 3 } == true)
    }

    @Test("Dart imports, types, getters and functions; widget calls are not declarations")
    func dart() {
        let source = """
        import 'package:app/src/auth.dart';
        import '../utils.dart' as utils;
        export 'src/model.dart';
        part 'user.g.dart';

        abstract class Repository<T> {
          Future<T?> find(String id);
        }
        mixin Logging on Object {}
        extension StringX on String {
          bool get isBlank => trim().isEmpty;
        }
        extension on int {}
        enum Status { active, inactive }
        class UserService extends Repository<User> with Logging {
          UserService(this.client);
          factory UserService.fromJson(Map<String, dynamic> json) {
            return UserService(json['client']);
          }
          @override
          Future<User?> find(String id) async {
            setState(() {
              print(id);
            });
            return null;
          }
          Map<String, int> counts() => {};
          void reset() { _cache.clear(); }
        }
        Future<void> main() async {
          runApp(const App());
        }
        """
        let parsed = parser.parse(source: source, language: .dart)
        #expect(parsed.imports.map(\.module) == ["package:app/src/auth.dart", "../utils.dart", "src/model.dart", "user.g.dart"])
        #expect(names(parsed, .type) == ["Repository", "Logging", "StringX", "Status", "UserService"])
        #expect(names(parsed, .function) == ["isBlank", "fromJson", "find", "counts", "reset", "main"])
        let find = parsed.symbols.last { $0.name == "find" }
        #expect(find.map { $0.endLine == $0.line + 5 } == true)
    }

    @Test("Scala imports and declarations; expression bodies end at the dedent")
    func scala() {
        let source = """
        package app.auth

        import app.crypto.Signer
        import scala.collection.mutable.{Map, Set}

        sealed trait Token
        case class Bearer(value: String) extends Token
        object Verifier {
          def verify(token: Token): Boolean =
            token match {
              case Bearer(v) => v.nonEmpty
            }
          def short(x: Int): Int = x + 1
          def block(x: Int): Int = {
            val y = x * 2
            y + 1
          }
          def abstractLike: Int
          private def helper(
            a: Int,
            b: Int
          ): Int = a + b
        }
        """
        let parsed = parser.parse(source: source, language: .scala)
        #expect(parsed.imports.map(\.module) == ["app.crypto.Signer", "scala.collection.mutable."])
        #expect(names(parsed, .type) == ["Token", "Bearer", "Verifier"])
        let ends = Dictionary(uniqueKeysWithValues: parsed.symbols.map { ($0.name, $0.endLine) })
        #expect(ends["verify"] == 12)
        #expect(ends["short"] == 13)
        #expect(ends["block"] == 17)
        #expect(ends["abstractLike"] == 18)
        #expect(ends["helper"] == 22)
        #expect(ends["Token"] == 6)
        #expect(ends["Bearer"] == 7)
        #expect(ends["Verifier"] == 23)
    }

    @Test("Go import blocks, Rust `pub use`/`mod x;` and Java static imports are import edges")
    func importForms() {
        let go = parser.parse(source: """
        package main

        import (
        \t"fmt"
        \tauth "example.com/app/internal/auth"
        \t_ "example.com/app/internal/driver" // side effects
        \t. "example.com/app/internal/dot"
        )
        import single "example.com/app/pkg/single"

        func main() { fmt.Println(auth.Verify("x")) }
        """, language: .go)
        #expect(go.imports.map(\.module) == ["fmt", "example.com/app/internal/auth", "example.com/app/internal/driver",
                                              "example.com/app/internal/dot", "example.com/app/pkg/single"])
        #expect(go.symbols.map(\.name) == ["main"])
        let rust = parser.parse(source: """
        use std::collections::HashMap;
        pub use crate::auth::verify;
        pub(crate) use self::model::User;
        use ::serde::Deserialize;
        mod auth;
        pub mod model;
        mod tests {
        }
        """, language: .rust)
        #expect(rust.imports.map(\.module) == ["std::collections::HashMap", "crate::auth::verify", "self::model::User",
                                                "serde::Deserialize", "auth", "model"])
        let java = parser.parse(source: "import static com.foo.Bar.method;\nimport com.foo.*;\n", language: .java)
        #expect(java.imports.map(\.module) == ["com.foo.Bar.method", "com.foo."])
    }

    @Test("Slicing a new language keeps the matched body and elides the rest")
    func slicing() {
        let filler = (0..<45).map { "    public int Unused\($0)()\n    {\n        return \($0);\n    }" }.joined(separator: "\n")
        let source = "using System;\npublic class Auth\n{\n    public bool Verify(string token)\n    {\n        return token == \"REQUIRED_CSHARP\";\n    }\n\(filler)\n}\n"
        let result = CodeSlicer().slice(source: source, language: .csharp, terms: ["verify"])
        #expect(result.sliced)
        #expect(result.content.contains("REQUIRED_CSHARP"))
        #expect(!result.content.contains("return 44;"))
        #expect(result.content.contains("// …"))
    }

    @Test("A sliced C# method keeps the fields and properties it reads")
    func csharpMembers() {
        let filler = (0..<45).map { "        public int Unused\($0)()\n        {\n            return \($0);\n        }" }.joined(separator: "\n")
        let source = """
        namespace Shop
        {
            public class PaymentService
            {
                private readonly decimal _limit = 1_000_000m;
                private const string Currency = "KRW";
                private static int _unusedCounter;
                public decimal Fee { get; set; } = 0.03m;
                public bool Enabled
                {
                    get { return _enabled; }
                }
                private bool _enabled = true;
                public string Label => Currency + " pay";

                public decimal Charge(decimal amount)
                {
                    if (!Enabled || amount > _limit) throw new InvalidOperationException(Label);
                    return amount * (1 + Fee);
                }
        \(filler)
            }
        }
        """
        let result = CodeSlicer().slice(source: source, language: .csharp, terms: ["charge"])
        #expect(result.sliced)
        for line in ["private readonly decimal _limit = 1_000_000m;", "public decimal Fee { get; set; } = 0.03m;",
                     "get { return _enabled; }", "private bool _enabled = true;", "public string Label => Currency + \" pay\";",
                     "private const string Currency = \"KRW\";"] {
            #expect(result.content.contains(line), "\(line)")
        }
        #expect(!result.content.contains("_unusedCounter"))
        #expect(!result.content.contains("return 44;"))
    }
}

@Suite("Project import resolution")
struct ImportResolutionTests {
    @Test("tsconfig JSONC baseUrl and paths resolve aliases, exact keys and baseUrl imports")
    func typeScriptAliases() throws {
        let json = """
        // project settings
        {
          "compilerOptions": {
            /* aliases */
            "baseUrl": "./src",
            "outDir": "dist//*not a comment*/",
            "paths": {
              "@/*": ["./*",],   // relative to baseUrl
              "@lib/*": ["lib/*", "vendor-lib/*"],
              "@lib/special/*": ["special/*"],
              "config": ["config/index.ts"],
              "format": ["nowhere/format"],
            },
          },
        }
        """
        let config = try #require(ModuleConfiguration.typeScript(Data(json.utf8)))
        #expect(config.baseURL == "src")
        #expect(config.aliasTargets(for: "@/auth/login") == ["src/auth/login"])
        #expect(config.aliasTargets(for: "@lib/special/x") == ["src/special/x"])
        #expect(config.aliasTargets(for: "config") == ["src/config/index.ts"])
        #expect(config.aliasTargets(for: "react") == nil)
        let paths = ["src/auth/login.ts", "src/vendor-lib/b.tsx", "src/config/index.ts", "src/utils/format.ts",
                     "other/login.ts", "src/special/x/index.ts"]
        let resolver = ProjectModuleResolver(paths: paths, configuration: config)
        #expect(resolver.resolve("@/auth/login", from: "src/app.ts", language: .typescript) == "src/auth/login.ts")
        #expect(resolver.resolve("@lib/b", from: "src/app.ts", language: .typescript) == "src/vendor-lib/b.tsx")
        #expect(resolver.resolve("@lib/special/x", from: "src/app.ts", language: .javascript) == "src/special/x/index.ts")
        #expect(resolver.resolve("config", from: "src/app.ts", language: .typescript) == "src/config/index.ts")
        #expect(resolver.resolve("utils/format", from: "src/app.ts", language: .typescript) == "src/utils/format.ts")
        // A matched alias that names no file is local and is never replaced by a same-stem file.
        #expect(resolver.resolve("format", from: "src/app.ts", language: .typescript) == nil)
        // Without an alias a bare name is a package: a file that only shares it is not guessed.
        #expect(ProjectModuleResolver(paths: paths).resolve("format", from: "src/app.ts", language: .typescript) == nil)
        #expect(resolver.resolve("@/missing", from: "src/app.ts", language: .typescript) == nil)
        #expect(resolver.isLocal("@/missing", language: .typescript))
        #expect(!resolver.isLocal("react", language: .typescript))
        #expect(resolver.resolve("@/../../outside", from: "src/app.ts", language: .typescript) == nil)
        let secret = ProjectModuleResolver(paths: [".ssh/key.ts"], configuration: ModuleConfiguration(aliases: [.init(key: "@keys/*", targets: [".ssh/*"])]))
        #expect(secret.resolve("@keys/key", from: "a.ts", language: .typescript) == nil)
    }

    @Test("Unparseable or out-of-root configs leave resolution as before")
    func invalidTypeScriptConfig() {
        #expect(ModuleConfiguration.typeScript(Data("{ \"compilerOptions\": { ".utf8)) == nil)
        #expect(ModuleConfiguration.typeScript(Data("[1, 2]".utf8)) == nil)
        #expect(ModuleConfiguration.typeScript(Data(#"{"compilerOptions": {"baseUrl": "../outside", "paths": {"@/*": ["*"]}}}"#.utf8)) == ModuleConfiguration.none)
        #expect(ModuleConfiguration.typeScript(Data(#"{"extends": "./base.json"}"#.utf8)) == ModuleConfiguration.none)
        #expect(ModuleConfiguration.typeScript(Data(repeating: 32, count: ModuleConfiguration.maximumBytes + 1)) == nil)
        let plain = ProjectModuleResolver(paths: ["src/a.ts", "src/b/index.tsx"])
        #expect(plain.resolve("./a", from: "src/x.ts", language: .typescript) == "src/a.ts")
        #expect(plain.resolve("src/b", from: "x.ts", language: .typescript) == "src/b/index.tsx")
        #expect(plain.resolve("@/a", from: "src/x.ts", language: .typescript) == nil)
        #expect(!plain.isLocal("@/a", language: .typescript))
    }

    @Test("Python absolute imports also resolve a root src layout")
    func pythonSourceLayout() {
        let resolver = ProjectModuleResolver(paths: ["src/pkg/mod.py", "src/pkg/sub/__init__.py", "tests/test_mod.py"])
        #expect(resolver.resolve("pkg.mod", from: "tests/test_mod.py", language: .python) == "src/pkg/mod.py")
        #expect(resolver.resolve("pkg.sub", from: "app.py", language: .python) == "src/pkg/sub/__init__.py")
        #expect(resolver.resolve("pkg.missing", from: "app.py", language: .python) == nil)
    }

    @Test("go.mod imports name package directories; several files or external packages are not guessed")
    func goPackages() {
        #expect(ModuleConfiguration.goModule("// comment\nmodule example.com/app // trailing\n\ngo 1.22\n") == "example.com/app")
        #expect(ModuleConfiguration.goModule("module \"example.com/quoted\"\n") == "example.com/quoted")
        #expect(ModuleConfiguration.goModule("go 1.22\nmodulex foo\n") == nil)
        let paths = ["internal/auth/verify.go", "internal/auth/token.go", "internal/auth/verify_test.go",
                     "pkg/single/single.go", "pkg/single/single_test.go", "main.go", "fmt.go"]
        let resolver = ProjectModuleResolver(paths: paths, configuration: ModuleConfiguration(goModule: "example.com/app"))
        #expect(resolver.goPackage("example.com/app/internal/auth")?.files == ["internal/auth/token.go", "internal/auth/verify.go"])
        #expect(resolver.goPackage("example.com/app")?.files == ["fmt.go", "main.go"])
        #expect(resolver.goPackage("example.com/application/x") == nil)
        #expect(resolver.resolve("example.com/app/pkg/single", from: "main.go", language: .go) == "pkg/single/single.go")
        #expect(resolver.resolve("example.com/app/internal/auth", from: "main.go", language: .go) == nil)
        #expect(resolver.resolve("fmt", from: "main.go", language: .go) == nil)
        #expect(resolver.isLocal("example.com/app/missing", language: .go))
        // Without a go.mod nothing says where a package is, so `fmt` stays the standard library's.
        #expect(ProjectModuleResolver(paths: paths).resolve("fmt", from: "main.go", language: .go) == nil)
    }

    @Test("Java and Kotlin imports need a unique package-path suffix; wildcards resolve to nothing")
    func jvmImports() {
        let resolver = ProjectModuleResolver(paths: [
            "app/src/main/java/com/foo/Bar.java", "lib/src/main/kotlin/com/foo/util/Strings.kt",
            "other/Bar.kt", "a/com/dup/Twin.java", "b/com/dup/Twin.kt", "Main.java"
        ])
        #expect(resolver.resolve("com.foo.Bar", from: "x/Main.java", language: .java) == "app/src/main/java/com/foo/Bar.java")
        #expect(resolver.resolve("com.foo.util.Strings", from: "x/Main.kt", language: .kotlin) == "lib/src/main/kotlin/com/foo/util/Strings.kt")
        #expect(resolver.resolve("com.foo.Bar.method", from: "x/Main.java", language: .java) == "app/src/main/java/com/foo/Bar.java")
        #expect(resolver.resolve("com.foo.", from: "x/Main.java", language: .java) == nil)
        #expect(resolver.resolve("com.foo.*", from: "x/Main.kt", language: .kotlin) == nil)
        #expect(resolver.resolve("com.dup.Twin", from: "x/Main.java", language: .java) == nil)
        #expect(resolver.resolve("org.other.Bar", from: "x/Main.kt", language: .kotlin) == nil)
    }

    @Test("Rust crate, self, super and `mod` paths map to unique module files")
    func rustModules() {
        let resolver = ProjectModuleResolver(paths: [
            "src/main.rs", "src/a.rs", "src/a/b.rs", "src/c/mod.rs", "src/d.rs", "src/d/mod.rs",
            "src/net.rs", "src/net/http.rs", "src/hashmap.rs", "src/x.rs"
        ])
        func resolve(_ module: String, _ from: String = "src/main.rs") -> String? { resolver.resolve(module, from: from, language: .rust) }
        #expect(resolve("crate::a::b::Item") == "src/a/b.rs")
        #expect(resolve("crate::c::Thing") == "src/c/mod.rs")
        #expect(resolve("crate::a::Item") == "src/a.rs")
        #expect(resolve("crate::d::Item") == nil) // d.rs and d/mod.rs
        #expect(resolve("x") == "src/x.rs") // `mod x;` beside main.rs
        #expect(resolve("http", "src/net.rs") == "src/net/http.rs") // a non-mod.rs file owns net/
        #expect(resolve("super::Item", "src/net/http.rs") == "src/net.rs")
        #expect(resolve("super::super::a::b", "src/net/http.rs") == "src/a/b.rs")
        #expect(resolve("self::b::Item", "src/a.rs") == "src/a/b.rs")
        #expect(resolve("std::collections::HashMap") == nil) // previously the unique stem hashmap.rs
        #expect(resolve("crate::") == nil)
        #expect(resolve("crate::a::b", "tools/build.rs") == nil) // no crate source directory
        #expect(resolver.isLocal("crate::missing::Item", language: .rust))
    }
}

@Suite("Configured cross-file dependencies")
struct ConfiguredDependencyTests {
    private let service = ContextService(useGitSignals: false)
    private func project(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-configured-\(UUID())")
        for (path, body) in files {
            let target = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: target, atomically: true, encoding: .utf8)
        }
        return root
    }
    private var tsNoise: String { (0..<70).map { "\nfunction unused\($0)() { return 'UNRELATED_NOISE'; }\n" }.joined() }
    private var pyNoise: String { (0..<70).map { "\ndef unused\($0)():\n    return 'UNRELATED_NOISE'\n" }.joined() }
    private var goNoise: String { (0..<70).map { "\nfunc unused\($0)() string { return \"UNRELATED_NOISE\" }\n" }.joined() }
    private let tsconfig = "{\n  // JSONC\n  \"compilerOptions\": {\n    \"baseUrl\": \".\",\n    \"paths\": { \"@/*\": [\"src/*\"], \"#lib/*\": [\"lib/*\"], },\n  },\n}\n"

    @Test("A tsconfig alias delivers the aliased helper, never a same-named file elsewhere")
    func typeScriptAlias() throws {
        let root = try project([
            "tsconfig.json": tsconfig,
            "src/login.ts": "import { verify } from '@/auth/crypto';\nexport const login = (token: string) => verify(token);\n" + tsNoise,
            "src/auth/crypto.ts": "export const verify = (token: string) => 'REQUIRED_ALIAS_CHECK';\n" + tsNoise,
            "other/crypto.ts": "export const verify = () => 'WRONG_DIRECTORY';\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "login", projectRoot: root, tokenBudget: 250)
        #expect(result.bundle.contains("REQUIRED_ALIAS_CHECK"))
        #expect(!result.bundle.contains("WRONG_DIRECTORY"))
        #expect(result.selection.omissions.isEmpty)
        #expect(result.deliveredTokens <= 250)
        let plan = try service.relevantContext(query: "login", projectRoot: root, tokenBudget: 250)
        #expect(plan.included.map(\.path) == result.selection.included.map(\.path))
    }

    @Test("An unresolved configured alias is reported, and a broken tsconfig keeps today's behavior")
    func unresolvedAlias() throws {
        let missing = try project([
            "tsconfig.json": tsconfig,
            "login.ts": "import { verify } from '#lib/crypto';\nexport const login = (token: string) => verify(token);\n",
            "other/crypto.ts": "export const verify = () => 'WRONG_FALLBACK';\n"
        ])
        defer { try? FileManager.default.removeItem(at: missing) }
        let reported = try service.optimizedBundle(query: "login", projectRoot: missing, tokenBudget: 250)
        #expect(!reported.bundle.contains("WRONG_FALLBACK"))
        #expect(reported.selection.omissions.joined().contains("#lib/crypto"))

        let broken = try project([
            "tsconfig.json": "{ \"compilerOptions\": { \"paths\": { \"@/*\": [\"src/*\"] ",
            "login.ts": "import { verify } from '@/crypto';\nexport const login = (token: string) => verify(token);\n",
            "src/crypto.ts": "export const verify = () => 'UNREAD_WITHOUT_CONFIG';\n"
        ])
        defer { try? FileManager.default.removeItem(at: broken) }
        let fallback = try service.optimizedBundle(query: "login", projectRoot: broken, tokenBudget: 250)
        #expect(!fallback.bundle.contains("UNREAD_WITHOUT_CONFIG"))
        #expect(fallback.selection.omissions.joined().contains("@/crypto"))
    }

    @Test("Python absolute imports reach a src-layout package")
    func pythonSourceLayout() throws {
        let root = try project([
            "app.py": "from pkg.crypto import verify\ndef login(token):\n    return verify(token)\n" + pyNoise,
            "src/pkg/__init__.py": "\n",
            "src/pkg/crypto.py": "def verify(token):\n    return 'REQUIRED_SRC_LAYOUT'\n" + pyNoise,
            "other/crypto.py": "def verify(token):\n    return 'WRONG_DIRECTORY'\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "login", projectRoot: root, tokenBudget: 250)
        #expect(result.bundle.contains("REQUIRED_SRC_LAYOUT"))
        #expect(!result.bundle.contains("WRONG_DIRECTORY"))
        #expect(result.selection.omissions.isEmpty)
        #expect(result.deliveredTokens <= 250)
    }

    @Test("Go selectors resolve to the declaring file of the go.mod package, not another directory")
    func goPackageSelector() throws {
        let root = try project([
            "go.mod": "module example.com/app\n\ngo 1.22\n",
            "cmd/server/main.go": "package main\n\nimport (\n\t\"fmt\"\n\tauthz \"example.com/app/internal/auth\"\n)\n\nfunc Serve(token string) {\n\tfmt.Println(authz.Verify(token))\n}\n\nfunc Audit() {\n\tauthz.Missing()\n}\n" + goNoise,
            "internal/auth/verify.go": "package auth\n\nfunc Verify(token string) bool {\n\treturn token == \"REQUIRED_GO_VERIFY\"\n}\n" + goNoise,
            "internal/auth/session.go": "package auth\n\nfunc Session() string {\n\treturn \"WRONG_SAME_PACKAGE_FILE\"\n}\n",
            "pkg/auth/verify.go": "package auth\n\nfunc Verify(token string) bool {\n\treturn token == \"WRONG_DIRECTORY\"\n}\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try service.optimizedBundle(query: "Serve", projectRoot: root, tokenBudget: 250)
        #expect(result.bundle.contains("REQUIRED_GO_VERIFY"))
        #expect(!result.bundle.contains("WRONG_DIRECTORY"))
        #expect(!result.bundle.contains("WRONG_SAME_PACKAGE_FILE"))
        #expect(result.selection.omissions.isEmpty)
        #expect(result.deliveredTokens <= 250)
        let missing = try service.optimizedBundle(query: "Audit", projectRoot: root, tokenBudget: 250)
        #expect(missing.selection.omissions.joined().contains("example.com/app/internal/auth.Missing"))
        #expect(!missing.bundle.contains("WRONG_DIRECTORY"))
    }
}
