import Foundation

/// One source for CLI/MCP release identity, advertised tool schemas and the
/// compatibility check. Platform readiness is reported separately by doctor.
public enum RuntimeContract {
    public static let schemaVersion = 1
    public static let mcpProtocolVersion = "2025-06-18"
    /// Newest first. This tools-only stdio server behaves identically in each
    /// (no JSON-RPC batches, optional fields only), so a process resumed by hot
    /// reload needs no record of which revision its client negotiated.
    public static let mcpSupportedProtocolVersions = [mcpProtocolVersion, "2024-11-05"]
    public static let cliCommands = ["connect", "disconnect", "restore-settings", "slim", "context", "watch", "hook", "usage", "doctor", "contract"]

    /// One hook event `connect` registers the `"<path> hook"` line under.
    public struct HookRegistration: Sendable, Equatable {
        public let event: String
        /// Tool-name pattern for tool events; nil for the others.
        public let matcher: String?
        var json: [String: Any] { matcher.map { ["event": event, "matcher": $0] } ?? ["event": event] }
    }

    /// Claude Code: the prompt hint, the mascot's stop, the large-Read
    /// outline (2026-12-14) and the definition after a search (2026-12-16).
    public static let claudeHookEvents = [
        HookRegistration(event: "UserPromptSubmit", matcher: nil),
        HookRegistration(event: "Stop", matcher: nil),
        HookRegistration(event: "PreToolUse", matcher: "Read"),
        HookRegistration(event: "PostToolUse", matcher: "Bash|Grep")
    ]
    /// Codex: prompt and stop only. It has no Read tool, and the shape of its
    /// `PostToolUse` `tool_response` for shell commands is not documented.
    public static let codexHookEvents = [
        HookRegistration(event: "UserPromptSubmit", matcher: nil),
        HookRegistration(event: "Stop", matcher: nil)
    ]

    /// Echo a supported request. Otherwise offer the newest revision not newer
    /// than the client's (an older client keeps a revision it can speak), or
    /// the newest one when the client predates them all.
    public static func negotiatedProtocolVersion(requested: String?) -> String {
        guard let requested else { return mcpProtocolVersion }
        if mcpSupportedProtocolVersions.contains(requested) { return requested }
        return mcpSupportedProtocolVersions.first { $0 < requested } ?? mcpProtocolVersion
    }

    public static func jsonData() throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schema_version": schemaVersion,
            "version": ContextOSVersion.current,
            "cli_commands": cliCommands,
            "mcp_protocol_version": mcpProtocolVersion,
            "mcp_protocol_versions": mcpSupportedProtocolVersions,
            "mcp_tools": MCPToolContract.all,
            "hook_events": ["Claude Code": claudeHookEvents.map(\.json), "Codex": codexHookEvents.map(\.json)]
        ], options: [.sortedKeys])
    }
}
