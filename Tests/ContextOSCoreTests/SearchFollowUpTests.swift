import XCTest
@testable import ContextOSCore

final class SearchFollowUpTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-followup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        try "[project]\nname = \"demo\"\n".write(to: root.appendingPathComponent("pyproject.toml"), atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// The names a shell command's search pattern wrote; nil when it is not a search worth following.
    private func names(_ command: String, output: String = "src/a.py:1: x\n") -> [String]? {
        SearchFollowUp.search(toolName: "Bash", toolInput: ["command": command],
                              toolResponse: ["stdout": output, "stderr": "", "interrupted": false], projectRoot: root)?.names
    }

    private func bash(_ command: String, output: String) -> SearchFollowUp.Search? {
        SearchFollowUp.search(toolName: "Bash", toolInput: ["command": command],
                              toolResponse: ["stdout": output, "stderr": "", "interrupted": false], projectRoot: root)
    }

    // MARK: Command and pattern

    func testSearchCommandsAndTheNamesTheirPatternsWrote() {
        XCTAssertEqual(names(#"grep -rn "promptSearch" Sources"#), ["promptSearch"])
        XCTAssertEqual(names(#"grep -rnw '\bload_paths\b' ."#), ["load_paths"])
        XCTAssertEqual(names(#"rg -n "func fooBar\(" -g '*.swift'"#), ["fooBar"])
        XCTAssertEqual(names(#"grep -rn "def login_user(" src"#), ["login_user"])
        XCTAssertEqual(names(#"cd src && grep -rn "fooBar" . 2>/dev/null | head -20"#), ["fooBar"])
        XCTAssertEqual(names(#"git grep -n HTTPClient"#), ["HTTPClient"])
        XCTAssertEqual(names(#"git --no-pager grep -n "parse_rows" -- src"#), ["parse_rows"])
        XCTAssertEqual(names(#"grep -rn "fooBar\|bazQux" ."#), ["fooBar", "bazQux"])
        XCTAssertEqual(names(#"grep -E -rn "fooBar|bazQux|io" ."#), ["fooBar", "bazQux"])
        XCTAssertEqual(names(#"grep -rn -e fooBar -e bazQux src"#), ["fooBar", "bazQux"])
        XCTAssertEqual(names(#"grep -rnA3 --include=*.py fooBar src || true"#), ["fooBar"])
        XCTAssertEqual(names(#"rg -t py -C 2 fooBar src"#), ["fooBar"])
        XCTAssertEqual(names("grep -rn fooBar src\n"), ["fooBar"])
        // Chained commands, as agents write them: every search is read.
        XCTAssertEqual(names(#"ls src; grep fooBar src"#), ["fooBar"])
        XCTAssertEqual(names(#"git status --short && grep -rn "fooBar" src | head -20"#), ["fooBar"])
        XCTAssertEqual(names(#"grep -n "def fooBar" -A8 src/a.py; grep -rn "_calc_total\|avg_loss" --include=*.py . ;"#),
                       ["fooBar", "_calc_total", "avg_loss"])
        // An alternative with more regex is skipped, the plain names kept.
        XCTAssertEqual(names(#"grep -rniE "sanitiz|safeSession|session.*file" src"#), ["safeSession"])
    }

    func testALeadingCdMayEndWithASemicolon() {
        // Agents write `cd <project>; …` as often as `cd <project> && …`.
        XCTAssertEqual(names(#"cd src; grep -rn "fooBar" . | head -20"#), ["fooBar"])
        XCTAssertEqual(names("cd \(root.path); sed -n 1,20p src/a.py; grep -rn fooBar src tests"), ["fooBar"])
        XCTAssertEqual(names("cd src\ngrep -rn fooBar ."), ["fooBar"])
        XCTAssertEqual(names(#"cd src; cd lib && grep -rn fooBar ."#), ["fooBar"])
        XCTAssertEqual(SearchFollowUp.shellSearch("cd src; grep -rn fooBar lib")?.locations, ["src", "src/lib", "lib"])
        XCTAssertEqual(SearchFollowUp.shellSearch("cd src && grep -rn fooBar lib")?.locations, ["src", "src/lib"])
        // The folder, and every path from it, must still be inside the project;
        // after `;` also from where the shell was, in case the `cd` failed.
        XCTAssertNil(names(#"cd /tmp; grep -rn fooBar ."#))
        XCTAssertNil(names(#"cd ..; grep -rn fooBar ."#))
        XCTAssertNil(names(#"cd src; grep -rn fooBar ../../other"#))
        XCTAssertNil(names(#"cd src; grep -rn fooBar ../docs"#))
        XCTAssertEqual(names(#"cd src && grep -rn fooBar ../docs"#), ["fooBar"])
        // Only a leading `cd`, and only joined by `&&` or `;`.
        XCTAssertNil(names(#"cd src || grep -rn fooBar ."#))
        XCTAssertNil(names(#"cd src | grep -rn fooBar ."#))
        XCTAssertNil(names(#"cd src; ls; cd lib; grep -rn fooBar ."#))
        XCTAssertNil(names(#"cd src;"#))
        // `cd -` is the previous folder, which may be anywhere.
        XCTAssertNil(names(#"cd -; grep -rn fooBar ."#))
        XCTAssertNil(names(#"cd - && grep -rn fooBar ."#))
        // `pushd` moves like `cd`, and is not read as one.
        XCTAssertNil(names(#"pushd /etc; grep -rn fooBar ."#))
        XCTAssertNil(names(#"pushd src && grep -rn fooBar . && popd"#))
        XCTAssertNil(names(#"grep -rn fooBar src; popd"#))
    }

    func testAFileListSearchIsNotFollowed() {
        // `-l` asks which files hold the name, not what the name is.
        for command in [
            #"grep -l fooBar src/a.py"#,
            #"grep -rl fooBar src"#,
            #"grep -lr fooBar src"#,
            #"grep -rln "fooBar" src | head"#,
            #"grep -r --files-with-matches fooBar src"#,
            #"rg -l fooBar src"#,
            #"rg --files-with-matches fooBar"#,
            #"git grep -l fooBar"#,
            #"git grep --name-only fooBar"#
        ] {
            XCTAssertNil(names(command, output: "src/a.py\n"), command)
            XCTAssertNil(names(command, output: ""), command)   // nor is its silence "found nowhere"
        }
        // Chained with another search, only that search's names are read, and
        // the command is chained: printing nothing is not "found nowhere".
        XCTAssertEqual(names(#"grep -rln "fooBar" tests | head; grep -n "def bazQux" src/a.py"#), ["bazQux"])
        let chained = bash(#"grep -rl fooBar tests; grep -rn bazQux src"#, output: "")
        XCTAssertEqual(chained?.names, ["bazQux"])
        XCTAssertEqual(chained?.isEmpty, false)
        // An `l` inside an option's value is not the flag; rg's `-L` follows links.
        XCTAssertEqual(names(#"grep -rn --include=*.l -e fooBar src"#), ["fooBar"])
        XCTAssertEqual(names(#"rg -n -tlua fooBar src"#), ["fooBar"])
        XCTAssertEqual(names(#"rg -L fooBar src"#), ["fooBar"])
    }

    func testAChainedCommandIsNeverReadAsAnEmptySearch() {
        let chained = bash(#"git status --short && grep -rn fooBar src"#, output: "")
        XCTAssertEqual(chained?.compound, true)
        XCTAssertEqual(chained?.isEmpty, false)
        XCTAssertEqual(bash(#"grep -rn fooBar src || true"#, output: "")?.isEmpty, true)
        XCTAssertEqual(bash(#"grep -rn fooBar src"#, output: "")?.compound, false)
    }

    func testCommandsThatAreNotASimpleSearchOfTheProjectAreLeftAlone() {
        for command in [
            #"grep -rn "TODO" ."#,                    // a plain word, not a code name
            #"grep -rn "foo.*Bar" ."#,                // more regex than a name
            #"grep -rn "fooBar(" -E ."#,              // an open ERE group
            #"grep -c fooBar src"#,                   // counts, not hits
            #"grep -rv fooBar src"#,                  // inverted
            #"grep -rl -f names.txt src"#,            // patterns from a file
            #"ls src; cd lib && grep fooBar ."#,      // a later cd is not followed
            #"grep -rn "foo.*Bar\|.*Baz" ."#,        // no alternative is a plain name
            #"grep fooBar src | wc -l"#,              // not hits any more
            #"grep fooBar $(ls)"#,                    // an expansion
            #"grep -rn fooBar /etc"#,                 // outside the project
            #"grep -rn fooBar ../other"#,
            #"cd /tmp && grep -rn fooBar ."#,
            #"grep -rn fooBar ~/code"#,
            #"echo fooBar"#,
            #"sed -n '1,20p' src/a.py"#
        ] {
            XCTAssertNil(names(command), command)
        }
        XCTAssertEqual(names(#"grep -rn fooBar \#(root.path)/src"#), ["fooBar"])
    }

    func testTheGrepToolAndItsOutputModes() {
        func grep(_ input: [String: Any], _ response: [String: Any]) -> SearchFollowUp.Search? {
            SearchFollowUp.search(toolName: "Grep", toolInput: input, toolResponse: response, projectRoot: root)
        }
        let content = grep(["pattern": "fooBar\\(", "output_mode": "content"],
                           ["mode": "content", "content": "src/a.py:3:fooBar(1)\n", "numLines": 1])
        XCTAssertEqual(content?.names, ["fooBar"])
        XCTAssertEqual(content?.hitLines, 1)
        let files = grep(["pattern": "fooBar"], ["mode": "files_with_matches", "filenames": ["src/a.py", "src/b.py"], "numFiles": 2])
        XCTAssertEqual(files?.hitLines, 2)
        XCTAssertEqual(grep(["pattern": "fooBar"], ["mode": "files_with_matches", "filenames": [], "numFiles": 0])?.isEmpty, true)
        XCTAssertNil(grep(["pattern": "fooBar", "output_mode": "count"], ["mode": "count", "content": "src/a.py:3"]))
        XCTAssertNil(grep(["pattern": "fooBar", "path": "/etc"], ["mode": "files_with_matches", "filenames": ["/etc/x"]]))
        XCTAssertNil(SearchFollowUp.search(toolName: "Read", toolInput: ["file_path": "src/a.py"], toolResponse: [:], projectRoot: root))
    }

    func testOnlyAFewHitLinesAndNoErrorsOrInterruptions() {
        let forty = (1...40).map { "src/a.py:\($0): fooBar" }.joined(separator: "\n")
        XCTAssertEqual(bash("grep -rn fooBar src", output: forty)?.hitLines, 40)
        XCTAssertNil(bash("grep -rn fooBar src", output: forty + "\nsrc/b.py:1: fooBar"))
        XCTAssertNil(SearchFollowUp.search(toolName: "Bash", toolInput: ["command": "grep -rn fooBar src"],
                                           toolResponse: ["stdout": "", "stderr": "grep: src: No such file"], projectRoot: root))
        XCTAssertNil(SearchFollowUp.search(toolName: "Bash", toolInput: ["command": "grep -rn fooBar src"],
                                           toolResponse: ["stdout": "src/a.py:1: fooBar", "interrupted": true], projectRoot: root))
        // A response given as plain text (as other agents send it) is the output.
        XCTAssertEqual(SearchFollowUp.search(toolName: "Bash", toolInput: ["command": "grep -rn fooBar src"],
                                             toolResponse: "src/a.py:1: fooBar\n", projectRoot: root)?.hitLines, 1)
    }

    // MARK: Definitions

    private func indexed() throws {
        try write("src/orders.py", """
        def build_order(items, discount):
            total = sum(items)
            if discount:
                total = total - discount
            return {"total": total, "count": len(items)}


        def ship_order(order):
            return order
        """)
        try write("src/caller.py", "from src.orders import build_order\n\nresult = build_order([1, 2], 0)\n")
        try write("src/twice_a.py", "def load_config(path):\n    return path\n")
        try write("src/twice_b.py", "def load_config(path):\n    return None\n")
        try write("src/Case.go", "package src\n\nfunc FormatDuration(d int) string {\n\treturn \"\"\n}\n")
        try write("src/case.py", "def formatDuration(d):\n    return str(d)\n")
        try ContextService().ensureIndexed(projectRoot: root)
    }

    func testTheOneDefinitionOfANameTheSearchWroteFollowsIt() throws {
        try indexed()
        let search = try XCTUnwrap(bash(#"grep -rn "build_order" src"#,
                                        output: "src/caller.py:1:from src.orders import build_order\nsrc/caller.py:3:result = build_order([1, 2], 0)\n"))
        let found = try XCTUnwrap(ContextService().searchFollowUp(search, projectRoot: root))
        XCTAssertEqual(found.text, """
        [ContextOS] 정의: src/orders.py:1 `build_order`
        1: def build_order(items, discount):
        2:     total = sum(items)
        3:     if discount:
        4:         total = total - discount
        5:     return {"total": total, "count": len(items)}

        """)
        XCTAssertEqual(found.keys, [SearchFollowUp.bodyKey("build_order")])
        // Once per conversation: the caller passes back what was shown.
        XCTAssertNil(ContextService().searchFollowUp(search, projectRoot: root, excluding: Set(found.keys)))
        // The prompt hook's body for the same name counts as shown.
        XCTAssertNil(ContextService().searchFollowUp(search, projectRoot: root,
                                                     excluding: [SearchFollowUp.bodyKey("build_order")]))
    }

    func testNoBodyForTwoDefinitionsAnotherCaseOrOneTheOutputAlreadyShows() throws {
        try indexed()
        let twice = try XCTUnwrap(bash(#"grep -rn "load_config" src"#, output: "src/x.py:1: load_config\n"))
        XCTAssertNil(ContextService().searchFollowUp(twice, projectRoot: root))
        // `FormatDuration` in Go is not the `formatDuration` searched for.
        let cased = try XCTUnwrap(bash(#"grep -rn "formatDuration" src"#, output: "src/x.py:1: formatDuration\n"))
        let found = try XCTUnwrap(ContextService().searchFollowUp(cased, projectRoot: root))
        XCTAssertTrue(found.text.hasPrefix("[ContextOS] 정의: src/case.py:1 `formatDuration`\n"), found.text)
        XCTAssertFalse(found.text.contains("Case.go"))
        // `grep -A` already printed most of the body.
        let shown = try XCTUnwrap(bash(#"grep -n -A4 "def build_order" src/orders.py"#, output: """
        1:def build_order(items, discount):
        2-    total = sum(items)
        3-    if discount:
        4-        total = total - discount
        5-    return {"total": total, "count": len(items)}
        """))
        XCTAssertNil(ContextService().searchFollowUp(shown, projectRoot: root))
    }

    func testLongBodiesAndManyNamesAreCut() throws {
        let long = "def long_function(value):\n" + (1...60).map { "    value = value + \($0)  # step \($0)\n" }.joined() + "    return value\n"
        try write("src/long.py", long)
        let wide = "def wide_function(value):\n" + (1...39).map { "    value = value + \($0)  # " + String(repeating: "w", count: 80) + "\n" }.joined()
        try write("src/wide.py", wide)
        try write("src/third.py", "def third_function(value):\n    return value\n")
        try ContextService().ensureIndexed(projectRoot: root)

        let one = try XCTUnwrap(bash(#"grep -rn "long_function" src"#, output: "src/z.py:1: long_function\n"))
        let text = try XCTUnwrap(ContextService().searchFollowUp(one, projectRoot: root)).text
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 1 + 40 + 1, text)
        XCTAssertEqual(lines[40], "40:     value = value + 39  # step 39")
        XCTAssertEqual(lines.last, "…(L62까지)")

        let three = try XCTUnwrap(bash(#"grep -rnE "wide_function|long_function|third_function" src"#, output: "src/z.py:1: x\n"))
        let found = try XCTUnwrap(ContextService().searchFollowUp(three, projectRoot: root))
        XCTAssertLessThanOrEqual(found.text.count, SearchFollowUp.maxCharacters)
        XCTAssertLessThanOrEqual(found.keys.count, 2)
        XCTAssertFalse(found.text.contains("third_function"), "two names at most")
    }

    func testAnEmptySearchSaysWhereTheIndexDefinesTheName() throws {
        try indexed()
        let empty = try XCTUnwrap(bash(#"grep -rn "ship_order" src --include=*.ts"#, output: ""))
        XCTAssertTrue(empty.isEmpty)
        let found = try XCTUnwrap(ContextService().searchFollowUp(empty, projectRoot: root))
        XCTAssertEqual(found.text, """
        [ContextOS] 검색 결과는 0건이지만 색인에는 이 이름의 정의가 있습니다(검색 조건을 확인하세요):
          src/orders.py:8 function `ship_order`

        """)
        XCTAssertEqual(found.keys, [SearchFollowUp.locationKey("ship_order")])
        XCTAssertNil(ContextService().searchFollowUp(empty, projectRoot: root, excluding: Set(found.keys)))
        let unknown = try XCTUnwrap(bash(#"grep -rn "missing_name" src"#, output: ""))
        XCTAssertNil(ContextService().searchFollowUp(unknown, projectRoot: root))
    }

    func testNothingWithoutAnIndexAndNoIndexIsMade() throws {
        try write("src/orders.py", "def build_order(items):\n    return items\n")
        let search = try XCTUnwrap(bash(#"grep -rn "build_order" src"#, output: "src/x.py:1: build_order\n"))
        XCTAssertNil(ContextService().searchFollowUp(search, projectRoot: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".contextos").path))
    }

    func testSensitiveFilesAreSkippedAndSecretsMasked() throws {
        try write("src/keys.py", "def make_client():\n    token = \"ghp_\(String(repeating: "a", count: 36))\"\n    return token\n")
        try ContextService().ensureIndexed(projectRoot: root)
        let search = try XCTUnwrap(bash(#"grep -rn "make_client" src"#, output: "src/x.py:1: make_client\n"))
        let text = try XCTUnwrap(ContextService().searchFollowUp(search, projectRoot: root)).text
        XCTAssertFalse(text.contains("ghp_aaaa"), text)
    }

    func testTheSearchStopsAtItsTimeLimit() throws {
        try indexed()
        let search = try XCTUnwrap(bash(#"grep -rn "build_order" src"#, output: "src/x.py:1: build_order\n"))
        var calls = 0
        let late = { () -> Date in calls += 1; return Date().addingTimeInterval(calls == 1 ? 0 : 10) }
        XCTAssertNil(ContextService().searchFollowUp(search, projectRoot: root, now: late))
    }

    // MARK: Hook events

    func testUnknownHookEventsAreNotPromptsAndEveryRegisteredEventIsAnswered() {
        XCTAssertNil(HookEvent(hookInput: ["hook_event_name": "SessionStart"]))
        XCTAssertNil(HookEvent(hookInput: ["hook_event_name": "PostToolUseFailure"]))
        XCTAssertNil(HookEvent(hookInput: ["hook_event_name": 3]))
        XCTAssertEqual(HookEvent(hookInput: ["prompt": "hi"]), .userPromptSubmit)
        XCTAssertEqual(HookEvent(hookInput: ["hook_event_name": "PostToolUse"]), .postToolUse)
        for registration in RuntimeContract.claudeHookEvents + RuntimeContract.codexHookEvents {
            XCTAssertNotNil(HookEvent(hookInput: ["hook_event_name": registration.event]), registration.event)
        }
        XCTAssertEqual(RuntimeContract.claudeHookEvents.last, .init(event: "PostToolUse", matcher: "Bash|Grep"))
    }
}
