import XCTest
import Foundation
@testable import ContextOSCore

/// Codex hooks: the same `"<path> hook"` entry Claude Code gets, written to
/// `~/.codex/hooks.json` for `UserPromptSubmit` and `Stop` only.
final class CodexHookConnectionTests: XCTestCase {
    private var home: URL!
    private func manager(_ cli: String = "/audit/contextos") -> ConnectionManager {
        ConnectionManager(home: home, mcpBinaryPath: "/audit/contextos-mcp", cliBinaryPath: cli)
    }
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-codex-hook-" + UUID().uuidString)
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
    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: home.appendingPathComponent(path).path) }
    private func hooks() throws -> [String: Any] {
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent(".codex/hooks.json"))) as! [String: Any]
        return root["hooks"] as? [String: Any] ?? [:]
    }
    private func commands(_ event: String) throws -> [[String]] {
        ((try hooks()[event] as? [[String: Any]]) ?? []).map { group in
            ((group["hooks"] as? [[String: Any]]) ?? []).compactMap { $0["command"] as? String }
        }
    }

    /// The user's own hooks.json as Codex users have it: other tools' hooks
    /// on the same events, with timeouts and matchers.
    private let userHooks = #"""
    {
      "hooks": {
        "SessionStart": [{"matcher": "", "hooks": [{"type": "command", "timeout": 5, "command": "/audit/agentcat claude-hook --event SessionStart"}]}],
        "UserPromptSubmit": [{"hooks": [{"type": "command", "timeout": 5, "command": "/audit/agentcat claude-hook --event UserPromptSubmit"}]}],
        "PostToolUse": [{"matcher": "mcp__Other__.*", "hooks": [{"type": "command", "timeout": 5, "command": "cat > /dev/null; exit 0"}]}],
        "Stop": [{"hooks": [{"type": "command", "timeout": 5, "command": "/audit/agentcat claude-hook --event Stop"}]}]
      }
    }
    """#

    func testConnectAddsPromptAndStopHooksAfterTheUsersAndDisconnectRemovesOnlyOurs() throws {
        try write(".codex/config.toml", "model = \"fixture\"\n")
        try write(".codex/hooks.json", userHooks)
        let original = try JSONSerialization.jsonObject(with: Data(userHooks.utf8)) as! NSDictionary

        let preview = try manager().previewConnect(.codex)
        XCTAssertTrue(preview.files.contains(".codex/hooks.json"))
        XCTAssertTrue(preview.warnings.contains { $0.contains("/hooks") }, "the preview says approval is needed")
        XCTAssertEqual(try read(".codex/hooks.json"), userHooks, "a preview writes nothing")
        try manager().apply(preview)

        XCTAssertEqual(try commands("UserPromptSubmit"),
                       [["/audit/agentcat claude-hook --event UserPromptSubmit"], ["/audit/contextos hook"]])
        XCTAssertEqual(try commands("Stop"), [["/audit/agentcat claude-hook --event Stop"], ["/audit/contextos hook"]])
        XCTAssertNil(try hooks()["PreToolUse"], "Codex has no Read tool")
        let ours = try XCTUnwrap(((try hooks()["Stop"] as? [[String: Any]])?.last?["hooks"] as? [[String: Any]])?.first)
        XCTAssertEqual(ours as NSDictionary, ["type": "command", "command": "/audit/contextos hook", "timeout": 20])
        XCTAssertTrue(try read(".codex/config.toml").contains("[mcp_servers.contextos]"))

        let again = try manager().previewConnect(.codex)
        XCTAssertFalse(again.hasChanges)
        XCTAssertFalse(again.warnings.contains { $0.contains("/hooks") })

        try manager().apply(manager().previewDisconnect(.codex))
        let after = try JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent(".codex/hooks.json"))) as! NSDictionary
        XCTAssertEqual(after, original)
        XCTAssertFalse(try read(".codex/hooks.json").contains("contextos"))
        XCTAssertFalse(try manager().previewDisconnect(.codex).hasChanges)

        try manager().apply(manager().previewRestore(.codex))
        XCTAssertEqual(try commands("Stop").last, ["/audit/contextos hook"])
    }

    func testMissingHooksFileIsCreatedAndEmptiedOnDisconnect() throws {
        let preview = try manager().previewConnect(.codex)
        XCTAssertFalse(exists(".codex/hooks.json"))
        try manager().apply(preview)
        XCTAssertEqual(try commands("UserPromptSubmit"), [["/audit/contextos hook"]])
        XCTAssertEqual(try commands("Stop"), [["/audit/contextos hook"]])
        try manager().apply(manager().previewDisconnect(.codex))
        XCTAssertTrue(try hooks().isEmpty)
        XCTAssertFalse(try read(".codex/hooks.json").contains("contextos"))
    }

    /// Codex keeps each hook's approval under its position. A new binary path
    /// replaces our entry where it stands, so a hook the user added after it
    /// keeps its place.
    func testReconnectKeepsOurEntryInPlace() throws {
        try manager().apply(manager().previewConnect(.codex))
        var editor = try JSONSettingsEditor(Data(try read(".codex/hooks.json").utf8), file: "hooks.json")
        let groups = try JSONSerialization.jsonObject(with: XCTUnwrap(editor.value(["hooks", "UserPromptSubmit"]))) as! [[String: Any]]
        let later: [[String: Any]] = [["hooks": [["type": "command", "command": "/audit/later"]]]]
        try editor.set(["hooks", "UserPromptSubmit"], to: JSONSettingsEditor.encode(groups + later))
        try write(".codex/hooks.json", String(data: editor.data, encoding: .utf8)!)

        try manager("/moved/contextos").apply(manager("/moved/contextos").previewConnect(.codex))
        XCTAssertEqual(try commands("UserPromptSubmit"), [["/moved/contextos hook"], ["/audit/later"]])
        XCTAssertEqual(try commands("Stop"), [["/moved/contextos hook"]])
        try manager("/moved/contextos").apply(manager("/moved/contextos").previewDisconnect(.codex))
        XCTAssertEqual(try commands("UserPromptSubmit"), [["/audit/later"]])
        XCTAssertNil(try hooks()["Stop"])
    }

    /// A connection made before hooks were registered for Codex recorded only
    /// config.toml and the AGENTS.md block. Reconnecting adds the hooks and
    /// owns them, and removes the block, which is no longer written.
    func testEarlierCodexConnectionGainsHooksOnReconnect() throws {
        try write(".codex/AGENTS.md", "# my Codex rules\n")
        try RetiredInstruction.connect(.codex, with: manager(), block: RetiredInstruction.block616)
        XCTAssertTrue(try read(".codex/AGENTS.md").contains("ContextOS:begin"))
        let receiptURL = home.appendingPathComponent(".contextos-backups/owners/codex.json")
        var receipt = try JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as! [String: Any]
        receipt["mutations"] = (receipt["mutations"] as! [[String: Any]]).filter { $0["kind"] as? String != "hook" }
        try JSONSerialization.data(withJSONObject: receipt).write(to: receiptURL)
        try FileManager.default.removeItem(at: home.appendingPathComponent(".codex/hooks.json"))

        let reconnect = try manager().previewConnect(.codex)
        XCTAssertEqual(reconnect.files.filter { $0.hasPrefix(".codex/") }, [".codex/hooks.json", ".codex/AGENTS.md"])
        XCTAssertTrue(reconnect.warnings.contains { $0.contains("AGENTS.md") && $0.contains("지워요") })
        try manager().apply(reconnect)
        XCTAssertEqual(try commands("UserPromptSubmit"), [["/audit/contextos hook"]])
        XCTAssertEqual(try read(".codex/AGENTS.md"), "# my Codex rules\n")
        XCTAssertFalse(try manager().previewConnect(.codex).hasChanges)
        try manager().apply(manager().previewDisconnect(.codex))
        XCTAssertTrue(try hooks().isEmpty)
        XCTAssertEqual(try read(".codex/AGENTS.md"), "# my Codex rules\n")
    }

    func testEditedOrForeignHookFilesFailClosed() throws {
        try write(".codex/hooks.json", "{\"hooks\": {\"Stop\": {}}}")
        XCTAssertThrowsError(try manager().previewConnect(.codex))
        try write(".codex/hooks.json", "{\"hooks\": ")
        XCTAssertThrowsError(try manager().previewConnect(.codex))
        XCTAssertFalse(exists(".codex/config.toml"))

        try write(".codex/hooks.json", "{}")
        try manager().apply(manager().previewConnect(.codex))
        // The user gave our entry a key of their own: neither reconnect nor
        // disconnect rewrites it.
        try write(".codex/hooks.json", try read(".codex/hooks.json")
            .replacingOccurrences(of: "\"timeout\":20", with: "\"timeout\":20,\"statusMessage\":\"mine\""))
        XCTAssertTrue(try read(".codex/hooks.json").contains("statusMessage"))
        let edited = try read(".codex/hooks.json")
        XCTAssertThrowsError(try manager().previewDisconnect(.codex))
        XCTAssertEqual(try read(".codex/hooks.json"), edited)
    }

    func testPreviewWarnsWhenHooksAreOffOrAlsoInConfig() throws {
        try write(".codex/config.toml", "[features]\nhooks = false # off\n")
        XCTAssertTrue(try manager().previewConnect(.codex).warnings.contains { $0.contains("hooks = false") })
        try write(".codex/config.toml", "features.codex_hooks = false\n")
        XCTAssertTrue(try manager().previewConnect(.codex).warnings.contains { $0.contains("hooks = false") })
        try write(".codex/config.toml", "[features]\nhooks = true\n[hooks.state.\"/x/hooks.json:stop:0:0\"]\ntrusted_hash = \"sha256:0\"\n")
        let quiet = try manager().previewConnect(.codex).warnings
        XCTAssertFalse(quiet.contains { $0.contains("hooks = false") || $0.contains("[hooks]") })
        try write(".codex/config.toml", "[[hooks.Stop]]\n[[hooks.Stop.hooks]]\ntype = \"command\"\ncommand = \"/audit/x\"\n")
        XCTAssertTrue(try manager().previewConnect(.codex).warnings.contains { $0.contains("[hooks]") })
    }

    func testDetectorReportsCodexPromptHook() throws {
        let binary = home.appendingPathComponent("bin/contextos")
        try write("bin/contextos", "#!/bin/sh\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try write(".codex/config.toml", "")
        func codex() -> DetectedAgent? { AgentDetector.detect(home: home).first { $0.name == "Codex" } }
        XCTAssertEqual(codex()?.promptHook, false)
        try manager(binary.path).apply(manager(binary.path).previewConnect(.codex))
        XCTAssertEqual(codex()?.promptHook, true)
    }

    /// Codex's event JSON, as Codex 0.172 sent it to a hook (paths shortened).
    func testHookClientIsToldFromTheEventJSON() throws {
        let codex: [String: Any] = [
            "session_id": "01a27e62-bc05-7252-a42e-b6973f991158", "turn_id": "01a27e62-bcf3-7cf3-abc0-81be64a29089",
            "transcript_path": "/h/.codex/sessions/2026/12/16/rollout-2026-12-16T19-25-29-01a27e62.jsonl",
            "cwd": "/p", "hook_event_name": "UserPromptSubmit", "model": "gpt-6.2-sol",
            "permission_mode": "bypassPermissions", "prompt": "hello"]
        XCTAssertEqual(HookClient(hookInput: codex), .codex)
        XCTAssertFalse(HookClient(hookInput: codex).recordsSessionModel)
        var stop = codex
        stop["turn_id"] = nil
        stop["hook_event_name"] = "Stop"
        XCTAssertEqual(HookClient(hookInput: stop), .codex, "the transcript name alone also tells")
        let claude: [String: Any] = [
            "session_id": "c37e26ed", "transcript_path": "/h/.claude/projects/-p/c37e26ed.jsonl",
            "cwd": "/p", "hook_event_name": "Stop", "model": "claude-opus-5-5"]
        XCTAssertEqual(HookClient(hookInput: claude), .claudeCode)
        XCTAssertTrue(HookClient(hookInput: claude).recordsSessionModel)
        XCTAssertEqual(HookClient(hookInput: ["hook_event_name": "UserPromptSubmit", "turn_id": ""]), .claudeCode)
    }
}
