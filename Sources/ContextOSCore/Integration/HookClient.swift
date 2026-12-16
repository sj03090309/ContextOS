import Foundation

/// Which agent ran `contextos hook`, told from the event JSON alone: both
/// register the same `"<path> hook"` line. Codex's events carry the fields
/// of Claude Code's (`session_id`, `cwd`, `hook_event_name`, `prompt`) and
/// read the same `hookSpecificOutput.additionalContext` answer, so the input
/// needs no conversion; only what Codex adds tells them apart.
public enum HookClient: String, Sendable {
    case claudeCode = "Claude Code"
    case codex = "Codex"

    /// Codex names every turn (`turn_id`) and keeps its transcript in a
    /// `rollout-*.jsonl` file; Claude Code does neither.
    public init(hookInput: [String: Any]) {
        if let turn = hookInput["turn_id"] as? String, !turn.isEmpty {
            self = .codex
        } else if let transcript = hookInput["transcript_path"] as? String,
                  (transcript as NSString).lastPathComponent.hasPrefix("rollout-") {
            self = .codex
        } else {
            self = .claudeCode
        }
    }

    /// Whether this event's model may be left for the MCP server. Only Claude
    /// Code's: a Codex session names its own model, which a Claude Code
    /// session in the same project would otherwise read as its own.
    public var recordsSessionModel: Bool { self == .claudeCode }
}
