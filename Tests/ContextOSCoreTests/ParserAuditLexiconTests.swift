import Foundation
import Testing
@testable import ContextOSCore

/// Declarations as `name first-last`, in source order.
func parserAuditOutline(_ source: String, _ language: Language) -> [String] {
    HeuristicParser().parse(source: source, language: language).symbols.map { "\($0.name) \($0.line)-\($0.endLine)" }
}

/// Strings, comments and regular expressions are read by each language's own
/// rules. A quote or comment read wrongly hides every declaration after it.
@Suite("Parser audit: comments and literals")
struct ParserAuditLexiconTests {
    private func uncertain(_ source: String, _ language: Language) -> Bool {
        SourceLexicon(source: source, language: language).uncertain
    }

    @Test("Only nesting languages count `/*` inside a block comment")
    func blockComments() {
        let comment = "/* serves /api/* and public/*.html */\n"
        #expect(parserAuditOutline(comment + "function send() {\n  return 1\n}\n", .javascript) == ["send 2-4"])
        #expect(parserAuditOutline(comment + "export function send() {\n  return 1\n}\n", .typescript) == ["send 2-4"])
        #expect(parserAuditOutline(comment + "func Send() int {\n\treturn 1\n}\n", .go) == ["Send 2-4"])
        #expect(parserAuditOutline(comment + "class Sender {\n}\n", .java) == ["Sender 2-3"])
        #expect(parserAuditOutline(comment + "int send_all(int a) {\n  return a;\n}\n", .c) == ["send_all 2-4"])
        #expect(parserAuditOutline(comment + "class Sender\n{\n}\n", .csharp) == ["Sender 2-4"])
        #expect(parserAuditOutline("<?php\n" + comment + "function send() {\n}\n", .php) == ["send 3-4"])
        // These nest: the inner comment must not end the outer one.
        let nested = "/* a /* b */ class Hidden {} */\n"
        #expect(parserAuditOutline(nested + "func send() {\n}\n", .swift) == ["send 2-3"])
        #expect(parserAuditOutline(nested + "fn send() {\n}\n", .rust) == ["send 2-3"])
        #expect(parserAuditOutline(nested + "fun send() {\n}\n", .kotlin) == ["send 2-3"])
        #expect(parserAuditOutline(nested + "void send() {\n}\n", .dart) == ["send 2-3"])
        #expect(parserAuditOutline(nested + "def send() = {\n}\n", .scala) == ["send 2-3"])
        #expect(uncertain("/* open\nfunction send() {}\n", .javascript))
    }

    @Test("An apostrophe in JSX text opens no string")
    func jsxText() {
        let source = """
        export function LoginPanel() {
          return <p title="it's">You don't have an account</p>
        }
        export function SignupPanel({ name }: Props) {
          const label = name ? 'a' : "}"
          return (
            <>
              <Field.Row icon={<Icon name='x' />} {...rest}>can't // stop {name.map(n => <b key={n}>{n}'s</b>)}</Field.Row>
            </>
          )
        }
        const after = <T,>(value: T) => value
        """
        #expect(parserAuditOutline(source, .typescript) == ["LoginPanel 1-3", "SignupPanel 4-11", "after 12-12"])
        #expect(parserAuditOutline(source, .javascript).prefix(2) == ["LoginPanel 1-3", "SignupPanel 4-11"])
        #expect(!uncertain(source, .typescript))
        // One apostrophe, the file stays certain and `{…}` stays code.
        let one = "function Empty() {\n  return <p>It's {count}</p>\n}\nfunction total() {\n  return 1\n}\n"
        #expect(parserAuditOutline(one, .javascript) == ["Empty 1-3", "total 4-6"])
        #expect(SourceLexicon(source: one, language: .javascript).codeLines[1].contains("{count}"))
        // Comparisons, generics and type assertions are not elements.
        let plain = "const a = b < c && d > 'x'\nconst m = new Map<string, number>()\nfunction next() {\n  return f<T>('x')\n}\n"
        #expect(parserAuditOutline(plain, .typescript) == ["next 3-5"])
    }

    @Test("A quote without a partner ends with its line where strings cannot span lines")
    func unclosedQuotes() {
        let js = "const a = 'open\nfunction later() {\n  return 1\n}\n"
        #expect(parserAuditOutline(js, .javascript) == ["later 2-4"])
        #expect(uncertain(js, .javascript)) // still reported: slices fall back to the whole file
        #expect(parserAuditOutline("let a = \"open\nfunc later() {\n}\n", .swift) == ["later 2-3"])
        // Ruby, PHP and Rust strings do span lines.
        let multi = "x = \"first\ndef hidden\n\"\ndef shown\n  1\nend\n"
        #expect(parserAuditOutline(multi, .ruby) == ["shown 4-6"])
        #expect(!uncertain(multi, .ruby))
        #expect(parserAuditOutline("const A: &str = \"one\nfn hidden() {\n\";\nfn shown() {\n}\n", .rust) == ["shown 4-5"])
        #expect(parserAuditOutline("<?php\n$a = 'one\nfunction hidden() {\n';\nfunction shown() {\n}\n", .php) == ["shown 5-6"])
    }

