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
    public static let cliCommands = ["connect", "disconnect", "restore-settings", "context", "watch", "hook", "usage", "doctor", "contract"]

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
            "mcp_tools": MCPToolContract.all
        ], options: [.sortedKeys])
    }
}
