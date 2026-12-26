import Foundation
import ContextOSUsage

/// A locally-detected AI coding agent.
public struct DetectedAgent: Sendable, Identifiable, Equatable {
    public var name: String
    public var present: Bool
    /// Installation evidence, such as Claude Code's project count. May be nil.
    public var detail: String?
    /// Whether this installed agent's own configuration explicitly registers
    /// ContextOS. Presence of an app/config directory alone is never enough.
    public var connection: ContextOSConnectionStatus
    /// What this computer can read from the agent's durable local records.
    /// A missing local record is deliberately not displayed as zero tokens.
    public var usage: LocalUsageStatus
    /// Whether the agent's prompt hook runs ContextOS (Claude Code's
    /// settings.json, Codex's hooks.json). Nil where the agent has no such hook.
    public var promptHook: Bool?
    /// Hook events a connection made by an older ContextOS lacks while its
    /// prompt hook is registered: applying the connection again adds them.
    public var missingHookEvents: [String]
    /// Whether the agent's instruction file (`CLAUDE.md`, `AGENTS.md`) still
    /// holds the block an older ContextOS wrote: applying the connection
    /// again removes it.
    public var leftoverInstruction: Bool
    /// Codex only: whether Codex will run the registered ContextOS hooks,
    /// read from the approvals `/hooks` stores in `config.toml`.
    public var hookApproval: CodexHookApproval?
    public var id: String { name }

    public init(name: String, present: Bool, detail: String? = nil,
                connection: ContextOSConnectionStatus = .unsupported,
                usage: LocalUsageStatus = .unavailable, promptHook: Bool? = nil,
                missingHookEvents: [String] = [], leftoverInstruction: Bool = false,
                hookApproval: CodexHookApproval? = nil) {
        self.name = name
        self.present = present
        self.detail = detail
        self.connection = connection
        self.usage = usage
        self.promptHook = promptHook
        self.missingHookEvents = missingHookEvents
        self.leftoverInstruction = leftoverInstruction
        self.hookApproval = hookApproval
    }
}

/// The evidence for an installed agent's ContextOS connection.
public enum ContextOSConnectionStatus: Sendable, Equatable {
    /// The agent's configuration has a `contextos` MCP entry.
    case configured(path: String)
    /// ContextOS supports this agent, but the local configuration has no entry.
    case notConfigured(path: String)
    /// ContextOS has no configuration adapter for this agent.
    case unsupported

    public var summary: String {
        switch self {
        case .configured: return "MCP 설정됨"
        case .notConfigured: return "MCP 미설정"
        case .unsupported: return "ContextOS 연동 미지원"
        }
    }

    public var configPath: String? {
        switch self {
        case .configured(let path), .notConfigured(let path): return path
        case .unsupported: return nil
        }
    }

    public var isConfigured: Bool {
        if case .configured = self { return true }
        return false
    }
}

/// Whether a local, agent-authored token total is available to display.
public enum LocalUsageStatus: Sendable, Equatable {
    /// The token total is reconstructed from this agent's own local transcript.
    /// `issues` names records it could not include, so the total is a floor.
    case reported(tokens: Int, issues: [CollectionIssue] = [])
    /// The agent is supported, but no local token record exists yet.
    case noLocalRecord
    /// Collection is disabled; existing records have not been inspected.
    case paused
    /// This agent does not persist a stable local token total ContextOS can read.
    case unavailable

    public var summary: String {
        switch self {
        case .reported(let tokens, let issues):
            return (["로컬 기록 \(TokenEstimator.korean(tokens)) 토큰"] + issues.map(\.label)).joined(separator: " · ")
        case .noLocalRecord: return "로컬 사용 기록 없음"
        case .paused: return "로그 집계 꺼짐"
        case .unavailable: return "로컬 토큰 기록 미제공"
        }
    }
}

/// Detects installed AI coding agents and verifies ContextOS connection from
/// their local configuration. It never infers a connection from a folder name.
public enum AgentDetector {
    private static func exists(_ relativePath: String, home: URL) -> Bool {
        FileManager.default.fileExists(atPath: home.appendingPathComponent(relativePath).path)
    }

