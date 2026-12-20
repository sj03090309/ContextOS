import XCTest
import Foundation
@testable import ContextOSCore

/// "claude.ai 커넥터·안 쓴 스킬 설명 빼기": previewed, applied with a backup, taken
/// back byte for byte, never over what the user set, and kept through the
/// connection's connect, disconnect and restore-settings.
final class SlimTests: XCTestCase {
    private var home: URL!
    private var manager: ConnectionManager { ConnectionManager(home: home, mcpBinaryPath: "/audit/contextos-mcp", cliBinaryPath: "/audit/contextos") }
    private let settings = ".claude/settings.json"
    private let now = Date()

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-slim-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }
    private func url(_ path: String) -> URL { home.appendingPathComponent(path) }
    private func write(_ path: String, _ data: Data) throws {
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url(path))
    }
    private func bytes(_ path: String) -> Data? { try? Data(contentsOf: url(path)) }
    private func json(_ path: String) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url(path))) as! [String: Any]
    }
    private var backupsExist: Bool { FileManager.default.fileExists(atPath: url(".contextos-backups").path) }
    private func receipt() throws -> SlimReceipt? {
        try bytes(ConnectionManager.slimReceiptPath).map { try JSONDecoder().decode(SlimReceipt.self, from: $0) }
    }

    // MARK: - Transcript fixtures (the shapes Claude Code 2.1 writes)

    private func listing(_ names: [String], at stamp: String) -> String {
        let list = String(decoding: try! JSONSerialization.data(withJSONObject: names), as: UTF8.self)
        return #"{"parentUuid":null,"isSidechain":false,"attachment":{"type":"skill_listing","content":"- x: SECRET_LISTING_TEXT","isInitial":true,"names":"# + list + #"},"type":"attachment","timestamp":""# + stamp + #""}"#
    }
    private func skillCall(_ skill: String) -> String {
        #"{"parentUuid":"a","isSidechain":false,"message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_01","name":"Skill","input":{"skill":""# + skill + #""}}]},"type":"assistant"}"#
    }
    private func toolCall(_ name: String) -> String {
        #"{"parentUuid":"a","isSidechain":false,"message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_02","name":""# + name + #"","input":{"query":"SECRET_TOOL_INPUT"}}]},"type":"assistant"}"#
    }
    private func typed(_ command: String) -> String {
        #"{"parentUuid":"a","isSidechain":false,"promptId":"p","type":"user","message":{"role":"user","content":"<command-name>/"# + command + #"</command-name>\n<command-message>"# + command + #"</command-message>"}}"#
    }
    private let prompt = #"{"parentUuid":"a","isSidechain":false,"type":"user","message":{"role":"user","content":"SECRET_PROMPT_TEXT please"}}"#

    private func transcript(_ path: String, _ lines: [String], age days: Double = 0) throws {
        try write(".claude/projects/" + path, Data((lines.joined(separator: "\n") + "\n").utf8))
        if days > 0 {
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400)],
                                                  ofItemAtPath: url(".claude/projects/" + path).path)
        }
    }

    /// Offered now: alpha, beta, used-tool, typed, sub-used, invoked, anthropic-skills:pdf,
    /// anthropic-skills:docx; plugin and MCP-served skills are offered but not overridable.
    private func standardTranscripts() throws {
        let offered = ["alpha", "beta", "used-tool", "typed", "sub-used", "invoked", "anthropic-skills:pdf",
                       "anthropic-skills:docx", "design:critique", "claude_ai_Figma:figma-use", "frontend-design:frontend-design"]
        try transcript("-p1/s1.jsonl", [
            listing(offered + ["removed-since"], at: "2026-12-01T00:00:00.000Z"),
            prompt,
            listing(offered, at: "2026-12-10T00:00:00.000Z"),
            skillCall("used-tool"),
            typed("typed"),
            #"{"parentUuid":"a","isSidechain":false,"attachment":{"type":"invoked_skills","skills":[{"name":"invoked","path":"bundled:invoked"}]},"type":"attachment"}"#,
            toolCall("mcp__claude_ai_Vercel__list_projects"),
            toolCall("mcp__claude_ai_Vercel__get_project"),
            toolCall("mcp__claude_ai_Google_Drive__search_files"),
            toolCall("mcp__other__thing")
        ])
        try transcript("-p1/s1/subagents/agent-1.jsonl", [skillCall("sub-used"), skillCall("docx")])
        // The suggestion tools were used: the cases here are about connectors and skills.
        try transcript("-p1/s2.jsonl", Slim.suggestionTools.map(toolCall))
        // Older than the window: neither its listing nor its calls count.
        try transcript("-p2/old.jsonl", [listing(["ancient"], at: "2026-10-01T00:00:00.000Z"), skillCall("alpha"),
                                         toolCall("mcp__claude_ai_Gmail__send")], age: 40)
    }

    /// The user's own formatting: decomposed Korean, CRLF, a tab, a nested object.
    private var userSettings: Data {
        Data(("{\r\n\t\"" + "한글 키".decomposedStringWithCanonicalMapping + "\": \"keep\",\r\n\t\"permissions\": {\"allow\": [\"Bash(ls)\"]}\r\n}\r\n").utf8)
    }

    // MARK: - Selection and scanning

    func testSkillSelectionRules() {
        XCTAssertTrue(Slim.overridable("alpha"))
        XCTAssertTrue(Slim.overridable("anthropic-skills:pdf"))
        XCTAssertFalse(Slim.overridable("design:critique"))
        XCTAssertFalse(Slim.overridable("claude_ai_Figma:figma-use"))
        XCTAssertFalse(Slim.overridable(""))
        let offered: Set = ["a", "b", "c", "anthropic-skills:pdf", "anthropic-skills:docx", "plugin:x", "kept"]
        XCTAssertEqual(Slim.select(offered: offered, used: ["/b", "pdf", "anthropic-skills:c"], existing: ["kept"]),
                       ["a", "anthropic-skills:docx"])
        XCTAssertEqual(Slim.shortList(["a", "b", "c"], limit: 2), "a, b 외 1개")
    }

    func testScanReadsNamesAndCountsOnlyWithinTheWindow() throws {
        try standardTranscripts()
        let usage = SlimUsageScanner.scan(home: home, days: 30, now: now)
        XCTAssertEqual(usage.transcripts, 3)
        // The most recent listing of the project: a skill removed since is not offered.
        XCTAssertFalse(usage.offered.contains("removed-since"))
        XCTAssertFalse(usage.offered.contains("ancient"))
        XCTAssertTrue(usage.offered.isSuperset(of: ["alpha", "beta", "anthropic-skills:pdf"]))
        XCTAssertEqual(usage.used, ["used-tool", "typed", "invoked", "sub-used", "docx"])
        XCTAssertEqual(usage.connectorCalls, ["Vercel": 2, "Google Drive": 1])
        XCTAssertEqual(Slim.select(offered: usage.offered, used: usage.used, existing: []),
                       ["alpha", "anthropic-skills:pdf", "beta"])
        XCTAssertEqual(SlimUsageScanner.scan(home: home, days: 60, now: now).connectorCalls["Gmail"], 1)
    }

    func testScanStreamsChunkBoundariesAndSkipsOversizedLines() throws {
        // A listing that starts just before a 1 MiB chunk ends, then a line longer than
        // the buffer may hold: dropped up to its end, so memory stays bounded.
        let filler = #"{"type":"user","message":{"role":"user","content":""# + String(repeating: "x", count: SlimUsageScanner.chunkSize - 120) + #""}}"#
        let huge = #"{"type":"user","message":{"content":""# + String(repeating: "y", count: SlimUsageScanner.maxLine + 2 * SlimUsageScanner.chunkSize) + #" <command-name>/hidden</command-name>"}}"#
        try transcript("-p/s.jsonl", [filler, listing(["edge"], at: "2026-12-10T00:00:00.000Z"), huge, skillCall("after-huge")])
        let usage = SlimUsageScanner.scan(home: home, days: 30, now: now)
        XCTAssertEqual(usage.offered, ["edge"])
        XCTAssertEqual(usage.used, ["after-huge"])
        XCTAssertEqual(SlimUsageScanner.connectorServer("mcp__claude_ai_Google_Drive__search_files"), "Google Drive")
        XCTAssertNil(SlimUsageScanner.connectorServer("mcp__plugin_x__y"))
        XCTAssertNil(SlimUsageScanner.commandLike("two words"))
        XCTAssertEqual(SlimUsageScanner.commandLike(" /anthropic-skills:pdf "), "anthropic-skills:pdf")
    }

    /// A skill only the user may start keeps its description: it is what
    /// stops the model from calling it (ship-local pushes).
    func testSkillsOnlyTheUserStartsAreNeverChosen() throws {
        let content = "- deploy-now (deploy): Ships it. - Never call it yourself: only a line that the user types starts it.\\n"
            + "- quiet: Does a thing.\\n- plugin:x: Never call it yourself."
        let line = #"{"parentUuid":null,"isSidechain":false,"attachment":{"type":"skill_listing","content":""# + content
            + #"","isInitial":true,"names":["deploy-now","quiet","ship-local","steward","plugin:x"]},"type":"attachment","timestamp":"2026-12-10T00:00:00.000Z"}"#
        try transcript("-p/s.jsonl", [line])
        let usage = SlimUsageScanner.scan(home: home, days: 30, now: now)
        XCTAssertEqual(usage.userOnly, ["deploy-now", "plugin:x"])
        // ship-local and steward stay out even when a shortened listing lost that sentence.
        XCTAssertEqual(Slim.select(offered: usage.offered, used: usage.used, existing: [], userOnly: usage.userOnly), ["quiet"])
        XCTAssertEqual(SlimUsageScanner.userOnly("- a: x\n- b (c): Never call it yourself", names: ["a", "b"]), ["b"])
    }

    /// A listing in the middle of a session (isInitial false) holds only the
    /// skills added: it adds to the full listing, never replaces it.
    func testListingsAddedMidSessionAddToTheFullOne() throws {
        func added(_ names: [String], at stamp: String) -> String {
            listing(names, at: stamp).replacingOccurrences(of: #""isInitial":true"#, with: #""isInitial":false"#)
        }
        try transcript("-p/s1.jsonl", [listing(["a", "b", "c"], at: "2026-12-10T00:00:00.000Z"), added(["d"], at: "2026-12-10T01:00:00.000Z")])
        XCTAssertEqual(SlimUsageScanner.scan(home: home, days: 30, now: now).offered, ["a", "b", "c", "d"])
        // A newer full listing replaces the older one and what was added to it.
        try transcript("-p/s2.jsonl", [listing(["a", "e"], at: "2026-12-11T00:00:00.000Z")])
        XCTAssertEqual(SlimUsageScanner.scan(home: home, days: 30, now: now).offered, ["a", "e"])
    }

    /// More transcripts than it reads: the unread ones may hold a use, so no
    /// skill is chosen; the connectors key is still offered.
    func testTooManyTranscriptsLeaveSkillsAlone() throws {
        try standardTranscripts()
        let full = SlimUsageScanner.scan(home: home, days: 30, now: now, maxFiles: 3)
        XCTAssertFalse(full.truncated)
        XCTAssertEqual(full.transcripts, 3)
        let cut = SlimUsageScanner.scan(home: home, days: 30, now: now, maxFiles: 1)
        XCTAssertTrue(cut.truncated)
        XCTAssertEqual(cut.transcripts, 1)

        let preview = try manager.previewSlim(on: true, days: 30, now: now, maxFiles: 1)
        XCTAssertTrue(preview.warnings.joined().contains("다 읽지 못해 스킬은 그대로 둬요"), preview.warnings.joined())
        XCTAssertEqual(preview.summary, "claude.ai 커넥터를 껐어요")
        try manager.apply(preview)
        XCTAssertNil(try json(settings)["skillOverrides"])
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true))
    }

    // MARK: - On and off

    func testPreviewWritesNothingAndApplyThenOffIsByteExact() throws {
        try standardTranscripts()
        let original = userSettings
        try write(settings, original)
        XCTAssertEqual(try manager.slimState(), Slim.State())
        let preview = try manager.previewSlim(on: true, now: now)
        XCTAssertTrue(preview.hasChanges)
        XCTAssertEqual(preview.files, [settings])
        let text = preview.warnings.joined(separator: "\n")
        XCTAssertTrue(text.contains("claude.ai 커넥터를 Claude Code에서 꺼요"), text)
        XCTAssertTrue(text.contains("Vercel 2회, Google Drive 1회"), text)
        XCTAssertTrue(text.contains("스킬 3개") && text.contains("alpha, anthropic-skills:pdf, beta"), text)
        XCTAssertTrue(text.contains("새로 여는 Claude Code 세션부터"), text)
        XCTAssertFalse(text.contains("SECRET"), text)
        XCTAssertEqual(preview.summary, "claude.ai 커넥터를 끄고 스킬 3개 설명을 뺐어요")
        XCTAssertEqual(bytes(settings), original)
        XCTAssertFalse(backupsExist)

        XCTAssertNotNil(try manager.apply(preview))
        let on = try json(settings)
        XCTAssertEqual(on["disableClaudeAiConnectors"] as? Bool, true)
        XCTAssertEqual(on["skillOverrides"] as? [String: String],
                       ["alpha": "name-only", "anthropic-skills:pdf": "name-only", "beta": "name-only"])
        XCTAssertEqual(on["permissions"] as? [String: [String]], ["allow": ["Bash(ls)"]])
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true, skills: ["alpha", "anthropic-skills:pdf", "beta"]))
        // The record holds names and bytes ContextOS wrote, nothing from transcripts.
        XCTAssertFalse(String(decoding: try XCTUnwrap(bytes(ConnectionManager.slimReceiptPath)), as: UTF8.self).contains("SECRET"))
        // Applying it again changes nothing.
        XCTAssertFalse(try manager.previewSlim(on: true, now: now).hasChanges)

        let off = try manager.previewSlim(on: false)
        XCTAssertEqual(off.action, ConnectionManager.slimOffAction)
        XCTAssertTrue(off.warnings.joined().contains("스킬 3개 설명 되살리기"), off.warnings.joined())
        XCTAssertEqual(off.summary, "claude.ai 커넥터를 다시 켜고 스킬 3개 설명을 되살렸어요")
        try manager.apply(off)
        XCTAssertEqual(bytes(settings), original)
        XCTAssertNil(bytes(ConnectionManager.slimReceiptPath))
        XCTAssertEqual(try manager.slimState(), Slim.State())
        XCTAssertFalse(try manager.previewSlim(on: false).hasChanges)
    }

    func testMissingFileIsCreatedAndRemovedAgain() throws {
        try standardTranscripts()
        try manager.apply(manager.previewSlim(on: true, now: now))
        XCTAssertEqual(try json(settings).count, 2)
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertNil(bytes(settings))
    }

    func testNoTranscriptsTurnsOffOnlyTheConnectors() throws {
        let original = Data("{\"theme\": \"dark\"}\n".utf8)
        try write(settings, original)
        let preview = try manager.previewSlim(on: true, now: now)
        XCTAssertTrue(preview.warnings.joined().contains("스킬은 그대로 둬요"), preview.warnings.joined())
        XCTAssertFalse(preview.warnings.joined().contains("쓴 커넥터"))
        try manager.apply(preview)
        XCTAssertNil(try json(settings)["skillOverrides"])
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true))
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertEqual(bytes(settings), original)
    }

    func testExistingSkillOverridesKeepTheirFormattingAndComeBackExactly() throws {
        try standardTranscripts()
        let original = Data("{\n  \"skillOverrides\": {\n    \"beta\": \"off\"\n  },\n  \"theme\": \"dark\"\n}\n".utf8)
        try write(settings, original)
        try manager.apply(manager.previewSlim(on: true, now: now))
        let text = String(decoding: try XCTUnwrap(bytes(settings)), as: UTF8.self)
        XCTAssertTrue(text.contains("\"beta\": \"off\",\n    \"alpha\": \"name-only\",\n    \"anthropic-skills:pdf\": \"name-only\"\n  }"), text)
        // The user's own entry for beta is theirs: not taken, not listed as ours.
        XCTAssertEqual(try manager.slimState().skills, ["alpha", "anthropic-skills:pdf"])
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertEqual(bytes(settings), original)
    }

    // MARK: - What the user set

    func testUserOwnedKeysAndEntriesAreLeftAlone() throws {
        try standardTranscripts()
        for value in ["false", "true"] {
            let original = Data("{\"disableClaudeAiConnectors\": \(value), \"skillOverrides\": {\"alpha\": \"name-only\", \"beta\": \"on\"}}".utf8)
            try write(settings, original)
            XCTAssertEqual(try manager.slimState(), Slim.State(userConnectors: value))
            let preview = try manager.previewSlim(on: true, now: now)
            XCTAssertTrue(preview.warnings.joined().contains("사용자가 정한 값이라 그대로 둬요"), preview.warnings.joined())
            // The connectors key is the user's: the notice does not say it was turned off.
            XCTAssertEqual(preview.summary, "스킬 1개 설명을 뺐어요")
            try manager.apply(preview)
            let on = try json(settings)
            XCTAssertEqual(on["disableClaudeAiConnectors"] as? Bool, value == "true")
            XCTAssertEqual(on["skillOverrides"] as? [String: String],
                           ["alpha": "name-only", "beta": "on", "anthropic-skills:pdf": "name-only"])
            XCTAssertEqual(try manager.slimState(), Slim.State(skills: ["anthropic-skills:pdf"], userConnectors: value))
            try manager.apply(manager.previewSlim(on: false))
            XCTAssertEqual(bytes(settings), original)
        }
    }

    func testJSONCAndDuplicateKeysFailClosed() throws {
        try standardTranscripts()
        for content in ["{\"disableClaudeAiConnectors\": true, \"disableClaudeAiConnectors\": false}",
                        "{\n// my comment\n\"theme\": \"dark\"\n}", "{\"theme\": \"dark\","] {
            try write(settings, Data(content.utf8))
            XCTAssertThrowsError(try manager.slimState(), content)
            XCTAssertThrowsError(try manager.previewSlim(on: true, now: now), content)
            XCTAssertThrowsError(try manager.previewSlim(on: false), content)
            XCTAssertEqual(bytes(settings), Data(content.utf8))
        }
        XCTAssertFalse(backupsExist)
        XCTAssertThrowsError(try manager.previewSlim(on: true, days: 0)) { XCTAssertEqual($0 as? SlimError, .days) }
    }

    func testDamagedRecordIsRefused() throws {
        try write(settings, Data("{\"disableClaudeAiConnectors\": true}".utf8))
        try write(ConnectionManager.slimReceiptPath, Data(#"{"version":1,"connectors":true,"skills":["design:x"],"createdSkillOverrides":false,"createdFile":false}"#.utf8))
        XCTAssertThrowsError(try manager.previewSlim(on: false)) { XCTAssertEqual($0 as? SettingsSafetyError, .invalid("관리 기록")) }
    }

    /// The review issue of the earlier compaction branch: a record left after
    /// the user removed the value must not make a value typed later ours.
    func testStaleRecordEntriesAreIgnoredAndDroppedByTheNextApply() throws {
        try standardTranscripts()
        try write(settings, Data("{\"theme\": \"dark\"}\n".utf8))
        try manager.apply(manager.previewSlim(on: true, now: now))
        // The user takes the connectors back and sets one skill their way.
        var user = try json(settings)
        user["disableClaudeAiConnectors"] = nil
        user["skillOverrides"] = ["alpha": "name-only", "anthropic-skills:pdf": "off", "beta": "name-only"]
        try write(settings, try JSONSerialization.data(withJSONObject: user, options: [.sortedKeys]))
        XCTAssertEqual(try manager.slimState(), Slim.State(skills: ["alpha", "beta"]))

        // Turning it on again writes the connectors key afresh and drops the stale entry.
        try manager.apply(manager.previewSlim(on: true, now: now))
        XCTAssertEqual(try receipt()?.skills, ["alpha", "beta"])
        XCTAssertEqual(try receipt()?.connectors, true)

        // The user removes everything ContextOS wrote; off only clears the record.
        user = try json(settings)
        user["disableClaudeAiConnectors"] = nil
        user["skillOverrides"] = ["anthropic-skills:pdf": "off"]
        try write(settings, try JSONSerialization.data(withJSONObject: user, options: [.sortedKeys]))
        let edited = try XCTUnwrap(bytes(settings))
        XCTAssertFalse(try manager.slimState().isOn)
        let off = try manager.previewSlim(on: false)
        XCTAssertTrue(off.files.isEmpty && off.hasChanges)
        XCTAssertTrue(off.warnings.joined().contains("남은 관리 기록만 지워요"), off.warnings.joined())
        XCTAssertNil(off.summary)
        try manager.apply(off)
        XCTAssertNil(bytes(ConnectionManager.slimReceiptPath))
        XCTAssertEqual(bytes(settings), edited)

        // The same values typed back later are the user's: off leaves them.
        user["disableClaudeAiConnectors"] = true
        user["skillOverrides"] = ["anthropic-skills:pdf": "off", "alpha": "name-only"]
        try write(settings, try JSONSerialization.data(withJSONObject: user, options: [.sortedKeys]))
        let typedBack = try XCTUnwrap(bytes(settings))
        XCTAssertEqual(try manager.slimState(), Slim.State(userConnectors: "true"))
        XCTAssertFalse(try manager.previewSlim(on: false).hasChanges)
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertEqual(bytes(settings), typedBack)
    }

    // MARK: - Beside the connection

    /// Connect, disconnect and restore-settings work while it is on and leave
    /// it on; its own backups are never offered by restore-settings.
    func testConnectionCommandsWorkWhileOn() throws {
        try standardTranscripts()
        let original = Data("{\"theme\": \"dark\"}\n".utf8)
        try write(settings, original)
        try write(".claude.json", Data("{}\n".utf8))

        // On first: restore-settings has nothing of the connection's to restore.
        try manager.apply(manager.previewSlim(on: true, now: now))
        XCTAssertThrowsError(try manager.previewRestore(.claudeCode)) { XCTAssertEqual($0 as? SettingsSafetyError, .noBackup) }
        try manager.apply(manager.previewConnect(.claudeCode))
        XCTAssertNotNil(try json(settings)["hooks"])
        let disconnect = try manager.previewDisconnect(.claudeCode)
        XCTAssertTrue(disconnect.warnings.joined().contains("그대로 둬요"), disconnect.warnings.joined())
        try manager.apply(disconnect)
        XCTAssertTrue(try manager.slimState().isOn)
        // Restore the connection: back to connected, still on.
        try manager.apply(manager.previewRestore(.claudeCode))
        XCTAssertNotNil(try json(settings)["hooks"])
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true, skills: ["alpha", "anthropic-skills:pdf", "beta"]))
        try manager.apply(manager.previewDisconnect(.claudeCode))
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertTrue(JSONSettingsEditor.equal(bytes(settings), Data(#"{"theme": "dark", "hooks": {}}"#.utf8)))

        // Connected first, then on: restore-settings goes back to before the
        // connection and keeps these entries; off then gives the original bytes.
        try write(settings, original)
        try FileManager.default.removeItem(at: url(".contextos-backups"))
        try manager.apply(manager.previewConnect(.claudeCode))
        try manager.apply(manager.previewSlim(on: true, now: now))
        let restore = try manager.previewRestore(.claudeCode)
        XCTAssertTrue(restore.warnings.joined().contains("켜진 채로 둬요"), restore.warnings.joined())
        try manager.apply(restore)
        XCTAssertNil(try json(settings)["hooks"])
        // Already as restored, with these entries: nothing more to do.
        XCTAssertFalse(try manager.previewRestore(.claudeCode).hasChanges)
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true, skills: ["alpha", "anthropic-skills:pdf", "beta"]))
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertEqual(bytes(settings), original)

        // A real edit by the user in between still stops restore.
        try manager.apply(manager.previewConnect(.claudeCode))
        try manager.apply(manager.previewSlim(on: true, now: now))
        var user = try json(settings)
        user["theme"] = "light"
        try write(settings, try JSONSerialization.data(withJSONObject: user))
        XCTAssertThrowsError(try manager.previewRestore(.claudeCode)) { XCTAssertEqual($0 as? SettingsSafetyError, .conflict("settings.json")) }
    }

    /// Stopped after the record was written and before settings.json: the
    /// record's entries are not in the file, so nothing looks like the user's
    /// and off only clears the record.
    func testStoppedBetweenTheTwoWritesLeavesNothingOwnerless() throws {
        try standardTranscripts()
        let original = Data("{\"theme\": \"dark\"}\n".utf8)
        try write(settings, original)
        let preview = try manager.previewSlim(on: true, now: now)
        XCTAssertEqual(preview.changes.map(\.relativePath), [ConnectionManager.slimReceiptPath, settings])
        // Only the first write lands.
        try write(ConnectionManager.slimReceiptPath, try XCTUnwrap(preview.changes[0].after))
        XCTAssertEqual(try manager.slimState(), Slim.State())
        let off = try manager.previewSlim(on: false)
        XCTAssertTrue(off.files.isEmpty && off.hasChanges)
        try manager.apply(off)
        XCTAssertNil(bytes(ConnectionManager.slimReceiptPath))
        XCTAssertEqual(bytes(settings), original)
        // Turning it on again works as the first time.
        try manager.apply(manager.previewSlim(on: true, now: now))
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true, skills: ["alpha", "anthropic-skills:pdf", "beta"]))
    }

    /// No settings.json before the connection: restored while on, the file
    /// holds only these entries, and restoring again has nothing to do.
    func testRestoreTwiceWithNoFileBeforeTheConnection() throws {
        try standardTranscripts()
        try write(".claude.json", Data("{}\n".utf8))
        try manager.apply(manager.previewConnect(.claudeCode))
        try manager.apply(manager.previewSlim(on: true, now: now))
        try manager.apply(manager.previewRestore(.claudeCode))
        XCTAssertNil(try json(settings)["hooks"])
        XCTAssertEqual(try manager.slimState(), Slim.State(connectorsOff: true, skills: ["alpha", "anthropic-skills:pdf", "beta"]))
        XCTAssertFalse(try manager.previewRestore(.claudeCode).hasChanges)
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertNil(bytes(settings))
    }

    /// Turned off after a connect or disconnect made while it was on: restore
    /// goes back to before that step with these entries left out, and a real
    /// user edit still stops it.
    func testRestoreAfterTurningItOffWhileConnected() throws {
        try standardTranscripts()
        let original = Data("{\"theme\": \"dark\"}\n".utf8)
        try write(".claude.json", Data("{}\n".utf8))

        // Connect, on, disconnect, off: restore gives the connected file without these entries.
        try write(settings, original)
        try manager.apply(manager.previewConnect(.claudeCode))
        let connected = try XCTUnwrap(bytes(settings))
        try manager.apply(manager.previewSlim(on: true, now: now))
        try manager.apply(manager.previewDisconnect(.claudeCode))
        try manager.apply(manager.previewSlim(on: false))
        let restore = try manager.previewRestore(.claudeCode)
        XCTAssertTrue(restore.warnings.joined().contains("빼 둔 채로 복구해요"), restore.warnings.joined())
        try manager.apply(restore)
        XCTAssertTrue(JSONSettingsEditor.equal(bytes(settings), connected))
        XCTAssertFalse(try manager.slimState().isOn)
        XCTAssertFalse(try manager.previewRestore(.claudeCode).hasChanges)

        // On, connect, off: restore gives the original bytes back.
        try FileManager.default.removeItem(at: url(".contextos-backups"))
        try write(settings, original)
        try manager.apply(manager.previewSlim(on: true, now: now))
        try manager.apply(manager.previewConnect(.claudeCode))
        try manager.apply(manager.previewSlim(on: false))
        try manager.apply(manager.previewRestore(.claudeCode))
        XCTAssertEqual(bytes(settings), original)
        XCTAssertFalse(try manager.previewRestore(.claudeCode).hasChanges)

        // A real edit by the user in between still stops restore.
        try manager.apply(manager.previewSlim(on: true, now: now))
        try manager.apply(manager.previewConnect(.claudeCode))
        try manager.apply(manager.previewSlim(on: false))
        var user = try json(settings)
        user["theme"] = "light"
        try write(settings, try JSONSerialization.data(withJSONObject: user))
        XCTAssertThrowsError(try manager.previewRestore(.claudeCode)) { XCTAssertEqual($0 as? SettingsSafetyError, .conflict("settings.json")) }
    }

    /// Restore through these entries compares bytes, as restore does
    /// everywhere else: `1` for `true`, or new formatting, is a user edit.
    func testRestoreThroughTheseEntriesComparesBytes() throws {
        try standardTranscripts()
        try write(".claude.json", Data("{}\n".utf8))
        let original = Data("{\"includeCoAuthoredBy\": true}\n".utf8)
        for edit in [(#""includeCoAuthoredBy": true"#, #""includeCoAuthoredBy": 1"#), (#""includeCoAuthoredBy": true"#, #""includeCoAuthoredBy":true"#)] {
            if FileManager.default.fileExists(atPath: url(".contextos-backups").path) { try FileManager.default.removeItem(at: url(".contextos-backups")) }
            try write(settings, original)
            try manager.apply(manager.previewConnect(.claudeCode))
            try manager.apply(manager.previewSlim(on: true, now: now))
            let text = String(decoding: try XCTUnwrap(bytes(settings)), as: UTF8.self)
            XCTAssertTrue(text.contains(edit.0), text)
            try write(settings, Data(text.replacingOccurrences(of: edit.0, with: edit.1).utf8))
            XCTAssertThrowsError(try manager.previewRestore(.claudeCode), edit.1) { XCTAssertEqual($0 as? SettingsSafetyError, .conflict("settings.json")) }
            try manager.apply(manager.previewSlim(on: false))
            XCTAssertThrowsError(try manager.previewRestore(.claudeCode), edit.1) { XCTAssertEqual($0 as? SettingsSafetyError, .conflict("settings.json")) }
        }
        // `1` is not the `true` ContextOS wrote: not ours, and off leaves it.
        try write(settings, Data("{\"theme\": \"dark\"}\n".utf8))
        try manager.apply(manager.previewSlim(on: true, now: now))
        let one = Data(String(decoding: try XCTUnwrap(bytes(settings)), as: UTF8.self)
            .replacingOccurrences(of: #""disableClaudeAiConnectors": true"#, with: #""disableClaudeAiConnectors": 1"#).utf8)
        try write(settings, one)
        XCTAssertEqual(try manager.slimState(), Slim.State(skills: ["alpha", "anthropic-skills:pdf", "beta"], userConnectors: "1"))
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertEqual(try json(settings)["disableClaudeAiConnectors"] as? Int, 1)
    }

    /// The same entries removed by hand, with no off that ContextOS applied,
    /// are the user's edit: restore refuses as before, and says nothing of
    /// this setting.
    func testEntriesRemovedByHandStillStopRestore() throws {
        try write(".claude.json", Data("{}\n".utf8))
        try write(settings, Data(#"{"disableClaudeAiConnectors": true, "skillOverrides": {"alpha": "name-only"}, "theme": "dark"}"#.utf8))
        try manager.apply(manager.previewConnect(.claudeCode))
        for path in [["disableClaudeAiConnectors"], ["skillOverrides", "alpha"]] {
            var editor = try JSONSettingsEditor(bytes(settings), file: "settings.json")
            let connected = editor.data
            try editor.set(path, to: nil)
            try write(settings, editor.data)
            XCTAssertThrowsError(try manager.previewRestore(.claudeCode), path.joined()) { XCTAssertEqual($0 as? SettingsSafetyError, .conflict("settings.json")) }
            try write(settings, connected)
        }
        // An off of an earlier connection does not count for this one.
        try FileManager.default.removeItem(at: url(".contextos-backups"))
        try standardTranscripts()
        try write(settings, Data(#"{"theme": "dark"}"#.utf8))
        try manager.apply(manager.previewSlim(on: true, now: now))
        try manager.apply(manager.previewSlim(on: false))
        try write(settings, Data(#"{"disableClaudeAiConnectors": true, "theme": "dark"}"#.utf8))
        try manager.apply(manager.previewConnect(.claudeCode))
        var editor = try JSONSettingsEditor(bytes(settings), file: "settings.json")
        try editor.set(["disableClaudeAiConnectors"], to: nil)
        try write(settings, editor.data)
        XCTAssertThrowsError(try manager.previewRestore(.claudeCode)) { XCTAssertEqual($0 as? SettingsSafetyError, .conflict("settings.json")) }
    }

    func testOnlyAppendedMembersAreTakenBackExactly() {
        let appended = Data("{\"a\": 1,\n  \"disableClaudeAiConnectors\": true\n}\n".utf8)
        XCTAssertEqual(ConnectionManager.removingAppendedMember("disableClaudeAiConnectors", from: appended), Data("{\"a\": 1}\n".utf8))
        XCTAssertNil(ConnectionManager.removingAppendedMember("disableClaudeAiConnectors", from: Data("{\"disableClaudeAiConnectors\": true, \"a\": 1}".utf8)))
        XCTAssertNil(ConnectionManager.removingAppendedMember("disableClaudeAiConnectors", from: Data("{\"a\": 1, \"disableClaudeAiConnectors\": true}".utf8)))
        // One line and an empty object get valid JSON too.
        XCTAssertEqual(ConnectionManager.appendingNameOnly(["b"], to: Data(#"{"a": "off"}"#.utf8), existing: ["a": "off"]),
                       Data(#"{"a": "off", "b": "name-only"}"#.utf8))
        XCTAssertEqual(ConnectionManager.renderNameOnly(["a", "b"]), Data("{\n    \"a\": \"name-only\",\n    \"b\": \"name-only\"\n  }".utf8))
    }
}
