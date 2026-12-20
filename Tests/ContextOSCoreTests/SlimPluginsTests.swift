import XCTest
import Foundation
@testable import ContextOSCore

/// The two later parts of "claude.ai 커넥터·안 쓴 스킬 설명 빼기": synced claude.ai
/// plugins unused in the window (`enabledPlugins["<name>@synced"] = false`)
/// and the plugin-suggestion tools (`permissions.deny`). Same record, same
/// preview, apply and off, never over what the user set, byte-exact undo.
final class SlimPluginsTests: XCTestCase {
    private var home: URL!
    private var manager: ConnectionManager { ConnectionManager(home: home, mcpBinaryPath: "/audit/contextos-mcp", cliBinaryPath: "/audit/contextos") }
    private let settings = ".claude/settings.json"
    private let now = Date()

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-slim-plus-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }
    private func url(_ path: String) -> URL { home.appendingPathComponent(path) }
    private func write(_ path: String, _ data: Data) throws {
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url(path))
    }
    private func write(_ path: String, _ text: String) throws { try write(path, Data(text.utf8)) }
    private func bytes(_ path: String) -> Data? { try? Data(contentsOf: url(path)) }
    private func text(_ path: String) -> String { bytes(path).map { String(decoding: $0, as: UTF8.self) } ?? "" }
    private func json(_ path: String) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url(path))) as! [String: Any]
    }
    private func receipt() throws -> SlimReceipt? {
        try bytes(ConnectionManager.slimReceiptPath).map { try JSONDecoder().decode(SlimReceipt.self, from: $0) }
    }

    // MARK: - Fixtures (the shapes Claude Code 2.1 writes)

    /// A synced plugin folder: manifest, skill folders and an `.mcp.json`
    /// whose contents must never be read or shown.
    private func synced(_ folder: String, name: String, skills: [String] = [], bucket: String = "bucket-1") throws {
        let base = ".claude/plugins/synced/\(bucket)/\(folder)"
        try write(base + "/.claude-plugin/plugin.json", #"{"name":""# + name + #"","description":"SECRET_PLUGIN_TEXT"}"#)
        try write(base + "/.mcp.json", #"{"mcpServers":{"srv":{"type":"http","url":"https://SECRET_URL.example/mcp","headers":{"Authorization":"Bearer SECRET_TOKEN"}}}}"#)
        for skill in skills { try write(base + "/skills/\(skill)/SKILL.md", "---\nname: \(skill)\n---\nSECRET_SKILL_TEXT\n") }
    }
    private func standardPlugins() throws {
        try synced("design", name: "design", skills: ["critique", "ux-copy"])
        try synced("8cc1afaf-0000", name: "github")
        try synced("1111-skill-used", name: "used-skill", skills: ["thing"])
        try synced("2222-tool-used", name: "used-tool")
        try synced("3333-typed", name: "typed", skills: ["go"])
    }
    private func toolCall(_ name: String) -> String {
        #"{"parentUuid":"a","isSidechain":false,"message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_02","name":""# + name + #"","input":{"query":"SECRET_TOOL_INPUT"}}]},"type":"assistant"}"#
    }
    private func skillCall(_ skill: String) -> String {
        #"{"parentUuid":"a","isSidechain":false,"message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_01","name":"Skill","input":{"skill":""# + skill + #""}}]},"type":"assistant"}"#
    }
    private func listing(_ names: [String]) -> String {
        let list = String(decoding: try! JSONSerialization.data(withJSONObject: names), as: UTF8.self)
        return #"{"parentUuid":null,"isSidechain":false,"attachment":{"type":"skill_listing","content":"- x: y","isInitial":true,"names":"# + list + #"},"type":"attachment","timestamp":"2026-12-10T00:00:00.000Z"}"#
    }
    private func typed(_ command: String) -> String {
        #"{"parentUuid":"a","isSidechain":false,"type":"user","message":{"role":"user","content":"<command-name>/"# + command + #"</command-name>"}}"#
    }
    private func transcript(_ path: String, _ lines: [String], age days: Double = 0) throws {
        try write(".claude/projects/" + path, Data((lines.joined(separator: "\n") + "\n").utf8))
        if days > 0 {
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400)],
                                                  ofItemAtPath: url(".claude/projects/" + path).path)
        }
    }
    /// used-skill's skill, used-tool's MCP tool (in a subagent) and typed's
    /// command were used; SuggestSkills was called once. design and github
    /// were not; their use 40 days ago does not count.
    private func standardTranscripts() throws {
        try transcript("-p1/s1.jsonl", [
            #"{"type":"user","message":{"role":"user","content":"SECRET_PROMPT_TEXT"}}"#,
            skillCall("used-skill:thing"),
            typed("typed:go"),
            toolCall("SuggestSkills"),
            toolCall("Bash")
        ])
        try transcript("-p1/s1/subagents/agent-1.jsonl", [toolCall("mcp__plugin_used-tool_srv__do")])
        try transcript("-p2/old.jsonl", [skillCall("design:critique"), toolCall("mcp__plugin_github_github__get_me"),
                                         toolCall("SuggestPluginInstall")], age: 40)
    }

    // MARK: - Selection and scanning

    func testScanCountsToolUseNamesOnly() throws {
        try standardTranscripts()
        let usage = SlimUsageScanner.scan(home: home, days: 30, now: now)
        XCTAssertEqual(usage.toolCalls, ["Skill": 1, "SuggestSkills": 1, "Bash": 1, "mcp__plugin_used-tool_srv__do": 1])
        XCTAssertEqual(SlimUsageScanner.scan(home: home, days: 60, now: now).toolCalls["SuggestPluginInstall"], 1)
        // Several blocks on one line all count; a name is cut at an escape, never the input.
        try transcript("-p3/s.jsonl", [#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Read","input":{}},{"type":"tool_use","id":"t2","name":"Read","input":{"file_path":"SECRET"}}]}}"#])
        XCTAssertEqual(SlimUsageScanner.scan(home: home, days: 30, now: now).toolCalls["Read"], 2)
        // A name inside the input is not the tool's.
        try transcript("-p3/t.jsonl", [#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t3","input":{"name":"SECRET_NAME"}}]}}"#])
        XCTAssertFalse(SlimUsageScanner.scan(home: home, days: 30, now: now).toolCalls.keys.contains { $0.contains("SECRET") })
    }

    func testPluginAndToolSelectionRules() throws {
        let plugins = [SyncedPlugin(name: "design", skills: ["critique"]), SyncedPlugin(name: "github"),
                       SyncedPlugin(name: "my-plugin"), SyncedPlugin(name: "bare", skills: ["only-bare"]), SyncedPlugin(name: "mine")]
        XCTAssertEqual(Slim.selectPlugins(plugins, used: ["/only-bare"], toolCalls: ["mcp__plugin_my_plugin_x__y": 1],
                                          existing: ["mine@synced"]), ["design", "github"])
        XCTAssertEqual(Slim.selectPlugins(plugins, used: ["design:critique", "github"], toolCalls: [:], existing: []),
                       ["bare", "mine", "my-plugin"])
        XCTAssertEqual(Slim.selectTools(toolCalls: ["SearchPlugins": 2], permissions: [:]), ["SuggestPluginInstall", "SuggestSkills"])
        XCTAssertEqual(Slim.selectTools(toolCalls: [:], permissions: ["allow": ["SuggestSkills"], "ask": ["SuggestPluginInstall(x)"],
                                                                      "deny": ["SearchPluginsMore"]]), ["SearchPlugins"])
        XCTAssertNil(ConnectionManager.permissionRules(Data(#"{"deny": "SearchPlugins"}"#.utf8)))
        XCTAssertNil(ConnectionManager.permissionRules(Data("[]".utf8)))
        XCTAssertEqual(ConnectionManager.permissionRules(nil)?.isEmpty, true)
    }

    func testSyncedPluginsAreReadByManifestNameWithoutLinks() throws {
        try synced("design", name: "design", skills: ["a"])
        try synced("afe2-uuid", name: "design", skills: ["b"], bucket: "bucket-2")
        try synced("8cc1-uuid", name: "github")
        try synced("bad", name: "../escape")
        try write(".claude/plugins/synced/bucket-1/no-manifest/skills/x/SKILL.md", "x")
        try FileManager.default.createSymbolicLink(at: url(".claude/plugins/synced/bucket-1/linked"),
                                                   withDestinationURL: url(".claude/plugins/synced/bucket-1/design"))
        XCTAssertEqual(SyncedPlugins.list(home: home), [SyncedPlugin(name: "design", skills: ["a", "b"]), SyncedPlugin(name: "github")])
        XCTAssertEqual(SyncedPlugins.list(home: url("nowhere")), [])
    }

    // MARK: - On and off

    func testPluginsAndToolsApplyAndOffAreByteExact() throws {
        try standardPlugins()
        try standardTranscripts()
        // The user's own formatting: CRLF, a tab, permissions without deny.
        let original = Data("{\r\n\t\"theme\": \"dark\",\r\n\t\"permissions\": {\"allow\": [\"Bash(ls)\"]}\r\n}\r\n".utf8)
        try write(settings, original)
        let preview = try manager.previewSlim(on: true, now: now)
        let lines = preview.warnings.joined(separator: "\n")
        XCTAssertTrue(lines.contains("안 쓰는 claude.ai 동기화 플러그인 2개를 꺼요(30일 동안 안 씀): design, github"), lines)
        XCTAssertTrue(lines.contains("데스크톱 앱의 플러그인 추천 도구 2개를 빼요(30일 동안 안 씀): SuggestPluginInstall, SearchPlugins"), lines)
        XCTAssertFalse(lines.contains("SECRET"), lines)
        XCTAssertEqual(preview.summary, "claude.ai 커넥터를 끄고 동기화 플러그인 2개를 끄고 플러그인 추천 도구 2개를 뺐어요")
        XCTAssertEqual(bytes(settings), original)

        try manager.apply(preview)
        let on = try json(settings)
        XCTAssertEqual(on["enabledPlugins"] as? [String: Bool], ["design@synced": false, "github@synced": false])
        XCTAssertEqual(on["permissions"] as? [String: [String]],
                       ["allow": ["Bash(ls)"], "deny": ["SuggestPluginInstall", "SearchPlugins"]])
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true, plugins: ["design", "github"],
                                                           tools: ["SuggestPluginInstall", "SearchPlugins"]))
        let record = String(decoding: try XCTUnwrap(bytes(ConnectionManager.slimReceiptPath)), as: UTF8.self)
        XCTAssertFalse(record.contains("SECRET"), record)
        XCTAssertEqual(try receipt()?.tools?.createdInner, true)
        XCTAssertEqual(try receipt()?.plugins?.created, true)
        // Applying it again changes nothing.
        let again = try manager.previewSlim(on: true, now: now)
        XCTAssertFalse(again.hasChanges)

        let off = try manager.previewSlim(on: false)
        let offLines = off.warnings.joined(separator: "\n")
        XCTAssertTrue(offLines.contains("동기화 플러그인 2개 다시 켜기(design, github)") && offLines.contains("플러그인 추천 도구 2개 되돌리기"), offLines)
        XCTAssertEqual(off.summary, "claude.ai 커넥터를 다시 켜고 동기화 플러그인 2개를 다시 켜고 플러그인 추천 도구 2개를 되돌렸어요")
        try manager.apply(off)
        XCTAssertEqual(bytes(settings), original)
        XCTAssertNil(bytes(ConnectionManager.slimReceiptPath))
        XCTAssertEqual(try manager.slimState(), Slim.State())
    }

    /// Deny merged into each shape of `permissions`: missing, present
    /// without deny, deny on one line and over several lines, empty.
    func testDenyMergesIntoEachPermissionsShape() throws {
        try standardTranscripts()
        let cases: [(String, String)] = [
            ("{\"theme\": \"dark\"}\n",
             "\"permissions\": {\n    \"deny\": [\n      \"SuggestPluginInstall\",\n      \"SearchPlugins\"\n    ]\n  }"),
            ("{\n  \"permissions\": {\n    \"allow\": [\"Read\"]\n  }\n}\n",
             "\"permissions\": {\n    \"allow\": [\"Read\"],\n    \"deny\": [\"SuggestPluginInstall\", \"SearchPlugins\"]\n  }"),
            ("{\"permissions\": {\"deny\": [\"Bash(rm:*)\"]}}",
             "\"deny\": [\"Bash(rm:*)\", \"SuggestPluginInstall\", \"SearchPlugins\"]"),
            ("{\n  \"permissions\": {\n    \"deny\": [\n      \"Bash(rm:*)\"\n    ]\n  }\n}\n",
             "\"deny\": [\n      \"Bash(rm:*)\",\n      \"SuggestPluginInstall\",\n      \"SearchPlugins\"\n    ]"),
            ("{\"permissions\": {\"deny\": []}}", "SuggestPluginInstall"),
            ("{\"permissions\": {}}", "SuggestPluginInstall")
        ]
        for (original, expected) in cases {
            try write(settings, original)
            try manager.apply(manager.previewSlim(on: true, now: now))
            XCTAssertTrue(text(settings).contains(expected), text(settings))
            XCTAssertEqual((try json(settings)["permissions"] as? [String: Any])?["deny"] as? [String],
                           ((try JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any])?["permissions"] as? [String: Any])
                               .flatMap { $0["deny"] as? [String] }.map { $0 + ["SuggestPluginInstall", "SearchPlugins"] }
                               ?? ["SuggestPluginInstall", "SearchPlugins"], original)
            XCTAssertEqual(try manager.slimState().tools, ["SuggestPluginInstall", "SearchPlugins"], original)
            try manager.apply(manager.previewSlim(on: false))
            XCTAssertEqual(text(settings), original)
        }
        // A shape it does not touch: said, and left alone.
        try write(settings, "{\"permissions\": {\"deny\": \"SearchPlugins\"}}")
        let preview = try manager.previewSlim(on: true, now: now)
        XCTAssertTrue(preview.warnings.joined().contains("플러그인 추천 도구는 그대로 둬요"), preview.warnings.joined())
        try manager.apply(preview)
        XCTAssertEqual((try json(settings)["permissions"] as? [String: String])?["deny"], "SearchPlugins")
    }

    // MARK: - What the user set

    func testUserOwnedKeysAndRulesAreLeftAlone() throws {
        try standardPlugins()
        try standardTranscripts()
        // design is the user's (any value), github@synced false too; SearchPlugins is asked about.
        let original = Data("""
        {
          "enabledPlugins": {
            "design@synced": true,
            "github@synced": false,
            "other@market": false
          },
          "permissions": {
            "ask": ["SearchPlugins"],
            "deny": ["Bash(rm:*)"]
          }
        }

        """.utf8)
        try write(settings, original)
        let preview = try manager.previewSlim(on: true, now: now)
        XCTAssertFalse(preview.warnings.joined().contains("동기화 플러그인"), preview.warnings.joined())
        XCTAssertTrue(preview.warnings.joined().contains("추천 도구 1개를 빼요(30일 동안 안 씀): SuggestPluginInstall"), preview.warnings.joined())
        try manager.apply(preview)
        let on = try json(settings)
        XCTAssertEqual(on["enabledPlugins"] as? [String: Bool], ["design@synced": true, "github@synced": false, "other@market": false])
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true, tools: ["SuggestPluginInstall"]))
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertEqual(bytes(settings), original)

        // `0` is not the `false` ContextOS writes: not ours, and off leaves it.
        try write(settings, "{\"theme\": \"dark\"}\n")
        try manager.apply(manager.previewSlim(on: true, now: now))
        try write(settings, text(settings).replacingOccurrences(of: "\"github@synced\": false", with: "\"github@synced\": 0"))
        XCTAssertEqual(try manager.slimState().plugins, ["design"])
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertEqual(try json(settings)["enabledPlugins"] as? [String: Int], ["github@synced": 0])
    }

    /// The user changes things after apply: off takes out only what is still
    /// as ContextOS wrote it and keeps every change of theirs.
    func testPartialUserEditsAfterApply() throws {
        try standardPlugins()
        try standardTranscripts()
        try write(settings, "{\"theme\": \"dark\", \"permissions\": {\"deny\": [\"Bash(rm:*)\"]}}\n")
        try manager.apply(manager.previewSlim(on: true, now: now))
        var user = try json(settings)
        user["theme"] = "light"
        user["enabledPlugins"] = ["design@synced": true, "github@synced": false, "mine@market": true]
        user["permissions"] = ["deny": ["Bash(rm:*)", "SearchPlugins", "WebFetch"]]
        try write(settings, try JSONSerialization.data(withJSONObject: user, options: [.prettyPrinted, .sortedKeys]))
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true, plugins: ["github"], tools: ["SearchPlugins"]))

        let off = try manager.previewSlim(on: false)
        XCTAssertTrue(off.warnings.joined().contains("동기화 플러그인 1개 다시 켜기(github)"), off.warnings.joined())
        try manager.apply(off)
        let left = try json(settings)
        XCTAssertEqual(left["theme"] as? String, "light")
        XCTAssertNil(left["disableClaudeAiConnectors"])
        XCTAssertEqual(left["enabledPlugins"] as? [String: Bool], ["design@synced": true, "mine@market": true])
        XCTAssertEqual(left["permissions"] as? [String: [String]], ["deny": ["Bash(rm:*)", "WebFetch"]])
        XCTAssertNil(bytes(ConnectionManager.slimReceiptPath))
    }

    /// A record written before these parts existed: it still reads, the next
    /// apply adds them on top, and off takes everything back exactly.
    func testOlderRecordGetsTheNewPartsOnTop() throws {
        try standardTranscripts()
        let original = Data("{\"theme\": \"dark\"}\n".utf8)
        try write(settings, original)
        try write(ConnectionManager.slimReceiptPath, #"{"connectors":true,"createdFile":false,"createdSkillOverrides":false,"skills":[],"version":1}"#)
        var editor = try JSONSettingsEditor(original, file: "settings.json")
        try editor.set(["disableClaudeAiConnectors"], to: Data("true".utf8))
        try write(settings, editor.data)
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true))

        try standardPlugins()
        let preview = try manager.previewSlim(on: true, now: now)
        XCTAssertEqual(preview.summary, "동기화 플러그인 2개를 끄고 플러그인 추천 도구 2개를 뺐어요")
        try manager.apply(preview)
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true, plugins: ["design", "github"],
                                                           tools: ["SuggestPluginInstall", "SearchPlugins"]))
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertEqual(bytes(settings), original)
    }

    func testUnreadTranscriptsLeavePluginsAndToolsAlone() throws {
        try standardPlugins()
        try standardTranscripts()
        try transcript("-p4/s.jsonl", [toolCall("Bash")])
        let preview = try manager.previewSlim(on: true, days: 30, now: now, maxFiles: 1)
        XCTAssertTrue(preview.warnings.contains("최근 30일 기록 파일이 너무 많아(1개 넘음) 다 읽지 못해 동기화 플러그인과 플러그인 추천 도구는 그대로 둬요."),
                      preview.warnings.joined(separator: "\n"))
        XCTAssertEqual(preview.summary, "claude.ai 커넥터를 껐어요")
        // After an unrelated skill warning the reason is still its own, never "같은 이유로".
        try write(settings, #"{"skillOverrides": ["x"]}"#)
        let shaped = try manager.previewSlim(on: true, days: 30, now: now, maxFiles: 1).warnings
        XCTAssertTrue(shaped.contains { $0.contains("skillOverrides가 객체가 아니어서") }, shaped.joined(separator: "\n"))
        XCTAssertTrue(shaped.contains("최근 30일 기록 파일이 너무 많아(1개 넘음) 다 읽지 못해 동기화 플러그인과 플러그인 추천 도구는 그대로 둬요."),
                      shaped.joined(separator: "\n"))
        XCTAssertFalse(shaped.joined().contains("같은 이유로"), shaped.joined(separator: "\n"))
        // Too many tool names is said as that.
        var names = SlimUsage(transcripts: 3, olderSeen: true)
        names.truncatedNames = true
        XCTAssertEqual(ConnectionManager.slimCoverageGap(names, days: 30, maxFiles: 20_000, cleanupDays: nil),
                       "최근 30일 기록의 도구 이름이 너무 많아(\(SlimUsageScanner.maxToolNames)개 넘음) 다 세지 못해")
        // No transcripts at all: nothing to go by either.
        try write(settings, "{}\n")
        try FileManager.default.removeItem(at: url(".claude/projects"))
        let none = try manager.previewSlim(on: true, now: now)
        XCTAssertEqual(none.summary, "claude.ai 커넥터를 껐어요")
        XCTAssertTrue(none.warnings.contains("최근 30일 Claude Code 기록이 없어 동기화 플러그인과 플러그인 추천 도구는 그대로 둬요."),
                      none.warnings.joined(separator: "\n"))
    }

    // MARK: - Coverage of the window

    /// Plugins and suggestion tools are chosen only when the history on disk
    /// reaches back past the window: Claude Code keeps transcripts at least
    /// that long and one older than the window is still there. Skills keep
    /// their own rule.
    func testPluginsAndToolsNeedHistoryCoveringTheWindow() throws {
        try standardPlugins()
        try transcript("-p1/s1.jsonl", [listing(["alpha"]), skillCall("used-skill:thing"), toolCall("Bash")])
        try write(settings, "{}\n")
        let short = try manager.previewSlim(on: true, now: now)
        XCTAssertTrue(short.warnings.contains("대화 기록이 최근 30일을 다 덮지 않아(30일보다 오래된 기록 파일이 없음) 동기화 플러그인과 플러그인 추천 도구는 그대로 둬요."),
                      short.warnings.joined(separator: "\n"))
        XCTAssertEqual(short.summary, "claude.ai 커넥터를 끄고 스킬 1개 설명을 뺐어요")

        // An older file now; a subagent's counts as well.
        try transcript("-p1/s0/subagents/agent-0.jsonl", [toolCall("Bash")], age: 45)
        XCTAssertTrue(SlimUsageScanner.scan(home: home, days: 30, now: now).olderSeen)
        XCTAssertEqual(try manager.previewSlim(on: true, now: now).summary,
                       "claude.ai 커넥터를 끄고 스킬 1개 설명을 빼고 동기화 플러그인 4개를 끄고 플러그인 추천 도구 3개를 뺐어요")

        // Claude Code deletes transcripts after cleanupPeriodDays: shorter than the window is not enough.
        try write(settings, "{\"cleanupPeriodDays\": 14}\n")
        let kept = try manager.previewSlim(on: true, now: now)
        XCTAssertTrue(kept.warnings.contains("대화 기록이 최근 30일을 다 덮지 않아(cleanupPeriodDays 14일) 동기화 플러그인과 플러그인 추천 도구는 그대로 둬요."),
                      kept.warnings.joined(separator: "\n"))
        XCTAssertEqual(kept.summary, "claude.ai 커넥터를 끄고 스킬 1개 설명을 뺐어요")
        try write(settings, "{\"cleanupPeriodDays\": 30}\n")
        XCTAssertTrue(try manager.previewSlim(on: true, now: now).summary?.contains("동기화 플러그인 4개") == true)
        XCTAssertTrue(try manager.previewSlim(on: true, days: 40, now: now).warnings.contains { $0.contains("(cleanupPeriodDays 30일)") })
        // Absent: Claude Code's default of 30 days, so a longer window is not covered.
        try write(settings, "{}\n")
        XCTAssertTrue(try manager.previewSlim(on: true, days: 40, now: now).warnings.contains { $0.contains("(cleanupPeriodDays 기본 30일)") })
        XCTAssertTrue(try manager.previewSlim(on: true, now: now).summary?.contains("동기화 플러그인 4개") == true)
        // Not a number: not read as one.
        try write(settings, "{\"cleanupPeriodDays\": \"7\"}\n")
        XCTAssertTrue(try manager.previewSlim(on: true, now: now).summary?.contains("동기화 플러그인 4개") == true)
        XCTAssertNil(ConnectionManager.cleanupNumber(Data("true".utf8)))
        XCTAssertEqual(ConnectionManager.cleanupNumber(Data("1e3".utf8)), 1000)
        XCTAssertEqual(ConnectionManager.cleanupNumber(Data("-1".utf8)), -1)
    }

    // MARK: - The record's version

    /// A record with plugins or tools is version 2, so a binary that reads
    /// only version 1 refuses it instead of dropping those parts unseen. One
    /// without them stays version 1. Both read; anything else is refused.
    func testRecordVersionFollowsItsParts() throws {
        try standardPlugins()
        try standardTranscripts()
        try write(settings, "{}\n")
        try manager.apply(manager.previewSlim(on: true, now: now))
        XCTAssertEqual(try receipt()?.version, 2)
        let written = try JSONSerialization.jsonObject(with: XCTUnwrap(bytes(ConnectionManager.slimReceiptPath))) as? [String: Any]
        XCTAssertEqual(written?["version"] as? Int, 2)
        XCTAssertEqual(try manager.slimState().plugins, ["design", "github"])
        try manager.apply(manager.previewSlim(on: false))

        // Connectors only: version 1, as older binaries write and read it.
        try FileManager.default.removeItem(at: url(".claude/plugins"))
        try transcript("-p5/s.jsonl", Slim.suggestionTools.map(toolCall))
        try manager.apply(manager.previewSlim(on: true, now: now))
        XCTAssertNil(try receipt()?.plugins)
        XCTAssertEqual(try receipt()?.version, 1)
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true))

        for version in [0, 3] {
            var record = try XCTUnwrap(receipt())
            record.version = version
            try write(ConnectionManager.slimReceiptPath, try JSONEncoder().encode(record))
            XCTAssertThrowsError(try manager.slimState(), "\(version)") { XCTAssertEqual($0 as? SettingsSafetyError, .invalid("관리 기록")) }
        }
    }

    func testDamagedRecordPartsAreRefused() throws {
        try write(settings, "{\"enabledPlugins\": {\"x@synced\": false}}")
        for part in [#""plugins":{"names":["../x"],"created":true,"createdInner":false}"#,
                     #""tools":{"names":["Bash"],"created":true,"createdInner":false}"#,
                     #""plugins":{"names":[],"created":true,"createdInner":false}"#] {
            try write(ConnectionManager.slimReceiptPath, #"{"version":1,"connectors":false,"skills":[],"createdSkillOverrides":false,"createdFile":false,"# + part + "}")
            XCTAssertThrowsError(try manager.previewSlim(on: false), part) { XCTAssertEqual($0 as? SettingsSafetyError, .invalid("관리 기록")) }
        }
    }

    // MARK: - Uses transcripts show in other ways

    /// A plugin's agent run through Agent or Task (`<plugin>:<agent>`) and an
    /// MCP resource read from `plugin:<plugin>:<server>` count as its use.
    /// Only the input of that call is read, up to its closing brace.
    func testAgentAndResourceCallsCountAsPluginUse() throws {
        let prompt = String(repeating: "p", count: 5_000)
        try transcript("-p1/s1.jsonl", [
            // The type after a long prompt with braces and an escaped look-alike key inside it.
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Agent","input":{"description":"d","prompt":"a } { [ \"subagent_type\":\"fake:x\" ] "# + prompt + #"","subagent_type":"design:researcher"}}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"Task","input":{"subagent_type":"general-purpose","prompt":"SECRET"}}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t3","name":"ReadMcpResourceTool","input":{"server":"plugin:github:github","uri":"SECRET://x"}}]}}"#,
            // No type in this call: a key in the next block on the line is not its.
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t4","name":"Agent","input":{"prompt":"q"}},{"type":"tool_use","id":"t5","name":"Other","input":{"subagent_type":"typed:x","server":"plugin:typed:s"}}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t6","name":"ListMcpResourcesTool","input":{}}]}}"#
        ])
        let usage = SlimUsageScanner.scan(home: home, days: 30, now: now)
        XCTAssertEqual(usage.agents, ["design:researcher", "general-purpose"])
        XCTAssertEqual(usage.resourceServers, ["plugin:github:github"])
        XCTAssertEqual(usage.toolCalls["Agent"], 2)

        let plugins = [SyncedPlugin(name: "design"), SyncedPlugin(name: "github"), SyncedPlugin(name: "typed"),
                       SyncedPlugin(name: "git")]
        XCTAssertEqual(Slim.selectPlugins(plugins, used: [], toolCalls: usage.toolCalls, existing: [],
                                          agents: usage.agents, servers: usage.resourceServers), ["git", "typed"])
        XCTAssertEqual(Slim.selectPlugins(plugins, used: [], toolCalls: [:], existing: [], agents: ["typed"], servers: ["plugin:git"]),
                       ["design", "github"])

        // Through the preview: design and github stay on.
        try standardPlugins()
        try transcript("-p2/old.jsonl", [toolCall("Bash")], age: 40)
        let preview = try manager.previewSlim(on: true, now: now)
        XCTAssertTrue(preview.warnings.contains("안 쓰는 claude.ai 동기화 플러그인 3개를 꺼요(30일 동안 안 씀): typed, used-skill, used-tool"),
                      preview.warnings.joined(separator: "\n"))
        XCTAssertFalse(preview.warnings.joined().contains("SECRET"))
    }

    /// Agents, commands and hooks may be used without a trace in
    /// transcripts (hooks run silently): such a plugin is never chosen,
    /// whether its folder or its manifest brings them.
    func testPluginsWithAgentsCommandsOrHooksStayOn() throws {
        try synced("plain", name: "plain")
        try synced("with-agents", name: "with-agents")
        try write(".claude/plugins/synced/bucket-1/with-agents/agents/a.md", "x")
        try synced("with-commands", name: "with-commands")
        try write(".claude/plugins/synced/bucket-1/with-commands/commands/c.md", "x")
        try synced("with-hooks", name: "with-hooks")
        try write(".claude/plugins/synced/bucket-1/with-hooks/hooks/hooks.json", "{}")
        // Declared in the manifest only.
        for key in ["agents", "commands", "hooks"] {
            try write(".claude/plugins/synced/bucket-1/m-\(key)/.claude-plugin/plugin.json", #"{"name":"m-"# + key + #"",""# + key + #"":"./x"}"#)
        }
        // One of two folders of a plugin is enough.
        try synced("split-a", name: "split")
        try synced("split-b", name: "split", bucket: "bucket-2")
        try write(".claude/plugins/synced/bucket-2/split-b/hooks/hooks.json", "{}")

        // Output styles and language servers work without a call either.
        try synced("with-styles", name: "with-styles")
        try write(".claude/plugins/synced/bucket-1/with-styles/output-styles/s.md", "x")
        try synced("with-lsp", name: "with-lsp")
        try write(".claude/plugins/synced/bucket-1/with-lsp/.lsp.json", "{}")
        for key in ["outputStyles", "lspServers"] {
            try write(".claude/plugins/synced/bucket-1/m-\(key)/.claude-plugin/plugin.json", #"{"name":"m-"# + key + #"",""# + key + #"":"./x"}"#)
        }

        let listed = SyncedPlugins.list(home: home)
        XCTAssertEqual(listed.filter(\.unseenUse).map(\.name),
                       ["m-agents", "m-commands", "m-hooks", "m-lspServers", "m-outputStyles", "split", "with-agents", "with-commands",
                        "with-hooks", "with-lsp", "with-styles"])
        XCTAssertEqual(Slim.selectPlugins(listed, used: [], toolCalls: [:], existing: []), ["plain"])
        // A plugin server's prompt run as a slash command is a use of the plugin.
        XCTAssertEqual(Slim.selectPlugins(listed, used: ["/mcp__plugin_plain_srv__prompt"], toolCalls: [:], existing: []), [])
    }

    // MARK: - Empty containers

    func testItemsGoInsideAnEmptyContainerInline() throws {
        XCTAssertEqual(ConnectionManager.appendingItems([#""a": false"#, #""b": false"#], to: Data("{}".utf8), expected: ["a": false, "b": false]),
                       Data(#"{"a": false, "b": false}"#.utf8))
        XCTAssertEqual(ConnectionManager.appendingItems([#""a": false"#], to: Data("{ \n }".utf8), expected: ["a": false]),
                       Data("{\"a\": false \n }".utf8))
        XCTAssertEqual(ConnectionManager.appendingItems([#""A""#, #""B""#], to: Data("[]".utf8), expected: ["A", "B"]),
                       Data(#"["A", "B"]"#.utf8))
        // Taking them out again leaves the bytes the container had.
        for original in ["{\"x\": {}}", "{\"x\": { }}", "{\"x\": {\n  }}"] {
            var editor = try JSONSettingsEditor(Data(original.utf8), file: "settings.json")
            let inner = try XCTUnwrap(editor.value(["x"]))
            try editor.set(["x"], to: ConnectionManager.appendingItems([#""a": false"#, #""b": false"#], to: inner, expected: ["a": false, "b": false]))
            try editor.set(["x", "a"], to: nil)
            try editor.set(["x", "b"], to: nil)
            XCTAssertEqual(String(decoding: editor.data, as: UTF8.self), original)
        }
    }

    /// Starting from an empty `enabledPlugins`, `permissions` or
    /// `skillOverrides`: on, connect (the hooks change), off, then
    /// restore-settings gives the original bytes back with these left out.
    func testEmptyContainersComeBackThroughRestore() throws {
        try standardPlugins()
        try standardTranscripts()
        try transcript("-p1/listing.jsonl", [listing(["alpha", "beta"])])
        let shapes = [
            ("{\n  \"enabledPlugins\": {},\n  \"theme\": \"dark\"\n}\n", #""enabledPlugins": {"design@synced": false, "github@synced": false}"#),
            ("{\"permissions\": {}}\n", #""permissions": {"deny": ["SuggestPluginInstall", "SearchPlugins"]}"#),
            ("{\"skillOverrides\": {}, \"theme\": \"dark\"}", #""skillOverrides": {"alpha": "name-only", "beta": "name-only"}"#),
            ("{\"enabledPlugins\": { }, \"permissions\": {}, \"skillOverrides\": {\n  }}", #""enabledPlugins": {"design@synced": false, "github@synced": false }"#)
        ]
        for (original, inline) in shapes {
            try? FileManager.default.removeItem(at: url(".contextos-backups"))
            try write(".claude.json", "{}\n")
            try write(settings, original)
            try manager.apply(manager.previewSlim(on: true, now: now))
            XCTAssertTrue(text(settings).contains(inline), text(settings))
            try manager.apply(manager.previewConnect(.claudeCode))
            XCTAssertNotNil(try json(settings)["hooks"])
            try manager.apply(manager.previewSlim(on: false))
            let undo = try manager.previewRestore(.claudeCode)
            XCTAssertTrue(undo.warnings.joined().contains("빼 둔 채로 복구해요"), original + undo.warnings.joined())
            try manager.apply(undo)
            XCTAssertEqual(text(settings), original)
            XCTAssertEqual(try manager.slimState(), Slim.State())
        }
    }

    // MARK: - Beside the connection

    func testRestoreSettingsKeepsAndLeavesOutPluginsAndTools() throws {
        try standardPlugins()
        try standardTranscripts()
        let original = Data("{\"theme\": \"dark\"}\n".utf8)
        try write(".claude.json", "{}\n")

        // Connected first, then on: restore goes back to before the connection and keeps them.
        try write(settings, original)
        try manager.apply(manager.previewConnect(.claudeCode))
        try manager.apply(manager.previewSlim(on: true, now: now))
        let restore = try manager.previewRestore(.claudeCode)
        XCTAssertTrue(restore.warnings.joined().contains("켜진 채로 둬요"), restore.warnings.joined())
        try manager.apply(restore)
        XCTAssertNil(try json(settings)["hooks"])
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true, plugins: ["design", "github"],
                                                           tools: ["SuggestPluginInstall", "SearchPlugins"]))
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertEqual(bytes(settings), original)

        // On, connect, off: restore gives the original bytes back, these left out.
        try FileManager.default.removeItem(at: url(".contextos-backups"))
        try write(settings, original)
        try manager.apply(manager.previewSlim(on: true, now: now))
        try manager.apply(manager.previewConnect(.claudeCode))
        try manager.apply(manager.previewSlim(on: false))
        let undo = try manager.previewRestore(.claudeCode)
        XCTAssertTrue(undo.warnings.joined().contains("빼 둔 채로 복구해요"), undo.warnings.joined())
        try manager.apply(undo)
        XCTAssertEqual(bytes(settings), original)
        XCTAssertFalse(try manager.previewRestore(.claudeCode).hasChanges)
    }

    func testDeniedSuggestionsRemovedByHandStillStopRestore() throws {
        try write(".claude.json", "{}\n")
        try write(settings, #"{"enabledPlugins": {"design@synced": false}, "permissions": {"deny": ["SearchPlugins"]}, "theme": "dark"}"#)
        try manager.apply(manager.previewConnect(.claudeCode))
        for path in [["enabledPlugins", "design@synced"], ["permissions", "deny"]] {
            var editor = try JSONSettingsEditor(bytes(settings), file: "settings.json")
            let connected = editor.data
            try editor.set(path, to: nil)
            try write(settings, editor.data)
            XCTAssertThrowsError(try manager.previewRestore(.claudeCode), path.joined()) { XCTAssertEqual($0 as? SettingsSafetyError, .conflict("settings.json")) }
            try write(settings, connected)
        }
    }

    func testArrayHelpersKeepTheUsersFormatting() {
        XCTAssertEqual(ConnectionManager.removingStrings(["B"], from: Data(#"["A", "B"]"#.utf8)), Data(#"["A"]"#.utf8))
        XCTAssertEqual(ConnectionManager.removingStrings(["A"], from: Data("[\n  \"A\",\n  \"B\"\n]".utf8)), Data("[\n  \"B\"\n]".utf8))
        XCTAssertEqual(ConnectionManager.removingStrings(["A"], from: Data(#"[ "A" ]"#.utf8)), Data("[]".utf8))
        // A quote inside another rule is not an element.
        XCTAssertEqual(ConnectionManager.removingStrings(["A"], from: Data(#"["x\"A", "A"]"#.utf8)), Data(#"["x\"A"]"#.utf8))
        XCTAssertEqual(ConnectionManager.appendingItems([#""B""#], to: Data("[\n    \"A\"\n  ]".utf8), expected: ["A", "B"]),
                       Data("[\n    \"A\",\n    \"B\"\n  ]".utf8))
    }
}