    private static func countEntries(_ relativePath: String, home: URL) -> Int? {
        guard AgentLogCollectionPolicy.isEnabled else { return nil }
        let url = home.appendingPathComponent(relativePath)
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return nil }
        return items.count
    }

    public static func detect(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        usage: AgentUsageSnapshot? = nil
    ) -> [DetectedAgent] {
        var agents: [DetectedAgent] = []

        if exists(".claude", home: home) {
            let projects = countEntries(".claude/projects", home: home)
            let config = home.appendingPathComponent(".claude.json")
            let settings = try? Data(contentsOf: home.appendingPathComponent(".claude/settings.json"))
            let hook = settings.map(ConnectionManager.registersPromptHook(settings:)) ?? false
            agents.append(DetectedAgent(
                name: "Claude Code", present: true,
                detail: projects.map { "프로젝트 \($0)개" },
                connection: mcpStatus(in: config),
                usage: transcriptUsage(agent: "Claude Code", snapshot: usage),
                promptHook: hook,
                missingHookEvents: hook ? settings.map {
                    ConnectionManager.missingHookEvents(settings: $0, registrations: RuntimeContract.claudeHookEvents)
                } ?? [] : [],
                leftoverInstruction: ConnectionManager.hasLeftoverInstruction(.claudeCode, home: home)
            ))
        }

        let checks: [(String, [String], ContextOSConnectionStatus, LocalUsageStatus)] = [
            ("Codex", [".codex"], tomlStatus(in: home.appendingPathComponent(".codex/config.toml")),
             transcriptUsage(agent: "Codex", snapshot: usage)),
            ("Gemini CLI", [".gemini", ".config/gemini"],
             mcpStatus(in: home.appendingPathComponent(".gemini/settings.json")), .unavailable),
            ("Cursor", ["Library/Application Support/Cursor", ".cursor"],
             mcpStatus(in: home.appendingPathComponent(".cursor/mcp.json")), .unavailable),
            ("Windsurf", ["Library/Application Support/Windsurf", ".codeium"],
             mcpStatus(in: home.appendingPathComponent(".codeium/windsurf/mcp_config.json")), .unavailable),
            ("GitHub Copilot", [".config/github-copilot"], .unsupported, .unavailable),
            ("Continue", [".continue"], .unsupported, .unavailable),
            ("Aider", [".aider.conf.yml"], .unsupported, .unavailable),
            ("AgentCat", [".agentcat"], .unsupported, .unavailable)
        ]
        for (name, paths, connection, agentUsage) in checks
        where paths.contains(where: { exists($0, home: home) }) {
            // Codex's hooks.json has Claude Code's hook layout. Registered is
            // not yet running: Codex asks the user to approve it in /hooks,
            // and records the approval in config.toml.
            let hooksFile = home.appendingPathComponent(".codex/hooks.json")
            let hooksData = name == "Codex" ? try? Data(contentsOf: hooksFile) : nil
            let hook: Bool? = name == "Codex" ? hooksData.map(ConnectionManager.registersPromptHook(settings:)) ?? false : nil
            let approval: CodexHookApproval? = hook == true ? hooksData.map {
                CodexHookTrust.approval(hooksData: $0, hooksPath: hooksFile.path,
                                        configText: try? String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8))
            } : nil
            agents.append(DetectedAgent(name: name, present: true, connection: connection, usage: agentUsage,
                                        promptHook: hook,
                                        leftoverInstruction: name == "Codex"
                                            && ConnectionManager.hasLeftoverInstruction(.codex, home: home),
                                        hookApproval: approval))
        }

        return agents.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func transcriptUsage(agent: String, snapshot: AgentUsageSnapshot?) -> LocalUsageStatus {
        guard AgentLogCollectionPolicy.isEnabled else { return .paused }
        guard let snapshot else { return .noLocalRecord }
        guard snapshot.availableAgents.contains(agent) else { return .noLocalRecord }
        let issues = snapshot.issues[agent] ?? []
        return .reported(tokens: snapshot.byAgent[agent, default: 0],
                         issues: CollectionIssue.allCases.filter(issues.contains))
    }

    private static func mcpStatus(in url: URL) -> ContextOSConnectionStatus {
        let path = url.path
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any],
              let entry = servers["contextos"]
        else { return .notConfigured(path: path) }
        let command = (entry as? [String: Any])?["command"] as? String
        return launches(command) ? .configured(path: path) : .notConfigured(path: path)
    }

    /// An entry left behind after ContextOS moved (an older app location, a
    /// deleted build) names a program that no longer exists, and the agent
    /// cannot start it: that is not a working connection. A bare command name
    /// is looked up on the agent's own PATH, which is not known here.
    static func launches(_ command: String?) -> Bool {
        guard let command, command.hasPrefix("/") else { return true }
        return FileManager.default.isExecutableFile(atPath: command)
    }

    private static func tomlStatus(in url: URL) -> ContextOSConnectionStatus {
        let path = url.path
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return .notConfigured(path: path) }
        // Read as connect does: quotes, spaces and comments in the header count.
        if let editor = try? CodexSettingsEditor(Data(content.utf8)), let present = try? editor.hasSection {
            guard present else { return .notConfigured(path: path) }
            let command = (try? editor.value("command")).flatMap(CodexSettingsEditor.string)
            return launches(command) ? .configured(path: path) : .notConfigured(path: path)
        }
        // A file connect would not edit may still hold a plain registration.
        guard let header = content.range(of: #"(?m)^\s*\[mcp_servers\.contextos\]\s*$"#,
                                         options: .regularExpression)
        else { return .notConfigured(path: path) }
        // The table's own keys run until the next table header.
        let body = content[header.upperBound...]
        let section = body.range(of: #"(?m)^\s*\["#, options: .regularExpression).map { body[..<$0.lowerBound] } ?? body
        var command: String?
        if let match = section.range(of: #"(?m)^\s*command\s*=\s*"([^"\n]*)""#, options: .regularExpression) {
            let line = section[match]
            if let open = line.firstIndex(of: "\""), let close = line.lastIndex(of: "\""), open < close {
                command = String(line[line.index(after: open)..<close])
            }
        }
        return launches(command) ? .configured(path: path) : .notConfigured(path: path)
    }
}