    @Test("A backslash escapes only in strings that have escapes")
    func rawStrings() {
        #expect(parserAuditOutline("func Path() string {\n\treturn `C:\\data\\`\n}\nfunc Next() int {\n\treturn 1\n}\n", .go) == ["Path 1-3", "Next 4-6"])
        #expect(parserAuditOutline("fn path() -> &'static str {\n    r\"C:\\data\\\"\n}\nfn next() {\n}\n", .rust) == ["path 1-3", "next 4-5"])
        #expect(parserAuditOutline("fn link() -> &'static str {\n    r#\"<a href=\"{\">\"#\n}\nfn next() {\n}\n", .rust) == ["link 1-3", "next 4-5"])
        #expect(parserAuditOutline("String path() {\n  return r'C:\\';\n}\nint next() {\n  return 1;\n}\n", .dart) == ["path 1-3", "next 4-6"])
        #expect(parserAuditOutline("class A {\n    string P() { return @\"C:\\\"; }\n    string Q() { return @\"say \"\"{\"\" \"; }\n    int N() { return 1; }\n}\n", .csharp)
                == ["A 1-5", "P 2-2", "Q 3-3", "N 4-4"])
        #expect(parserAuditOutline("const char *p = R\"x(\" { )\" )x\";\nint next(int a) {\n  return a;\n}\n", .cpp) == ["next 2-4"])
        // Ordinary strings still escape their quote.
        #expect(parserAuditOutline("func a() string {\n\treturn \"\\\"{\"\n}\nfunc b() {\n}\n", .go) == ["a 1-3", "b 4-5"])
        #expect(parserAuditOutline("fn a() -> &'static str {\n    \"\\\"{\"\n}\nfn b() {\n}\n", .rust) == ["a 1-3", "b 4-5"])
        #expect(parserAuditOutline("const a = `\\`{`\nfunction b() {\n}\n", .javascript) == ["b 2-3"])
    }

    @Test("Character literals, lifetimes, symbols and digit separators are told apart")
    func apostrophes() {
        #expect(parserAuditOutline("constexpr long kMax = 10'000'000;\nint clampBytes(int a) {\n  return a == '}' ? 1'0 : 0;\n}\nint next() {\n  return '\\'';\n}\n", .cpp)
                == ["clampBytes 2-4", "next 5-7"])
        #expect(parserAuditOutline("fn first<'a>(x: &'a str) -> char {\n    '{'\n}\nfn next() {\n}\n", .rust) == ["first 1-3", "next 4-5"])
        #expect(parserAuditOutline("object Keys {\n  val cols = df.select('name, 'age)\n  def close: Char = '}'\n  def next(x: Int): Int = x\n}\n", .scala)
                == ["Keys 1-5", "close 3-3", "next 4-4"])
        #expect(parserAuditOutline("class A {\n    char Open() { return '{'; }\n    int Next() { return 1; }\n}\n", .csharp) == ["A 1-4", "Open 2-2", "Next 3-3"])
        #expect(parserAuditOutline("fun open(): Char = '{'\nfun next() {\n}\n", .kotlin) == ["open 1-1", "next 2-3"])
    }

    @Test("Prose after #error, #pragma mark and #region opens no string")
    func directives() {
        #expect(parserAuditOutline("#ifndef OK\n#error this isn't supported\n#endif\nint total(int a) {\n  return a;\n}\n", .c) == ["total 4-6"])
        #expect(parserAuditOutline("#pragma mark - What's stored\n- (void)removeAll {\n}\n", .objectiveC) == ["removeAll 2-3"])
        #expect(parserAuditOutline("#region Don't touch\nclass A\n{\n}\n#endregion\n", .csharp) == ["A 2-4"])
        // `#define` bodies are code: their braces and strings still count.
        #expect(SourceLexicon(source: "#define GREETING \"it's {\"\n", language: .c).codeLines[0].contains("GREETING"))
    }

    @Test("Ruby heredocs, percent literals, regexes and globals")
    func rubyLiterals() {
        let source = """
        class Mailer
          def reminder(name)
            text = <<~EOS
              Don't forget
            end
              #{name}
            EOS
            text
          end
          def strip(text)
            text.gsub(/['"#]/, '').split %r{'/}
          end
          def quoted
            %q(it's (really) "fine")
          end
          def tail
            $' + $` + (?' + %w[a' b].first)
          end
          def ratio(a, b)
            a / b % (a)
          end
        end
        =begin
        def hidden's
        =end
        """
        #expect(parserAuditOutline(source, .ruby) == ["Mailer 1-22", "reminder 2-9", "strip 10-12", "quoted 13-15", "tail 16-18", "ratio 19-21"])
        #expect(!uncertain(source, .ruby))
        // `<<` with no terminator is an append.
        #expect(parserAuditOutline("list << ITEM\ndef next\n  1\nend\n", .ruby) == ["next 2-4"])
    }

    @Test("HTML and CSS outside `<?php … ?>` are not PHP")
    func phpMarkup() {
        let source = """
        <p>We'll be back { soon</p>
        <?php
        function render_header($title) {
            // the closing tag ends this comment too ?>
          <style> #header { color: red; } } </style>
          <h1>Don't <?= htmlspecialchars($title) ?></h1>
        <?php
            log_render($title);
        }
        #[Pure]
        function page_footer() {
            # don't
            return <<<HTML
              it's }
              HTML;
        }
        """
        #expect(parserAuditOutline(source, .php) == ["render_header 3-9", "page_footer 11-16"])
        #expect(!uncertain(source, .php))
        #expect(SourceLexicon(source: source, language: .php).codeLines[5].contains("htmlspecialchars($title)"))
    }

    @Test("A Python format specification is text, a dictionary key in a field is code")
    func formatSpecifications() {
        let source = "def show(self):\n    return f\"{id(self):#x} {row['a']:>{width}} {{#}}\"\n\ndef after():\n    return 1\n"
        #expect(parserAuditOutline(source, .python) == ["show 1-2", "after 4-5"])
        #expect(!uncertain(source, .python))
        let line = SourceLexicon(source: source, language: .python).codeLines[1]
        #expect(line.contains("id(self)") && line.contains("width") && line.contains("row["))
        #expect(!uncertain("x = rf'(\\{{)'\n", .python))
        #expect(SourceLexicon(source: "x = 1 # {it's}\n", language: .python).codeLines[0].trimmingCharacters(in: .whitespaces) == "x = 1")
    }

    @Test("`x! / 2` divides, `!/re/` negates a pattern, and Swift has regex literals")
    func regexOrDivision() {
        let source = "export function half(x?: number) {\n  return x! / 2 + y! / 3\n}\nexport const odd = (s: string) => !/['\"{]/.test(s)\nexport function after() {\n  return a[0]! / 2\n}\n"
        #expect(parserAuditOutline(source, .typescript) == ["half 1-3", "odd 4-4", "after 5-7"])
        #expect(!uncertain(source, .typescript))
        let swift = "func lookup() {\n    let a = /\"([^\"]+)\\{/\n    let b = #/\"{/x/#\n    let c = total / count / 2\n}\nfunc after() {\n}\n"
        #expect(parserAuditOutline(swift, .swift) == ["lookup 1-5", "after 6-7"])
        #expect(!uncertain(swift, .swift))
    }

    @Test("Carriage returns are line endings, not code")
    func carriageReturns() {
        let sources: [(Language, String)] = [
            (.python, "import os\n\ndef ship(a):\n    b = a\n\n    return b\n\ndef after():\n    return 1\n"),
            (.ruby, "class A\n  def ship\n    1\n\n    2\n  end\nend\n"),
            (.scala, "object A:\n  def ship(a: Int): Int =\n    val b = a\n\n    b\n"),
            (.go, "package a\n\nimport (\n\t\"fmt\"\n)\n\nfunc Ship() {\n\tfmt.Println()\n\n}\n"),
            (.javascript, "const ship = (a) =>\n\n  a + 1\n\nfunction after() {\n}\n"),
            (.cpp, "int A::ship(int a)\n{\n\n  return a;\n}\n")
        ]
        for (language, source) in sources {
            let expected = parserAuditOutline(source, language)
            #expect(!expected.isEmpty)
            #expect(parserAuditOutline(source.replacingOccurrences(of: "\n", with: "\r\n"), language) == expected, "\(language)")
        }
        let crlf = "import os\r\n\r\ndef ship(a):\r\n    b = a\r\n\r\n    return b\r\n" + (0..<50).map { "\r\ndef unused_\($0)():\r\n    return \($0)\r\n" }.joined()
        let result = CodeSlicer().slice(source: crlf, language: .python, terms: ["ship"])
        #expect(result.sliced && result.content.contains("return b"))
        #expect(result.totalLines == crlf.utf8.filter { $0 == 10 }.count + 1)
    }
}
