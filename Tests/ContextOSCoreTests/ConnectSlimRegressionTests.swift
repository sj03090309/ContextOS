import XCTest
import Foundation
@testable import ContextOSCore

/// Connection and Slim defects found by the 2026-12-26 audit. Every file is
/// in a disposable home.
final class ConnectSlimRegressionTests: XCTestCase {
    private var home: URL!
    private let now = Date()
    private var manager: ConnectionManager { manager() }
    private func manager(_ folder: String = "/audit") -> ConnectionManager {
        var manager = ConnectionManager(home: home, mcpBinaryPath: folder + "/contextos-mcp", cliBinaryPath: folder + "/contextos")
        manager.environment = [:]
        return manager
    }
    private let config = ".codex/config.toml", hooks = ".codex/hooks.json"
    private let state = ".claude.json", settings = ".claude/settings.json"

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-connect-slim-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }
    private func url(_ path: String) -> URL { home.appendingPathComponent(path) }
    private func write(_ path: String, _ text: String) throws {
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url(path))
    }
    private func read(_ path: String) throws -> String { String(decoding: try Data(contentsOf: url(path)), as: UTF8.self) }
    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }
    private func json(_ path: String) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url(path))) as! [String: Any]
    }
    private func server() throws -> [String: Any]? { (try json(state)["mcpServers"] as? [String: Any])?["contextos"] as? [String: Any] }
    private func connect(_ agent: ManagedAgent, _ folder: String = "/audit") throws { try manager(folder).apply(manager(folder).previewConnect(agent)) }
    private func disconnect(_ agent: ManagedAgent) throws { try manager.apply(manager.previewDisconnect(agent)) }
    private func restore(_ agent: ManagedAgent) throws { try manager.apply(manager.previewRestore(agent)) }
    private func reset() throws {
        try FileManager.default.removeItem(at: home)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    // MARK: - config.toml after Codex wrote to it

    /// Codex puts a new table before the closing marker (as 0.172.0 does for
    /// a hook approval, a trusted project and `features enable`). Reconnect
    /// and disconnect work, and its table stays.
    func testTablesCodexAddsInsideTheMarkersStay() throws {
        let user = "# mine\nmodel = \"x\"\n"
        for table in ["[hooks.state.\"/h/.codex/hooks.json:stop:0:0\"]\ntrusted_hash = \"sha256:00\"\n",
                      "[projects.\"/work\"]\ntrust_level = \"trusted\"\n", "[features]\nhooks = true\n"] {
            try reset()
            try write(config, user)
            try connect(.codex)
            let written = try read(config).replacingOccurrences(of: "# ContextOS:end", with: "\n" + table + "# ContextOS:end")
            try write(config, written)
            XCTAssertFalse(try manager.previewConnect(.codex).hasChanges, table)
            try connect(.codex, "/moved")
            XCTAssertEqual(try read(config), written.replacingOccurrences(of: "/audit/contextos-mcp", with: "/moved/contextos-mcp"))
            try disconnect(.codex)
            XCTAssertEqual(try read(config), user + "\n" + table)
        }
    }

    /// `codex mcp add` rewrites the server tables: the opening marker and an
    /// empty `args` go. `codex mcp remove` leaves the closing marker alone.
    func testCodexMCPCommandsDoNotLockTheConnection() throws {
        try connect(.codex)
        let other = "\n[mcp_servers.other]\ncommand = \"/bin/x\"\n"
        let added = "model = \"x\"\n\n[mcp_servers.contextos]\ncommand = \"/audit/contextos-mcp\"\n" + other + "# ContextOS:end\n"
        try write(config, added)
        XCTAssertFalse(try manager.previewConnect(.codex).hasChanges)
        try connect(.codex, "/moved")
        XCTAssertEqual(try read(config), added.replacingOccurrences(of: "/audit/", with: "/moved/"))
        try disconnect(.codex)
        XCTAssertEqual(try read(config), "model = \"x\"\n\n" + other)

        try write(config, "model = \"x\"\n")
        try connect(.codex)
        let connected = try read(config)
        try write(config, "model = \"x\"\n# ContextOS:end\n")
        try connect(.codex)
        XCTAssertEqual(try read(config), connected)
        try write(config, "model = \"x\"\n# ContextOS:end\n")
        try disconnect(.codex)
        XCTAssertEqual(try read(config), "model = \"x\"\n")
    }

    /// Tool approvals are only settings of our registration, and Codex does
    /// not start on them alone. A key only a user writes stops disconnect.
    func testApprovalsGoWithTheRegistrationButUserKeysStopDisconnect() throws {
        try connect(.codex)
        let approved = try read(config).replacingOccurrences(
            of: "# ContextOS:end", with: "enabled = false\n\n[mcp_servers.contextos.tools.recall]\napproval_mode = \"approve\"\n# ContextOS:end")
        try write(config, approved)
        let again = try manager.previewConnect(.codex)
        XCTAssertFalse(again.hasChanges)
        XCTAssertTrue(again.warnings.contains { $0.contains("enabled = false") })
        let preview = try manager.previewDisconnect(.codex)
        XCTAssertTrue(preview.warnings.contains { $0.contains("도구 승인") })
        try manager.apply(preview)
        XCTAssertFalse(try read(config).contains("contextos"))
        XCTAssertFalse(try read(config).contains("ContextOS"))
        try restore(.codex)
        XCTAssertEqual(try read(config), approved, "the backup brings the approvals back")

        for mine in ["startup_timeout_sec = 30\n", "[mcp_servers.contextos.env]\nKEY = \"v\"\n"] {
            try reset()
            try connect(.codex)
            let edited = try read(config).replacingOccurrences(of: "# ContextOS:end", with: mine + "# ContextOS:end")
            try write(config, edited)
            XCTAssertThrowsError(try manager.previewDisconnect(.codex)) { XCTAssertEqual($0 as? SettingsSafetyError, .userKeys("config.toml")) }
            try connect(.codex, "/moved")
            XCTAssertEqual(try read(config), edited.replacingOccurrences(of: "/audit/", with: "/moved/"))
        }
        // Another program under our name is the user's.
        try write(config, try read(config).replacingOccurrences(of: "/moved/contextos-mcp", with: "/user/server"))
        XCTAssertThrowsError(try manager.previewConnect(.codex)) { XCTAssertEqual($0 as? SettingsSafetyError, .edited("config.toml")) }
        XCTAssertThrowsError(try manager.previewDisconnect(.codex)) { XCTAssertEqual($0 as? SettingsSafetyError, .edited("config.toml")) }
    }

    /// The user's command and args, taken over key by key, survive any number
    /// of connects, also when the approvals that made it so are gone.
    func testUserCommandComesBackAfterConnectingTwice() throws {
        try write(state, #"{"mcpServers": {"contextos": {"command": "/custom/wrapper.sh", "args": ["--profile", "work"]}}}"#)
        let original = try read(state)
        for folder in ["/audit", "/audit", "/moved", "/audit"] { try connect(.claudeCode, folder) }
        try disconnect(.claudeCode)
        XCTAssertEqual(try json(state) as NSDictionary, try JSONSerialization.jsonObject(with: Data(original.utf8)) as! NSDictionary)

        let table = "# ContextOS:begin\n[mcp_servers.contextos]\ncommand = \"/custom/wrapper.sh\"\nargs = [\"--work\"]\n"
        try write(config, table + "[mcp_servers.contextos.tools.x]\napproval_mode = \"approve\"\n# ContextOS:end\n")
        try connect(.codex)
        try write(config, try read(config).replacingOccurrences(of: "[mcp_servers.contextos.tools.x]\napproval_mode = \"approve\"\n", with: ""))
        try connect(.codex); try connect(.codex, "/moved"); try connect(.codex)
        try disconnect(.codex)
        XCTAssertEqual(try read(config), table + "# ContextOS:end\n")
    }

    // MARK: - Entries removed outside ContextOS

    func testRemovedEntriesAreWrittenAgainAndDisconnectSkipsThem() throws {
        let removals: [(ManagedAgent, String, String)] = [
            (.claudeCode, state, "{}"), (.claudeCode, settings, "{}"),
            (.claudeCode, settings, #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/user/stop"}]}]}}"#),
            (.codex, hooks, "{}"), (.codex, config, "")
        ]
        for (agent, file, left) in removals {
            try reset()
            try connect(agent)
            let expected = try manager.previewConnect(agent)
            XCTAssertFalse(expected.hasChanges)
            try write(file, left)
            try connect(agent)
            XCTAssertTrue(try read(file).contains("/audit/contextos"), file)
            XCTAssertFalse(try manager.previewConnect(agent).hasChanges)
            try write(file, left)
            try disconnect(agent)
            XCTAssertEqual(try read(file), left)
            XCTAssertFalse(exists(".contextos-backups/owners/\(agent.key).json"))
        }
        // An entry owned key by key, deleted whole: no way out before.
        try reset()
        let user = #"{"mcpServers": {"contextos": {"command": "/custom", "args": ["a"], "env": {"K": "v"}}}}"#
        try write(state, user)
        try connect(.claudeCode)
        try write(state, #"{"mcpServers": {}}"#)
        XCTAssertNoThrow(try manager.previewDisconnect(.claudeCode))
        try connect(.claudeCode)
        XCTAssertEqual(try server()?["command"] as? String, "/audit/contextos-mcp")
        try disconnect(.claudeCode)
        XCTAssertNil(try server())
        // One whose command changed is still refused.
        try connect(.claudeCode)
        try write(state, #"{"mcpServers": {"contextos": {"command": "/other", "args": []}}}"#)
        XCTAssertThrowsError(try manager.previewConnect(.claudeCode)) { XCTAssertEqual($0 as? SettingsSafetyError, .edited(".claude.json")) }
    }

    func testDisconnectDoesNotCreateDeletedFiles() throws {
        try connect(.codex); try connect(.claudeCode)
        try FileManager.default.removeItem(at: url(".codex"))
        try FileManager.default.removeItem(at: url(settings))
        try disconnect(.codex); try disconnect(.claudeCode)
        XCTAssertFalse(exists(".codex"))
        XCTAssertFalse(exists(settings))
    }

    // MARK: - Bytes

    /// Connect then disconnect gives the user's files back byte for byte.
    func testConnectAndDisconnectKeepEveryByte() throws {
        let stop = "\"Stop\": [\n      {\n        \"hooks\": [\n          { \"type\": \"command\", \"timeout\": 5.0, \"command\": \"echo 😀\", \"x\": 0.1, \"n\": -0.0 }\n        ]\n      }\n    ]"
        for text in ["{\n  \"theme\": \"dark\"\n}\n", "{\n  \"hooks\": {\n    \(stop)\n  },\n  \"theme\": \"dark\"\n}\n",
                     "{ \"hooks\": { \"Stop\": [ ], \"SessionStart\": [] } }", "{\"hooks\":{}}", "{}\n",
                     "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"/a\"}]},{\"hooks\":[]}]}}"] {
            for (agent, file) in [(ManagedAgent.claudeCode, settings), (.codex, hooks)] {
                try reset()
                try write(file, text)
                try write(state, "{\n  \"numStartups\": 3\n}\n")
                try connect(agent); try connect(agent, "/moved"); try connect(agent)
                XCTAssertTrue(try read(file).contains("/audit/contextos hook"))
                if text.contains(stop) { XCTAssertTrue(try read(file).contains(stop.dropLast(6)), "the user's hook is as written while connected") }
                try disconnect(agent)
                XCTAssertEqual(try read(file), text, "\(agent)")
                XCTAssertEqual(try read(state), "{\n  \"numStartups\": 3\n}\n")
            }
        }
    }

    /// A record of an earlier release says nothing about what it created:
    /// the emptied `hooks` stays, as before.
    func testRecordsOfEarlierReleasesStillDisconnect() throws {
        try write(settings, "{}\n")
        try connect(.claudeCode)
        let owner = ".contextos-backups/owners/claude.json"
        var record = try json(owner)
        record["mutations"] = (record["mutations"] as! [[String: Any]]).map { $0.filter { $0.key != "created" } }
        try write(owner, String(decoding: JSONSerialization.data(withJSONObject: record, options: .sortedKeys), as: UTF8.self))
        XCTAssertFalse(try manager.previewConnect(.claudeCode).files.contains(settings))
        try disconnect(.claudeCode)
        XCTAssertEqual(try json(settings) as NSDictionary, ["hooks": [String: Any]()])
        XCTAssertEqual(try json(state) as NSDictionary, ["mcpServers": [String: Any]()])
    }

    func testReformattedFilesAreNoChange() throws {
        try connect(.claudeCode)
        for file in [state, settings] {
            try write(file, String(decoding: JSONSerialization.data(withJSONObject: json(file), options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
        }
        XCTAssertFalse(try manager.previewConnect(.claudeCode).hasChanges)
    }

    // MARK: - Restore

    /// Claude Code rewrites .claude.json on every run: restore takes back the
    /// registration alone and keeps what it wrote.
    func testRestoreAfterClaudeCodeRewroteItsStateFile() throws {
        try write(state, #"{"numStartups":3}"#)
        try write(settings, "{\"theme\": \"dark\"}\n")
        try connect(.claudeCode)
        var root = try json(state)
        root["numStartups"] = 4
        try write(state, String(decoding: JSONSerialization.data(withJSONObject: root, options: .prettyPrinted), as: UTF8.self))
        let preview = try manager.previewRestore(.claudeCode)
        XCTAssertTrue(preview.warnings.contains { $0.contains("ContextOS 항목만") })
        try manager.apply(preview)
        XCTAssertEqual(try json(state) as NSDictionary, ["numStartups": 4])
        XCTAssertEqual(try read(settings), "{\"theme\": \"dark\"}\n")
        XCTAssertFalse(try manager.previewRestore(.claudeCode).hasChanges)

        // A registration edited since still stops it.
        try connect(.claudeCode)
        try write(state, #"{"mcpServers":{"contextos":{"command":"/other"}}}"#)
        XCTAssertThrowsError(try manager.previewRestore(.claudeCode)) { XCTAssertEqual($0 as? SettingsSafetyError, .conflict(".claude.json")) }
    }

    /// Codex adds approvals and trusted projects to config.toml by itself:
    /// connect, reconnect and disconnect can all still be taken back, with
    /// those kept. Anything else added since stops it.
    func testRestoreAfterCodexRecordedApprovals() throws {
        let user = "model = \"x\"\n", approval = "\n[hooks.state]\n\n[hooks.state.\"/h/hooks.json:stop:0:0\"]\ntrusted_hash = \"sha256:00\"\n"
        func approve() throws {
            try write(config, try read(config).replacingOccurrences(of: "# ContextOS:end", with: approval + "# ContextOS:end"))
        }
        try write(config, user)
        try connect(.codex)
        let connected = try read(config)
        try approve()
        let preview = try manager.previewRestore(.codex)
        XCTAssertTrue(preview.warnings.contains { $0.contains("Codex가 다시 써서") })
        try manager.apply(preview)
        XCTAssertEqual(try read(config), user + approval)
        XCTAssertFalse(exists(hooks))

        try write(config, user)
        try connect(.codex); try connect(.codex, "/moved")
        try approve()
        try restore(.codex)
        XCTAssertEqual(try read(config), connected.replacingOccurrences(of: "# ContextOS:end", with: approval + "# ContextOS:end"))

        try write(config, connected)
        try disconnect(.codex)
        try write(config, user + approval)
        try restore(.codex)
        XCTAssertEqual(try read(config), user + approval + String(connected.dropFirst(user.count)))

        try reset()
        try write(config, user)
        try connect(.codex)
        for edit in ["# mine\n", "[features]\nx = true\n", "startup_timeout_sec = 3\n"] {
            let edited = connected.replacingOccurrences(of: "# ContextOS:end", with: edit + "# ContextOS:end")
            try write(config, edited)
            XCTAssertThrowsError(try manager.previewRestore(.codex)) { XCTAssertEqual($0 as? SettingsSafetyError, .conflict("config.toml")) }
        }
    }

    /// The backup of a 4 MB file is over the settings files' own limit.
    func testBackupsOfLargeFilesCanBeRestored() throws {
        let large = "{\"history\": \"" + String(repeating: "x", count: 4_100_000) + "\"}\n"
        try write(state, large)
        try connect(.codex); try connect(.claudeCode)
        let sizes = try FileManager.default.contentsOfDirectory(at: url(".contextos-backups/history"), includingPropertiesForKeys: [.fileSizeKey])
            .map { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
        XCTAssertGreaterThan(try XCTUnwrap(sizes.max()), SettingsTransaction.maxFile)
        try restore(.codex)
        XCTAssertFalse(exists(config))
        try restore(.claudeCode)
        XCTAssertEqual(try read(state), large)
    }

    // MARK: - Detection and warnings

    func testDetectorReadsTheHeadersConnectSupports() throws {
        func configured() throws -> Bool? { AgentDetector.detect(home: home).first { $0.name == "Codex" }?.connection.isConfigured }
        for header in ["[mcp_servers.contextos] # mine", "[mcp_servers.\"contextos\"]", "[ mcp_servers . contextos ]"] {
            try write(config, header + "\ncommand = \"/bin/ls\"\n")
            XCTAssertEqual(try configured(), true, header)
            try write(config, header + "\ncommand = '/gone/contextos-mcp'\n")
            XCTAssertEqual(try configured(), false, header)
        }
        try write(config, "text = '''\n[mcp_servers.contextos]\n'''\n")
        XCTAssertEqual(try configured(), false)
        // Not a file connect edits (an escaped key), but registered.
        try write(config, "[projects.\"/a\\\"b\"]\nx = 1\n[mcp_servers.contextos]\ncommand = \"/bin/ls\"\n")
        XCTAssertEqual(try configured(), true)
    }

    func testAnotherSettingsFolderIsSaid() throws {
        var manager = self.manager
        for (agent, variable, folder) in [(ManagedAgent.codex, "CODEX_HOME", ".codex"), (.claudeCode, "CLAUDE_CONFIG_DIR", ".claude")] {
            manager.environment = [variable: "/elsewhere"]
            XCTAssertTrue(try manager.previewConnect(agent).warnings.contains { $0.contains(variable) })
            manager.environment = [variable: url(folder).path + "/"]
            XCTAssertFalse(try manager.previewConnect(agent).warnings.contains { $0.contains(variable) })
        }
    }

    // MARK: - Slim

    private func listing(_ names: [String], content: String = "- x: y") throws -> String {
        let text = String(decoding: try JSONSettingsEditor.encode(content), as: UTF8.self)
        let list = String(decoding: try JSONSettingsEditor.encode(names), as: UTF8.self)
        return #"{"attachment":{"type":"skill_listing","content":"# + text + #","isInitial":true,"names":"# + list + #"},"type":"attachment","timestamp":"2026-12-10T00:00:00.000Z"}"#
    }
    private func call(_ name: String, _ input: String, id: String = "t", stamp: String? = nil) -> String {
        #"{"type":"assistant","# + (stamp.map { #""timestamp":""# + $0 + #"","# } ?? "")
            + #""message":{"content":[{"type":"tool_use","id":""# + id + #"","name":""# + name + #"","input":"# + input + "}]}}"
    }
    private func transcript(_ path: String, _ lines: [String]) throws { try write(".claude/projects/" + path, lines.joined(separator: "\n") + "\n") }
    private func scan() -> SlimUsage { SlimUsageScanner.scan(home: home, days: 30, now: now) }

    /// On (a, b), connect, off, on with fewer entries, with or without a last
    /// off: every entry gone was taken out by an off, so restore works.
    func testRestoreAfterSlimCameBackWithFewerEntries() throws {
        let original = "{\"theme\": \"dark\"}\n"
        for lastOff in [true, false] {
            try reset()
            try write(settings, original)
            try write(state, "{}\n")
            try transcript("-p/s.jsonl", [listing(["alpha", "beta"])])
            try manager.apply(manager.previewSlim(on: true, now: now))
            try connect(.claudeCode)
            try manager.apply(manager.previewSlim(on: false))
            try transcript("-p/t.jsonl", [call("Skill", #"{"skill":"alpha"}"#)])
            try manager.apply(manager.previewSlim(on: true, now: now))
            XCTAssertEqual(try manager.slimState().skills, ["beta"])
            if lastOff { try manager.apply(manager.previewSlim(on: false)) }
            try restore(.claudeCode)
            XCTAssertFalse(try read(settings).contains("contextos"))
            if lastOff {
                XCTAssertEqual(try read(settings), original)
            } else {
                XCTAssertEqual(try manager.slimState().skills, ["beta"])
                try manager.apply(manager.previewSlim(on: false))
                XCTAssertEqual(try read(settings), original)
            }
        }
        // Put back by a later apply and then removed by hand: the user's edit.
        try connect(.claudeCode)
        try manager.apply(manager.previewSlim(on: true, now: now))
        try manager.apply(manager.previewSlim(on: false))
        try manager.apply(manager.previewSlim(on: true, now: now))
        try manager.apply(manager.previewDisconnect(.claudeCode))
        var editor = try JSONSettingsEditor(Data(contentsOf: url(settings)), file: "settings.json")
        try editor.set([Slim.connectorsKey], to: nil)
        try editor.set([Slim.overridesKey], to: nil)
        try editor.data.write(to: url(settings))
        XCTAssertThrowsError(try manager.previewRestore(.claudeCode))
    }

    func testUnreadHistoryLeavesSkillsAndPluginsAlone() throws {
        try transcript("-p/s.jsonl", [listing(["alpha"])])
        try transcript("-q/s.jsonl", [call("Skill", #"{"skill":"alpha"}"#)])
        XCTAssertFalse(scan().unread)
        for path in [".claude/projects/-q/s.jsonl", ".claude/projects/-q"] {
            let mode = try FileManager.default.attributesOfItem(atPath: url(path).path)[.posixPermissions]!
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url(path).path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url(path).path) }
            XCTAssertTrue(scan().unread, path)
            let warnings = try manager.previewSlim(on: true, now: now).warnings
            XCTAssertTrue(warnings.contains { $0.contains("읽지 못한 것이 있어") && $0.contains("스킬은 그대로") }, path)
            XCTAssertTrue(warnings.contains { $0.contains("읽지 못한 것이 있어") && $0.contains("플러그인") }, path)
            XCTAssertFalse(warnings.contains { $0.contains("이름만 남겨요") }, path)
        }
        XCTAssertFalse(scan().unread)
        let long = String(repeating: "y", count: SlimUsageScanner.maxLine + 2 * SlimUsageScanner.chunkSize)
        try transcript("-q/s.jsonl", [call("Skill", #"{"args":""# + long + #"","skill":"alpha"}"#)])
        XCTAssertTrue(scan().unread)
    }

    func testSkillCallsCountWhateverTheirNameAndOrder() throws {
        let long = String(repeating: "a", count: 5_000)
        try transcript("-p/s.jsonl", [
            call("Skill", #"{"skill":"c++-review"}"#), call("Skill", #"{"skill":"my skill"}"#), call("Skill", #"{"skill":"r&d"}"#),
            call("Skill", #"{"skill":"\ud55c\uae00"}"#), call("Skill", #"{"args":""# + long + #"","skill":"late"}"#),
            #"{"type":"user","message":{"content":"<command-name>/typed+one</command-name>"}}"#,
            call("ReadMcpResourceDirTool", #"{"server":"plugin:design:figma","uri":"x://y"}"#)
        ])
        XCTAssertEqual(scan().used, ["c++-review", "my skill", "r&d", "한글", "late", "typed+one"])
        XCTAssertEqual(scan().resourceServers, ["plugin:design:figma"])
    }

    func testConnectorCallsCountOnceAndOnlyInTheWindow() throws {
        let format = ISO8601DateFormatter()
        let recent = format.string(from: now.addingTimeInterval(-86_400)), old = format.string(from: now.addingTimeInterval(-90 * 86_400))
        let name = "mcp__claude_ai_Vercel__list"
        try transcript("-p/a.jsonl", [call(name, "{}", id: "1", stamp: old), call(name, "{}", id: "2", stamp: recent)])
        try transcript("-p/b.jsonl", [call(name, "{}", id: "1", stamp: old), call(name, "{}", id: "2", stamp: recent), call(name, "{}", id: "3")])
        XCTAssertEqual(scan().connectorCalls, ["Vercel": 2])
    }

    func testUserOnlySentenceOnALaterLine() {
        let content = "- one: First line.\n  Never call it\n  yourself: ask.\n- a bullet of its text\n- two: Fine.\n- three (3): x\n- Only a line that the user types starts it.\n- four:\nplain"
        XCTAssertEqual(SlimUsageScanner.userOnly(content, names: ["one", "two", "three", "four"]), ["one", "three"])
    }

    func testPluginsWithSilentPartsStayOn() throws {
        for part in ["monitors/monitors.json", "bin/tool", "settings.json", "themes/t.json"] {
            let name = "p-" + part.prefix(3)
            try write(".claude/plugins/synced/b/\(name)/.claude-plugin/plugin.json", #"{"name":""# + name + #""}"#)
            try write(".claude/plugins/synced/b/\(name)/\(part)", "{}")
        }
        let listed = SyncedPlugins.list(home: home)
        XCTAssertEqual(listed.count, 4)
        XCTAssertTrue(listed.allSatisfy(\.unseenUse))
    }

    /// One name in two Unicode spellings: both of the user's entries stay.
    func testBothSpellingsOfAKeyStay() throws {
        let composed = "가", decomposed = composed.decomposedStringWithCanonicalMapping
        let user = "{\"skillOverrides\": {\"\(composed)\": \"off\", \"\(decomposed)\": \"on\"}}\n"
        try write(settings, user)
        try transcript("-p/s.jsonl", [listing(["alpha"])])
        try manager.apply(manager.previewSlim(on: true, now: now))
        let written = try JSONSettingsEditor(Data(contentsOf: url(settings)), file: "settings.json")
        XCTAssertEqual(try written.value(["skillOverrides", composed]), Data("\"off\"".utf8))
        XCTAssertEqual(try written.value(["skillOverrides", decomposed]), Data("\"on\"".utf8))
        XCTAssertEqual(try written.value(["skillOverrides", "alpha"]), Data("\"name-only\"".utf8))
        try manager.apply(manager.previewSlim(on: false))
        XCTAssertEqual(try read(settings), user)
    }
}
