import Foundation

/// Wires ContextOS into Claude Code: the MCP server and the hooks that run
/// `<contextos> hook`. Earlier releases also wrote a marked instruction block
/// into Claude Code's memory file (`~/.claude/CLAUDE.md`); nothing writes one
/// now (`ConnectionManager.retiredInstructionDigests` says why), and what is
/// left here only removes it.
public enum ClaudeIntegration {

    static let beginMarker = "<!-- ContextOS:begin -->"
    static let endMarker = "<!-- ContextOS:end -->"

    public static func globalMemoryURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/CLAUDE.md")
    }

    public static func settingsURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json")
    }

    /// Install (idempotently) the ContextOS hooks that run `<contextos> hook`:
    /// `UserPromptSubmit` (inject context + start the mascot eating), `Stop`
    /// (stop the mascot) and the tool events in `RuntimeContract.claudeHookEvents`. Existing settings and other hooks are preserved;
    /// re-running replaces ContextOS's own entries rather than duplicating them.
    @discardableResult
    public static func installPromptHook(at url: URL, contextosBinaryPath: String) throws -> Bool {
        let transaction = SettingsTransaction(home: url.deletingLastPathComponent())
        var snapshot = SettingsSnapshot(transaction: transaction)
        let name = url.lastPathComponent
        var editor = try JSONSettingsEditor(snapshot.read(name), file: name)
        let hook = try ConnectionManager.hookEntry(binary: contextosBinaryPath)
        let hadPrior = editor.data.range(of: Data("contextos".utf8)) != nil
        for registration in RuntimeContract.claudeHookEvents {
            try ConnectionManager.updateHooks(&editor, event: registration.event, insert: hook, expected: nil,
                                              matcher: registration.matcher)
        }
        try transaction.apply([snapshot.change(name, after: editor.data)], agent: "Claude Code", action: "connect")
        return hadPrior
    }

    public static func projectMemoryURL(projectRoot: URL) -> URL {
        projectRoot.appendingPathComponent("CLAUDE.md")
    }

    /// Remove the ContextOS block from `url` (leaving other content intact).
    public static func removeInstruction(at url: URL) throws {
        let transaction = SettingsTransaction(home: url.deletingLastPathComponent())
        var snapshot = SettingsSnapshot(transaction: transaction)
        let name = url.lastPathComponent
        guard let original = try snapshot.read(name) else { return }
        guard let content = ConnectionManager.instructionText(original) else { throw SettingsSafetyError.invalid(name) }
        let changed = try ConnectionManager.removingInstruction(content)
        try transaction.apply([snapshot.change(name, after: Data(changed.utf8))], agent: "Instructions", action: "disconnect")
    }

    /// The command to register the MCP server for **all** projects (user scope).
    public static func mcpAddCommand(mcpBinaryPath: String) -> String {
        "claude mcp add --scope user contextos -- \"\(mcpBinaryPath)\""
    }

    /// Apply the same backed-up settings transaction as the explicit CLI apply.
    /// UI clients use ConnectionManager previews to expose errors and cancellation.
    public static func connect(mcpBinaryPath: String, cliBinaryPath: String) -> Bool {
        let manager = ConnectionManager(mcpBinaryPath: mcpBinaryPath, cliBinaryPath: cliBinaryPath)
        do { try manager.apply(manager.previewConnect(.claudeCode)); return true }
        catch { return false }
    }

    /// Write a project-local `.mcp.json` pointing at the MCP server.
    public static func writeProjectMCPConfig(projectRoot: URL, mcpBinaryPath: String) throws {
        try AgentIntegration.mergeMCPJSON(at: projectRoot.appendingPathComponent(".mcp.json"), mcpBinaryPath: mcpBinaryPath)
    }
}
