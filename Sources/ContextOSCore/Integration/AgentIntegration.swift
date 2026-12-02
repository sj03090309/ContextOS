import Foundation

/// Wires ContextOS into agents other than Claude Code (`ClaudeIntegration`).
/// Only Codex is supported; it goes through the same previewed, backed-up
/// `ConnectionManager` transaction as the CLI. Only an agent actually detected
/// (its config directory exists) is touched.
public enum AgentIntegration {

    /// What `connect` did for one agent.
    public struct ConnectionResult: Sendable {
        public var agent: String
        /// Config file the MCP server was registered in.
        public var mcpConfigPath: String
        /// Instruction file installed, when the agent supports one globally.
        public var instructionPath: String?
    }

    /// Connect every detected agent (best-effort; an agent whose config can't
    /// be written is skipped rather than failing the rest).
    public static func connectAll(
        mcpBinaryPath: String,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [ConnectionResult] {
        var results: [ConnectionResult] = []
        if let r = try? connectCodex(home: home, mcpBinaryPath: mcpBinaryPath) { results.append(r) }
        return results
    }

    /// Connect one agent, by the name `AgentDetector` reports for it. Nil when
    /// it isn't installed here or ContextOS has no adapter for it. Claude Code is
    /// `ClaudeIntegration.connect`.
    public static func connect(
        agent: String,
        mcpBinaryPath: String,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> ConnectionResult? {
        switch agent {
        case "Codex": return try connectCodex(home: home, mcpBinaryPath: mcpBinaryPath)
        default: return nil
        }
    }

    // MARK: - Per-agent wiring

    /// Codex CLI: `~/.codex/config.toml` ([mcp_servers.contextos]) + `~/.codex/AGENTS.md`.
    static func connectCodex(home: URL, mcpBinaryPath: String) throws -> ConnectionResult? {
        let dir = home.appendingPathComponent(".codex")
        guard FileManager.default.fileExists(atPath: dir.path) else { return nil }

        let manager = ConnectionManager(home: home, mcpBinaryPath: mcpBinaryPath,
                                        cliBinaryPath: (mcpBinaryPath as NSString).deletingLastPathComponent + "/contextos")
        try manager.apply(manager.previewConnect(.codex))
        return ConnectionResult(agent: "Codex", mcpConfigPath: dir.appendingPathComponent("config.toml").path,
                                instructionPath: dir.appendingPathComponent("AGENTS.md").path)
    }

    // MARK: - Config writers

    /// Merge `mcpServers.contextos` into a JSON config, preserving everything
    /// else in the file. Creates the file (and parents) when absent.
    static func mergeMCPJSON(at url: URL, mcpBinaryPath: String) throws {
        let transaction = SettingsTransaction(home: url.deletingLastPathComponent())
        var snapshot = SettingsSnapshot(transaction: transaction)
        let name = url.lastPathComponent
        var editor = try JSONSettingsEditor(snapshot.read(name), file: name)
        let path = ["mcpServers", "contextos"]
        if try editor.value(path) == nil { try editor.set(path, to: JSONSettingsEditor.encode([String: String]())) }
        try editor.set(path + ["command"], to: JSONSettingsEditor.encode(mcpBinaryPath))
        try editor.set(path + ["args"], to: JSONSettingsEditor.encode([String]()))
        try transaction.apply([snapshot.change(name, after: editor.data)], agent: "MCP", action: "connect")
    }

    static let tomlBeginMarker = "# ContextOS:begin"
    static let tomlEndMarker = "# ContextOS:end"

    /// Insert (or replace) the `[mcp_servers.contextos]` block in a TOML config,
    /// bounded by comment markers so re-runs update in place.
    static func upsertTOMLBlock(at url: URL, mcpBinaryPath: String) throws {
        let transaction = SettingsTransaction(home: url.deletingLastPathComponent())
        var snapshot = SettingsSnapshot(transaction: transaction)
        let name = url.lastPathComponent
        var editor = try CodexSettingsEditor(snapshot.read(name))
        if try editor.hasSection {
            try editor.set("command", to: String(data: JSONSettingsEditor.encode(mcpBinaryPath), encoding: .utf8)!)
            try editor.set("args", to: "[]")
        } else { try editor.addSection(command: mcpBinaryPath) }
        try transaction.apply([snapshot.change(name, after: editor.data)], agent: "Codex", action: "connect")
    }
}
