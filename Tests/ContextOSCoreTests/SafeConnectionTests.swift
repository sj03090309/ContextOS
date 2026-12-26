import XCTest
import Foundation
@testable import ContextOSCore

final class SafeConnectionTests: XCTestCase {
    private var home: URL!
    private var manager: ConnectionManager { ConnectionManager(home: home, mcpBinaryPath: "/audit/contextos-mcp", cliBinaryPath: "/audit/contextos") }
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-safe-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }
    @discardableResult private func write(_ path: String, _ text: String) throws -> URL {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }
    private func read(_ path: String) throws -> String { try String(contentsOf: home.appendingPathComponent(path), encoding: .utf8) }
    private func json(_ path: String) throws -> [String: Any] { try JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent(path))) as! [String: Any] }

    func testPreviewAndCancelDoNotWriteAnything() throws {
        let original = "# user comment\nmodel = \"audit\"\n"
        try write(".codex/config.toml", original)
        let preview = try manager.previewConnect(.codex)
        XCTAssertTrue(preview.hasChanges)
        XCTAssertEqual(try read(".codex/config.toml"), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".contextos-backups").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".codex/AGENTS.md").path))
    }

    func testMalformedClaudeSettingsAbortBeforeAnyChange() throws {
        try write(".claude.json", "{\"user_key\":\"DUMMY_PRIVATE_VALUE\"}\n")
        let broken = "{\"user_key\":\"DUMMY_PRIVATE_VALUE\","
        let file = try write(".claude/settings.json", broken)
        XCTAssertThrowsError(try manager.previewConnect(.claudeCode))
        XCTAssertThrowsError(try ClaudeIntegration.installPromptHook(at: file, contextosBinaryPath: "/audit/contextos"))
        XCTAssertEqual(try read(".claude/settings.json"), broken)
        XCTAssertEqual(try read(".claude.json"), "{\"user_key\":\"DUMMY_PRIVATE_VALUE\"}\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".contextos-backups").path))
    }

    func testDuplicateJSONKeysAndJSONCommentsFailClosed() throws {
        for content in [#"{"mcpServers":{},"mcpServers":{}}"#, "{\n// keep this comment\n\"other\":true\n}"] {
            try write(".claude.json", content)
            XCTAssertThrowsError(try manager.previewConnect(.claudeCode))
            XCTAssertEqual(try read(".claude.json"), content)
        }
    }

    func testKeysDifferingOnlyInUnicodeNormalizationAreNotDuplicates() throws {
        // Claude Code keeps one Korean project path in both spellings once the
        // folder was opened from Finder (decomposed) and from a shell (composed).
        let composed = "/Users/audit/사진".precomposedStringWithCanonicalMapping
        let decomposed = composed.decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        XCTAssertEqual(composed, decomposed, "Swift calls them equal, which is what misled the duplicate check")
        let first = "\"\(decomposed)\": {\"a\": 1}", second = "\"\(composed)\": {\"a\": 2}"
        try write(".claude.json", "{\n  \"projects\": {\(first), \(second)},\n  \"user_key\": \"keep\"\n}\n")
        let preview = try manager.previewConnect(.claudeCode)
        XCTAssertTrue(preview.hasChanges)
        try manager.apply(preview)
        let after = try Data(contentsOf: home.appendingPathComponent(".claude.json"))
        XCTAssertNotNil(after.range(of: Data(first.utf8)), "the decomposed spelling survives byte for byte")
        XCTAssertNotNil(after.range(of: Data(second.utf8)), "the composed spelling survives byte for byte")
        XCTAssertNotNil((try json(".claude.json")["mcpServers"] as? [String: Any])?["contextos"])
        XCTAssertFalse(try manager.previewConnect(.claudeCode).hasChanges)
        // Each spelling is its own key; the same bytes twice are still a duplicate.
        let editor = try JSONSettingsEditor(after, file: ".claude.json")
        XCTAssertEqual(try editor.value(["projects", decomposed]), Data("{\"a\": 1}".utf8))
        XCTAssertEqual(try editor.value(["projects", composed]), Data("{\"a\": 2}".utf8))
        XCTAssertThrowsError(try JSONSettingsEditor(Data("{\"projects\": {\"\(composed)\": 1, \"\(composed)\": 2}}".utf8), file: ".claude.json"))
    }

    func testClaudeConnectRepeatDisconnectAndRestoreKeepUserSettings() throws {
        try write(".claude.json", "{\n  \"user_key\"  : \"DUMMY_PRIVATE_VALUE\",\n  \"mcpServers\": {\"other\": {\"command\":\"/audit/other\"}}\n}\n")
        try write(".claude/settings.json", #"{"other":true,"hooks":{"Stop":[{"matcher":"keep","hooks":[{"type":"command","command":"/audit/other"},{"type":"command","command":"/old/contextos","args":["hook"],"timeout":20}]}]}}"#)
        try write(".claude/CLAUDE.md", "# User rules\nkeep exactly\n")
        let preview = try manager.previewConnect(.claudeCode)
        XCTAssertFalse(preview.warnings.joined().contains("DUMMY_PRIVATE_VALUE"))
        try manager.apply(preview)
        XCTAssertTrue(try read(".claude.json").contains("\"user_key\"  : \"DUMMY_PRIVATE_VALUE\""))
        XCTAssertFalse(try manager.previewConnect(.claudeCode).hasChanges)
        XCTAssertFalse(preview.files.contains(".claude/CLAUDE.md"))
        XCTAssertEqual(try read(".claude/CLAUDE.md"), "# User rules\nkeep exactly\n", "connect writes no instruction block")
        try manager.apply(manager.previewDisconnect(.claudeCode))
        let root = try json(".claude.json")
        XCTAssertNil((root["mcpServers"] as? [String: Any])?["contextos"])
        XCTAssertNotNil((root["mcpServers"] as? [String: Any])?["other"])
        XCTAssertTrue(try read(".claude/settings.json").contains("/audit/other"))
        XCTAssertTrue(try read(".claude/settings.json").contains("\"matcher\":\"keep\""))
        XCTAssertFalse(try read(".claude/settings.json").contains("/audit/contextos"))
        XCTAssertEqual(try read(".claude/CLAUDE.md"), "# User rules\nkeep exactly\n")
        XCTAssertFalse(try manager.previewDisconnect(.claudeCode).hasChanges)
        try manager.apply(manager.previewRestore(.claudeCode))
        XCTAssertNotNil((try json(".claude.json")["mcpServers"] as? [String: Any])?["contextos"])
        XCTAssertEqual(try read(".claude/CLAUDE.md"), "# User rules\nkeep exactly\n")
        XCTAssertFalse(try manager.previewRestore(.claudeCode).hasChanges)
    }

    private func hookEntries(_ event: String) throws -> [[String: Any]] {
        let hooks = try json(".claude/settings.json")["hooks"] as? [String: Any]
        return ((hooks?[event] as? [[String: Any]]) ?? []).flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
    }

    /// Claude Code may rewrite settings.json without `args`, and receipts from
    /// earlier releases record the `args` form. Neither may block reconnecting.
    func testHookOwnedAcrossArgsFormAndDroppedArgs() throws {
        try write(".claude/CLAUDE.md", "# rules\n")
        try manager.apply(manager.previewConnect(.claudeCode))
        for event in ["UserPromptSubmit", "Stop"] {
            let entries = try hookEntries(event)
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?["command"] as? String, "/audit/contextos hook")
            XCTAssertNil(entries.first?["args"])
        }
        let receiptURL = home.appendingPathComponent(".contextos-backups/owners/claude.json")
        var receipt = try JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as! [String: Any]
        let legacy = try JSONSerialization.data(withJSONObject: ["type": "command", "command": "/audit/contextos", "args": ["hook"], "timeout": 20], options: .sortedKeys)
        receipt["mutations"] = (receipt["mutations"] as! [[String: Any]]).map { mutation in
            var mutation = mutation
            if mutation["kind"] as? String == "hook" { mutation["after"] = legacy.base64EncodedString() }
            return mutation
        }
        try JSONSerialization.data(withJSONObject: receipt).write(to: receiptURL)
        try write(".claude/settings.json", try read(".claude/settings.json").replacingOccurrences(of: "/audit/contextos hook", with: "/audit/contextos"))

        let reconnect = try manager.previewConnect(.claudeCode)
        XCTAssertTrue(reconnect.hasChanges)
        try manager.apply(reconnect)
        XCTAssertEqual(try hookEntries("Stop").compactMap { $0["command"] as? String }, ["/audit/contextos hook"])
        XCTAssertFalse(try manager.previewConnect(.claudeCode).hasChanges)
        try manager.apply(manager.previewDisconnect(.claudeCode))
        XCTAssertTrue(try hookEntries("UserPromptSubmit").isEmpty)
        XCTAssertTrue(try hookEntries("Stop").isEmpty)
    }

    private func hookGroups(_ event: String) throws -> [[String: Any]] {
        ((try json(".claude/settings.json")["hooks"] as? [String: Any])?[event] as? [[String: Any]]) ?? []
    }

    private func commands(_ group: [String: Any]) -> [String] {
        ((group["hooks"] as? [[String: Any]]) ?? []).compactMap { $0["command"] as? String }
    }

    /// A new connection registers the hook for four events, the tool ones
    /// under their own matchers; disconnecting removes those entries and
    /// nothing of the user's.
    func testConnectRegistersFourHookEventsAndDisconnectRemovesOnlyOurs() throws {
        try write(".claude/settings.json", #"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/audit/guard"}]},{"matcher":"Read","hooks":[{"type":"command","command":"/audit/read-log","timeout":5}]}],"PostToolUse":[{"matcher":"Edit","hooks":[{"type":"command","command":"/audit/format"}]}]}}"#)
        let userGroups = try hookGroups("PreToolUse") as NSArray
        try manager.apply(manager.previewConnect(.claudeCode))

        for event in ["UserPromptSubmit", "Stop"] {
            let groups = try hookGroups(event)
            XCTAssertEqual(groups.count, 1, event)
            XCTAssertNil(groups.first?["matcher"], event)
            XCTAssertEqual(commands(try XCTUnwrap(groups.first)), ["/audit/contextos hook"], event)
        }
        let groups = try hookGroups("PreToolUse")
        XCTAssertEqual(groups.map { $0["matcher"] as? String }, ["Bash", "Read", "Read"])
        XCTAssertEqual(groups.map(commands), [["/audit/guard"], ["/audit/read-log"], ["/audit/contextos hook"]])
        let after = try hookGroups("PostToolUse")
        XCTAssertEqual(after.map { $0["matcher"] as? String }, ["Edit", "Bash|Grep"])
        XCTAssertEqual(after.map(commands), [["/audit/format"], ["/audit/contextos hook"]])
        XCTAssertFalse(try manager.previewConnect(.claudeCode).hasChanges)

        try manager.apply(manager.previewDisconnect(.claudeCode))
        XCTAssertEqual(try hookGroups("PreToolUse") as NSArray, userGroups)
        XCTAssertEqual(try hookEntries("PostToolUse").compactMap { $0["command"] as? String }, ["/audit/format"])
        let hooks = try XCTUnwrap(try json(".claude/settings.json")["hooks"] as? [String: Any])
        XCTAssertNil(hooks["UserPromptSubmit"])
        XCTAssertNil(hooks["Stop"])
        XCTAssertFalse(try read(".claude/settings.json").contains("contextos"))
    }

    /// A connection made before the Read hook existed recorded two hooks.
    /// Reconnecting adds the third and records it, and disconnecting then
    /// removes all three.
    func testReceiptWithTwoHooksGainsTheReadHookOnReconnect() throws {
        try write(".claude/settings.json", #"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/audit/guard"}]}]}}"#)
        try manager.apply(manager.previewConnect(.claudeCode))
        // As the earlier release left it: no PreToolUse entry of ours, none recorded.
        let receiptURL = home.appendingPathComponent(".contextos-backups/owners/claude.json")
        var receipt = try JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as! [String: Any]
        func recordedHooks(_ receipt: [String: Any]) -> [String] {
            (receipt["mutations"] as! [[String: Any]]).filter { $0["kind"] as? String == "hook" }
                .compactMap { ($0["path"] as? [String])?.last }
        }
        XCTAssertEqual(recordedHooks(receipt), ["UserPromptSubmit", "Stop", "PreToolUse", "PostToolUse"])
        receipt["mutations"] = (receipt["mutations"] as! [[String: Any]]).filter { ($0["path"] as? [String]) != ["hooks", "PreToolUse"] }
        try JSONSerialization.data(withJSONObject: receipt).write(to: receiptURL)
        var settings = try json(".claude/settings.json")
        var hooks = settings["hooks"] as! [String: Any]
        hooks["PreToolUse"] = (hooks["PreToolUse"] as! [[String: Any]]).filter { $0["matcher"] as? String != "Read" }
        settings["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: settings, options: [.withoutEscapingSlashes])
            .write(to: home.appendingPathComponent(".claude/settings.json"))
        XCTAssertEqual(try hookGroups("PreToolUse").map(commands), [["/audit/guard"]])

        let reconnect = try manager.previewConnect(.claudeCode)
        XCTAssertTrue(reconnect.hasChanges)
        XCTAssertTrue(reconnect.files.contains(".claude/settings.json"))
        try manager.apply(reconnect)
        XCTAssertEqual(try hookGroups("PreToolUse").map(commands), [["/audit/guard"], ["/audit/contextos hook"]])
        XCTAssertEqual(try hookEntries("UserPromptSubmit").count, 1)
        XCTAssertEqual(try hookEntries("Stop").count, 1)
        XCTAssertEqual(recordedHooks(try JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as! [String: Any]),
                       ["UserPromptSubmit", "Stop", "PreToolUse", "PostToolUse"])
        XCTAssertFalse(try manager.previewConnect(.claudeCode).hasChanges)

        try manager.apply(manager.previewDisconnect(.claudeCode))
        XCTAssertEqual(try hookGroups("PreToolUse").map(commands), [["/audit/guard"]])
        XCTAssertTrue(try hookEntries("UserPromptSubmit").isEmpty)
        XCTAssertTrue(try hookEntries("Stop").isEmpty)
        XCTAssertFalse(try read(".claude/settings.json").contains("contextos"))
    }

    /// A connection made on 2026-12-14 has three hooks. Its settings report
    /// the missing `PostToolUse` (the app asks to apply again), and applying
    /// again adds and records it; disconnecting removes all four.
    func testConnectionWithoutTheSearchHookIsReportedAndGainsItOnReconnect() throws {
        try write(".claude/settings.json", #"{"hooks":{"PostToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/audit/lint"}]}]}}"#)
        // Detection counts only a hook whose program exists.
        let binary = try write("bin/contextos", "#!/bin/sh\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let manager = ConnectionManager(home: home, mcpBinaryPath: "/audit/contextos-mcp", cliBinaryPath: binary.path)
        try manager.apply(manager.previewConnect(.claudeCode))
        let settingsURL = home.appendingPathComponent(".claude/settings.json")
        XCTAssertEqual(ConnectionManager.missingHookEvents(settings: try Data(contentsOf: settingsURL),
                                                           registrations: RuntimeContract.claudeHookEvents), [])
        let receiptURL = home.appendingPathComponent(".contextos-backups/owners/claude.json")
        var receipt = try JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as! [String: Any]
        receipt["mutations"] = (receipt["mutations"] as! [[String: Any]]).filter { ($0["path"] as? [String]) != ["hooks", "PostToolUse"] }
        try JSONSerialization.data(withJSONObject: receipt).write(to: receiptURL)
        var settings = try json(".claude/settings.json")
        var hooks = settings["hooks"] as! [String: Any]
        hooks["PostToolUse"] = (hooks["PostToolUse"] as! [[String: Any]]).filter { $0["matcher"] as? String != "Bash|Grep" }
        settings["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: settings, options: [.withoutEscapingSlashes]).write(to: settingsURL)
        XCTAssertEqual(ConnectionManager.missingHookEvents(settings: try Data(contentsOf: settingsURL),
                                                           registrations: RuntimeContract.claudeHookEvents), ["PostToolUse"])

        let reconnect = try manager.previewConnect(.claudeCode)
        XCTAssertTrue(reconnect.hasChanges)
        try manager.apply(reconnect)
        XCTAssertEqual(try hookGroups("PostToolUse").map(commands), [["/audit/lint"], [binary.path + " hook"]])
        XCTAssertEqual(ConnectionManager.missingHookEvents(settings: try Data(contentsOf: settingsURL),
                                                           registrations: RuntimeContract.claudeHookEvents), [])
        XCTAssertFalse(try manager.previewConnect(.claudeCode).hasChanges)
        try manager.apply(manager.previewDisconnect(.claudeCode))
        XCTAssertEqual(try hookGroups("PostToolUse").map(commands), [["/audit/lint"]])
        XCTAssertFalse(try read(".claude/settings.json").contains("contextos"))
    }

    /// Removing our entry drops a group it leaves with nothing but a matcher;
    /// a group that holds anything else of the user's stays.
    func testRemovingOurHookDropsOnlyAGroupItEmptied() throws {
        let ours: [String: Any] = ["type": "command", "command": "/audit/contextos hook", "timeout": 20]
        let expected = try ConnectionManager.hookEntry(binary: "/audit/contextos")
        let user: [String: Any] = ["type": "command", "command": "/audit/read-log"]
        func removing(from groups: [[String: Any]]) throws -> [[String: Any]]? {
            var editor = try JSONSettingsEditor(try JSONSerialization.data(withJSONObject: ["hooks": ["PreToolUse": groups]]), file: "settings.json")
            try ConnectionManager.updateHooks(&editor, event: "PreToolUse", insert: nil, expected: expected)
            return try editor.value(["hooks", "PreToolUse"]).map { try JSONSerialization.jsonObject(with: $0) as! [[String: Any]] }
        }
        func assertRemoving(from groups: [[String: Any]], leaves kept: [[String: Any]]?, line: UInt = #line) throws {
            XCTAssertEqual(try removing(from: groups).map { $0 as NSArray }, kept.map { $0 as NSArray }, line: line)
        }
        let empty: [[String: Any]] = []
        // Ours alone under a matcher, as connect writes it: the whole event goes.
        try assertRemoving(from: [["matcher": "Read", "hooks": [ours]]], leaves: nil)
        // Ours beside the user's entry: the group stays with theirs.
        try assertRemoving(from: [["matcher": "Read", "hooks": [ours, user]]], leaves: [["matcher": "Read", "hooks": [user]]])
        // A group carrying another key of the user's is kept, emptied.
        try assertRemoving(from: [["matcher": "Read", "description": "mine", "hooks": [ours]]],
                           leaves: [["matcher": "Read", "description": "mine", "hooks": empty]])
        // A matcher group that was already empty was never ours.
        try assertRemoving(from: [["matcher": "Write", "hooks": empty], ["matcher": "Read", "hooks": [ours]]],
                           leaves: [["matcher": "Write", "hooks": empty]])
        // The user's own Read group and ours side by side.
        try assertRemoving(from: [["matcher": "Read", "hooks": [user]], ["matcher": "Read", "hooks": [ours]]],
                           leaves: [["matcher": "Read", "hooks": [user]]])
    }

    /// The block an earlier connect wrote and the user then removed by hand
    /// (as on this Mac) is not written back, and an edited one no longer
    /// stops the reconnect: connect has nothing to write in that file.
    func testRemovedInstructionBlockStaysRemovedAndEditedBlockNoLongerBlocksReconnect() throws {
        try write(".claude/CLAUDE.md", "# User rules\nkeep exactly\n")
        try RetiredInstruction.connect(.claudeCode, with: manager, block: RetiredInstruction.block616)
        let connected = try read(".claude/CLAUDE.md")
        XCTAssertTrue(connected.contains("ContextOS:begin"))

        let removed = "# User rules\nkeep exactly\n## my own ContextOS rule\n"
        try write(".claude/CLAUDE.md", removed)
        let reconnect = try manager.previewConnect(.claudeCode)
        XCTAssertFalse(reconnect.files.contains(".claude/CLAUDE.md"))
        XCTAssertTrue(reconnect.warnings.isEmpty)
        try manager.apply(reconnect)
        XCTAssertEqual(try read(".claude/CLAUDE.md"), removed)
        XCTAssertFalse(try manager.previewConnect(.claudeCode).hasChanges)

        try manager.apply(manager.previewDisconnect(.claudeCode))
        try RetiredInstruction.connect(.claudeCode, with: manager, block: RetiredInstruction.block616)
        let edited = try read(".claude/CLAUDE.md").replacingOccurrences(of: "ContextOS:end", with: "user edit -->\n<!-- ContextOS:end")
        try write(".claude/CLAUDE.md", edited)
        let kept = try manager.previewConnect(.claudeCode)
        XCTAssertFalse(kept.files.contains(".claude/CLAUDE.md"))
        XCTAssertTrue(kept.warnings.contains { $0.contains("손대지 않았어요") })
        try manager.apply(kept)
        XCTAssertEqual(try read(".claude/CLAUDE.md"), edited)
    }

    func testHookCommandQuotesPathAndLeavesLookalikeHooks() throws {
        let foreign = ["cd /tmp && /x/contextos", "/x/notcontextos hook"]
        try write(".claude/settings.json", #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"cd /tmp && /x/contextos"},{"type":"command","command":"/x/notcontextos hook"}]}]}}"#)
        let spaced = ConnectionManager(home: home, mcpBinaryPath: "/audit/contextos-mcp", cliBinaryPath: "/audit/My Apps/it's/contextos")
        try spaced.apply(spaced.previewConnect(.claudeCode))
        XCTAssertEqual(try hookEntries("Stop").compactMap { $0["command"] as? String }, foreign + [#"'/audit/My Apps/it'\''s/contextos' hook"#])
        XCTAssertFalse(try spaced.previewConnect(.claudeCode).hasChanges)
        try spaced.apply(spaced.previewDisconnect(.claudeCode))
        XCTAssertEqual(try hookEntries("Stop").compactMap { $0["command"] as? String }, foreign)
    }

    func testUnmarkedCodexTableIsUpdatedOnceAndUserKeysSurviveDisconnect() throws {
        let original = "# user top comment\nmodel = \"audit\"\n[mcp_servers.contextos] # keep header\ncommand = '/audit/user-server' # keep command comment\nargs = [\"--user-option\"]\nenabled = true\n[mcp_servers.contextos.env]\nUSER_KEY = \"DUMMY_PRIVATE_VALUE\"\n[mcp_servers.other]\ncommand = \"other\"\n"
        try write(".codex/config.toml", original)
        try manager.apply(manager.previewConnect(.codex))
        var connected = try read(".codex/config.toml")
        XCTAssertEqual(connected.components(separatedBy: "[mcp_servers.contextos]").count - 1, 1)
        XCTAssertTrue(connected.contains("# keep header"))
        XCTAssertTrue(connected.contains("# keep command comment"))
        XCTAssertTrue(connected.contains("USER_KEY = \"DUMMY_PRIVATE_VALUE\""))
        XCTAssertFalse(try manager.previewConnect(.codex).hasChanges)
        try manager.apply(manager.previewDisconnect(.codex))
        connected = try read(".codex/config.toml")
        XCTAssertTrue(connected.contains("'/audit/user-server'"))
        XCTAssertTrue(connected.contains("[\"--user-option\"]"))
        XCTAssertTrue(connected.contains("USER_KEY = \"DUMMY_PRIVATE_VALUE\""))
        XCTAssertTrue(connected.contains("[mcp_servers.other]"))
        XCTAssertFalse(try manager.previewDisconnect(.codex).hasChanges)
    }

    func testQuotedCodexTableAndEscapedExecutablePath() throws {
        try write(".codex/config.toml", "[\"mcp_servers\".'contextos']\ncommand = \"old\"\nargs = []\n")
        let custom = ConnectionManager(home: home, mcpBinaryPath: "/audit/a \"quote\"/contextos-mcp", cliBinaryPath: "/audit/contextos")
        try custom.apply(custom.previewConnect(.codex))
        let content = try read(".codex/config.toml")
        XCTAssertEqual(content.components(separatedBy: "contextos']").count - 1, 1)
        XCTAssertTrue(content.contains("\\\"quote\\\""))
    }

    func testQuotedTOMLWhitespaceDoesNotAliasManagedTable() throws {
        for header in ["[' mcp_servers '.contextos]", "[mcp_servers.\" contextos \"]"] {
            let original = header + "\ncommand = \"/user/foreign\"\nargs = [\"keep\"]\n"
            try write(".codex/config.toml", original)
            let preview = try manager.previewConnect(.codex)
            try manager.apply(preview)
            XCTAssertTrue(try read(".codex/config.toml").hasPrefix(original))
            XCTAssertTrue(try read(".codex/config.toml").contains("[mcp_servers.contextos]"))
            try manager.apply(manager.previewDisconnect(.codex))
            XCTAssertEqual(try read(".codex/config.toml"), original)
        }
    }

    func testUnclosedUnrelatedTOMLStringFailsBeforeAnyWrite() throws {
        for original in ["model = \"unfinished\n", "model = 'unfinished\n"] {
            try write(".codex/config.toml", original)
            XCTAssertThrowsError(try manager.previewConnect(.codex))
            XCTAssertEqual(try read(".codex/config.toml"), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".contextos-backups").path))
        }
    }

    func testLegacyMarkedCodexToolApprovalsSurviveConnectAndDisconnect() throws {
        let original = "# ContextOS:begin\n[mcp_servers.contextos]\ncommand = \"/user/contextos-mcp\"\nargs = [\"--user\"]\n\n[mcp_servers.contextos.tools.read_optimized]\napproval_mode = \"prompt\"\ncommand = \"USER_TOOL\"\nargs = [\"keep\"]\n# ContextOS:end\n"
        try write(".codex/config.toml", original)
        let preview = try manager.previewConnect(.codex)
        XCTAssertEqual(try read(".codex/config.toml"), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".contextos-backups").path))
        try manager.apply(preview)
        let connected = try read(".codex/config.toml")
        XCTAssertTrue(connected.contains("command = \"/audit/contextos-mcp\"\nargs = []"))
        XCTAssertTrue(connected.contains("approval_mode = \"prompt\"\ncommand = \"USER_TOOL\"\nargs = [\"keep\"]"))
        XCTAssertFalse(try manager.previewConnect(.codex).hasChanges)
        try manager.apply(manager.previewDisconnect(.codex))
        XCTAssertEqual(try read(".codex/config.toml"), original)
    }

    /// Codex writes a tool approval as a child table of the registration,
    /// normally inside the markers. It must lock neither reconnect nor
    /// disconnect; without the registration Codex refuses to start on it, so
    /// disconnect takes it out and says so.
    func testToolApprovalsCodexAddsDoNotLockAnOwnedRegistration() throws {
        for inside in [true, false] {
            let temporary = home.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            let custom = ConnectionManager(home: temporary, mcpBinaryPath: "/audit/contextos-mcp", cliBinaryPath: "/audit/contextos")
            try custom.apply(custom.previewConnect(.codex))
            let file = temporary.appendingPathComponent(".codex/config.toml")
            let source = try String(contentsOf: file, encoding: .utf8)
            let child = "[mcp_servers.contextos.tools.read_optimized]\napproval_mode = \"prompt\"\n"
            let extended = inside ? source.replacingOccurrences(of: "# ContextOS:end", with: child + "# ContextOS:end") : source + child
            try extended.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertFalse(try custom.previewConnect(.codex).hasChanges)
            let disconnect = try custom.previewDisconnect(.codex)
            XCTAssertTrue(disconnect.warnings.contains { $0.contains("도구 승인") })
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), extended)
            try custom.apply(disconnect)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "")
        }
    }

    func testForeignTablesInsideContextOSMarkersRemainRejected() throws {
        let source = "# ContextOS:begin\n[mcp_servers.contextos]\ncommand = \"old\"\nargs = []\n[mcp_servers.other]\ncommand = \"USER_TOOL\"\n# ContextOS:end\n"
        try write(".codex/config.toml", source)
        XCTAssertThrowsError(try manager.previewConnect(.codex))
        XCTAssertEqual(try read(".codex/config.toml"), source)
    }

    func testDuplicateAndMalformedCodexTablesAreNotRewritten() throws {
        for content in ["[mcp_servers.contextos]\ncommand=\"a\"\n[mcp_servers.contextos]\ncommand=\"b\"\n", "# ContextOS:begin\n[mcp_servers.contextos]\ncommand=\"a\"\n", "[mcp_servers.contextos]\ncommand = \"unterminated\nargs=[]\n"] {
            try write(".codex/config.toml", content)
            XCTAssertThrowsError(try manager.previewConnect(.codex))
            XCTAssertEqual(try read(".codex/config.toml"), content)
        }
    }

    func testFakeTableInsideMultilineStringIsNotTouched() throws {
        let userText = "description = '''\n[mcp_servers.contextos]\ncommand = \"inside documentation\"\n'''\n"
        try write(".codex/config.toml", userText)
        try manager.apply(manager.previewConnect(.codex))
        XCTAssertTrue(try read(".codex/config.toml").hasPrefix(userText))
        try manager.apply(manager.previewDisconnect(.codex))
        XCTAssertEqual(try read(".codex/config.toml"), userText)
    }

    func testDisconnectRefusesUserEditedOwnedFields() throws {
        try manager.apply(manager.previewConnect(.claudeCode))
        var editor = try JSONSettingsEditor(Data(try read(".claude.json").utf8), file: ".claude.json")
        try editor.set(["mcpServers", "contextos", "new_user_key"], to: JSONSettingsEditor.encode("keep"))
        try write(".claude.json", String(data: editor.data, encoding: .utf8)!)
        let before = try read(".claude.json")
        XCTAssertThrowsError(try manager.previewDisconnect(.claudeCode))
        XCTAssertEqual(try read(".claude.json"), before)
    }

    func testUnownedRegistrationIsNeverDeleted() throws {
        let content = "[mcp_servers.contextos]\ncommand=\"/audit/user-tool\"\nargs=[]\n"
        try write(".codex/config.toml", content)
        XCTAssertFalse(try manager.previewDisconnect(.codex).hasChanges)
        XCTAssertEqual(try read(".codex/config.toml"), content)
    }

    func testCorruptManagementRecordFailsClosed() throws {
        try write(".contextos-backups/owners/codex.json", #"{"version":1,"agent":"Codex","mutations":[{"kind":"tomlValue","file":".codex/config.toml","path":[]}] }"#)
        XCTAssertThrowsError(try manager.previewDisconnect(.codex))
        XCTAssertThrowsError(try manager.previewConnect(.codex))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".codex/config.toml").path))
    }

    func testConcurrentEditAfterPreviewAbortsAllWrites() throws {
        try write(".codex/config.toml", "# original\n")
        let preview = try manager.previewConnect(.codex)
        try write(".codex/config.toml", "# concurrent user edit\n")
        XCTAssertThrowsError(try manager.apply(preview))
        XCTAssertEqual(try read(".codex/config.toml"), "# concurrent user edit\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".codex/AGENTS.md").path))
    }

    func testConcurrentEditWhilePreviewIsBuiltCannotBecomeItsBaseline() throws {
        try write(".claude.json", #"{"keep":"original"}"#)
        let transaction = SettingsTransaction(home: home)
        var snapshot = SettingsSnapshot(transaction: transaction)
        var editor = try JSONSettingsEditor(snapshot.read(".claude.json"), file: ".claude.json")
        try editor.set(["contextos"], to: JSONSettingsEditor.encode(true))
        // Another editor saves after parsing but before the preview is ready.
        let concurrent = #"{"keep":"concurrent-user-edit"}"#
        try write(".claude.json", concurrent)
        let change = try snapshot.change(".claude.json", after: editor.data)
        XCTAssertThrowsError(try transaction.apply([change], agent: "test", action: "connect"))
        XCTAssertEqual(try read(".claude.json"), concurrent)
    }

    func testPreviewSnapshotRemembersInitiallyMissingFile() throws {
        let transaction = SettingsTransaction(home: home)
        var snapshot = SettingsSnapshot(transaction: transaction)
        XCTAssertNil(try snapshot.read(".codex/AGENTS.md"))
        try write(".codex/AGENTS.md", "Concurrent new user rules\n")
        let change = try snapshot.change(".codex/AGENTS.md", after: Data("ContextOS rules\n".utf8))
        XCTAssertNil(change.before)
        XCTAssertThrowsError(try transaction.apply([change], agent: "test", action: "connect"))
        XCTAssertEqual(try read(".codex/AGENTS.md"), "Concurrent new user rules\n")
    }

    func testPartialFailureRollsBackEarlierFiles() throws {
        try write("a.json", "old-a"); try write("b.json", "old-b")
        let transaction = SettingsTransaction(home: home)
        let edits = try [transaction.change("a.json", after: Data("new-a".utf8)), transaction.change("b.json", after: Data("new-b".utf8))]
        XCTAssertThrowsError(try transaction.apply(edits, agent: "test", action: "connect", beforeWrite: { index in
            if index == 1 { throw CocoaError(.fileWriteNoPermission) }
        }))
        XCTAssertEqual(try read("a.json"), "old-a")
        XCTAssertEqual(try read("b.json"), "old-b")
    }

    func testRollbackDoesNotOverwriteConcurrentChanges() throws {
        try write("a.json", "old-a"); try write("b.json", "old-b")
        let transaction = SettingsTransaction(home: home)
        let edits = try [transaction.change("a.json", after: Data("new-a".utf8)), transaction.change("b.json", after: Data("new-b".utf8))]
        XCTAssertThrowsError(try transaction.apply(edits, agent: "test", action: "connect", beforeWrite: { index in
            if index == 1 { try self.write("a.json", "concurrent-user-edit"); throw CocoaError(.fileWriteNoPermission) }
        })) { error in XCTAssertEqual(error as? SettingsSafetyError, .rollbackConflict) }
        XCTAssertEqual(try read("a.json"), "concurrent-user-edit")
    }

    func testRestoreIsByteExactAndRefusesLaterUserEdit() throws {
        let original = "# user comment\nmodel = \"audit\"\n"
        try write(".codex/config.toml", original)
        try manager.apply(manager.previewConnect(.codex))
        try manager.apply(manager.previewRestore(.codex))
        XCTAssertEqual(try read(".codex/config.toml"), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".codex/AGENTS.md").path))
        try manager.apply(manager.previewConnect(.codex))
        try write(".codex/config.toml", try read(".codex/config.toml") + "# user changed later\n")
        XCTAssertThrowsError(try manager.previewRestore(.codex))
        XCTAssertTrue(try read(".codex/config.toml").contains("# user changed later"))
    }

    func testInterruptedSettingsApplyCanBeExplicitlyRestored() throws {
        try write(".claude.json", "{}\n")
        try write(".claude/settings.json", "{}\n")
        let preview = try manager.previewConnect(.claudeCode)
        let backup = SettingsBackup(id: UUID(), agent: ManagedAgent.claudeCode.rawValue,
                                    action: "connect", date: Date(), committed: false,
                                    changes: preview.changes.filter { $0.before != $0.after })
        let backupFile = ".contextos-backups/history/" + backup.id.uuidString + ".json"
        try write(backupFile, String(data: JSONEncoder().encode(backup), encoding: .utf8)!)
        // A stopped process completed the first setting but never the others
        // or ownership receipt. Model that state without crashing the tests.
        let first = try XCTUnwrap(backup.changes.first)
        try write(first.relativePath, String(data: try XCTUnwrap(first.after), encoding: .utf8)!)
        let restore = try manager.previewRestore(.claudeCode)
        XCTAssertTrue(restore.hasChanges)
        XCTAssertTrue(restore.warnings.joined().contains("중단"))
        try manager.apply(restore)
        XCTAssertEqual(try read(".claude.json"), "{}\n")
        XCTAssertEqual(try read(".claude/settings.json"), "{}\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".contextos-backups/owners/claude.json").path))
    }

    func testInterruptedApplyRestoreRefusesConcurrentUserChanges() throws {
        try write(".claude.json", "{}\n")
        try write(".claude/settings.json", "{}\n")
        let preview = try manager.previewConnect(.claudeCode)
        let backup = SettingsBackup(id: UUID(), agent: ManagedAgent.claudeCode.rawValue,
                                    action: "connect", date: Date(), committed: false,
                                    changes: preview.changes.filter { $0.before != $0.after })
        try write(".contextos-backups/history/" + backup.id.uuidString + ".json",
                  String(data: JSONEncoder().encode(backup), encoding: .utf8)!)
        let first = try XCTUnwrap(backup.changes.first)
        try write(first.relativePath, String(data: try XCTUnwrap(first.after), encoding: .utf8)!)
        let concurrent = #"{"user_key":"new-user-setting"}"#
        try write(".claude/settings.json", concurrent)
        XCTAssertThrowsError(try manager.previewRestore(.claudeCode))
        XCTAssertEqual(try read(".claude/settings.json"), concurrent)
        XCTAssertEqual(try read(first.relativePath), String(data: first.after!, encoding: .utf8)!)
    }

    func testRolledBackAttemptDoesNotHidePreviousRestorableBackup() throws {
        let original = "model = \"user-model\"\n"
        try write(".codex/config.toml", original)
        try manager.apply(manager.previewConnect(.codex))
        let rolledBack = try manager.previewDisconnect(.codex)
        let backup = SettingsBackup(id: UUID(), agent: ManagedAgent.codex.rawValue,
                                    action: "disconnect", date: Date().addingTimeInterval(1), committed: false,
                                    changes: rolledBack.changes.filter { $0.before != $0.after })
        try write(".contextos-backups/history/" + backup.id.uuidString + ".json",
                  String(data: JSONEncoder().encode(backup), encoding: .utf8)!)
        // All files still equal the interrupted attempt's 'before' bytes.
        try manager.apply(manager.previewRestore(.codex))
        XCTAssertEqual(try read(".codex/config.toml"), original)
    }

    func testBackupsArePrivateAndDoNotAppearInPreview() throws {
        try write(".claude.json", #"{"user_key":"DUMMY_PRIVATE_VALUE"}"#)
        let backup = try XCTUnwrap(manager.apply(manager.previewConnect(.claudeCode)))
        let attrs = try FileManager.default.attributesOfItem(atPath: backup.path)
        XCTAssertEqual((attrs[.posixPermissions] as? Int).map { $0 & 0o777 }, 0o600)
        let rootAttrs = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(".contextos-backups").path)
        XCTAssertEqual((rootAttrs[.posixPermissions] as? Int).map { $0 & 0o777 }, 0o700)
        XCTAssertTrue(String(data: try Data(contentsOf: backup), encoding: .utf8)!.contains("before"))
    }

    func testSymlinkedConfigAndDirectoryAreRejected() throws {
        let outside = try write("outside.json", "{}")
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".claude.json"), withDestinationURL: outside)
        XCTAssertThrowsError(try manager.previewConnect(.claudeCode))
        XCTAssertEqual(try read("outside.json"), "{}")
    }
}
