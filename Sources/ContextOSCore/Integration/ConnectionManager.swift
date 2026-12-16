import Foundation

public enum ManagedAgent: String, Codable, CaseIterable, Sendable {
    case claudeCode = "Claude Code"
    case codex = "Codex"
    var key: String { self == .codex ? "codex" : "claude" }
    var files: [String] {
        self == .codex ? [".codex/config.toml", ".codex/hooks.json", ".codex/AGENTS.md"]
            : [".claude.json", ".claude/settings.json", ".claude/CLAUDE.md"]
    }
}

public struct ConnectionPreview: Identifiable, Sendable {
    public let id: UUID
    public let agent: ManagedAgent
    public let action: String
    public let files: [String]
    public let warnings: [String]
    public var hasChanges: Bool { changes.contains { $0.before != $0.after } }
    let home: URL
    let changes: [SettingsChange]
}

private struct OwnedMutation: Codable, Sendable {
    enum Kind: String, Codable { case json, hook, instruction, tomlValue, tomlSection }
    var kind: Kind
    var file: String
    var path: [String] = []
    var before: Data?
    var after: Data?
}

private struct ConnectionReceipt: Codable {
    var version = 1
    var agent: ManagedAgent
    var mutations: [OwnedMutation]
}

/// All preparation is read-only. Applying a preview is the only mutation point;
/// no external CLI is invoked, so every changed file belongs to the transaction.
public struct ConnectionManager: Sendable {
    public let home: URL
    public let mcpBinaryPath: String
    public let cliBinaryPath: String
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                mcpBinaryPath: String, cliBinaryPath: String) {
        self.home = home.standardizedFileURL
        self.mcpBinaryPath = mcpBinaryPath
        self.cliBinaryPath = cliBinaryPath
    }
    private var transaction: SettingsTransaction { SettingsTransaction(home: home) }
    private func receiptPath(_ agent: ManagedAgent) -> String { ".contextos-backups/owners/\(agent.key).json" }

    public func previewConnect(_ agent: ManagedAgent) throws -> ConnectionPreview {
        var snapshot = SettingsSnapshot(transaction: transaction)
        var changes: [SettingsChange] = [], mutations: [OwnedMutation] = [], warnings: [String] = []
        let prior = try receipt(agent, snapshot: &snapshot)
        if let prior {
            // Fail before changing any file when an owned entry was edited.
            for mutation in prior.mutations { try verify(mutation, snapshot: &snapshot) }
        }
        if agent == .codex {
            let file = agent.files[0]
            var editor = try CodexSettingsEditor(snapshot.read(file))
            if try !editor.hasSection {
                try editor.addSection(command: mcpBinaryPath)
                mutations.append(OwnedMutation(kind: .tomlSection, file: file,
                                               after: Data(try editor.ownedSection()!.utf8)))
            } else if let marked = try editor.ownedSection(), try !editor.hasChildSections,
                      Self.onlyManagedTOMLKeys(marked) {
                try editor.set("command", to: String(data: JSONSettingsEditor.encode(mcpBinaryPath), encoding: .utf8)!)
                try editor.set("args", to: "[]")
                mutations.append(OwnedMutation(kind: .tomlSection, file: file,
                                               after: Data(try editor.ownedSection()!.utf8)))
            } else {
                warnings.append("기존 Codex 항목의 다른 키와 주석을 보존합니다. 해제하면 원래 command·args를 복원합니다.")
                for (key, value) in [("command", String(data: try JSONSettingsEditor.encode(mcpBinaryPath), encoding: .utf8)!), ("args", "[]")] {
                    let before = try editor.value(key).map { Data($0.utf8) }
                    try editor.set(key, to: value)
                    mutations.append(OwnedMutation(kind: .tomlValue, file: file, path: [key], before: before, after: Data(value.utf8)))
                }
            }
            changes.append(try snapshot.change(file, after: editor.data))
            if editor.hooksDisabled {
                warnings.append("Codex 설정(config.toml의 [features])에서 훅이 꺼져 있어요(hooks = false). ContextOS는 이 값을 바꾸지 않으니, 요청마다 붙는 안내를 받으려면 직접 켜 주세요.")
            }
            if editor.hasInlineHookEvents {
                warnings.append("Codex 설정(config.toml)에도 [hooks] 항목이 있어요. Codex는 hooks.json과 함께 읽지만, 한쪽만 쓰라는 경고를 띄울 수 있어요.")
            }
            // Codex reads the same hook JSON layout as Claude Code's settings.
            // No Read tool there, so no PreToolUse outline entry.
            let hooksFile = agent.files[1]
            var hooks = try JSONSettingsEditor(snapshot.read(hooksFile), file: "hooks.json")
            let hook = try Self.hookEntry(binary: cliBinaryPath)
            for registration in RuntimeContract.codexHookEvents {
                // In place: Codex keeps each hook's approval under its position.
                try Self.updateHooks(&hooks, event: registration.event, insert: hook, expected: nil,
                                     matcher: registration.matcher, file: "hooks.json", inPlace: true)
                mutations.append(OwnedMutation(kind: .hook, file: hooksFile, path: ["hooks", registration.event], after: hook))
            }
            let hooksChange = try snapshot.change(hooksFile, after: hooks.data)
            if hooksChange.before != hooksChange.after {
                warnings.append("Codex는 새 훅을 승인해야 실행해요. 적용한 뒤 Codex에서 /hooks를 열어 ContextOS 훅 두 개(요청 시작·응답 끝)를 승인해 주세요. 승인 전에는 ContextOS 도구만 쓸 수 있어요.")
            }
            changes.append(hooksChange)
        } else {
            let file = agent.files[0]
            var editor = try JSONSettingsEditor(snapshot.read(file), file: ".claude.json")
            let entryPath = ["mcpServers", "contextos"]
            let existing = try editor.value(entryPath)
            if existing == nil || Self.isLegacyMCP(existing) {
                try editor.set(entryPath, to: JSONSettingsEditor.encode(["command": mcpBinaryPath, "args": [String]()]))
                mutations.append(OwnedMutation(kind: .json, file: file, path: entryPath, after: try editor.value(entryPath)))
            } else {
                guard let existing,
                      (try? JSONSerialization.jsonObject(with: existing)) is [String: Any] else { throw SettingsSafetyError.invalid(".claude.json") }
                warnings.append("기존 MCP 항목의 사용자 키를 보존합니다. 해제하면 원래 command·args를 복원합니다.")
                for (key, value) in [("command", try JSONSettingsEditor.encode(mcpBinaryPath)), ("args", try JSONSettingsEditor.encode([String]()))] {
                    let path = entryPath + [key]
                    let before = try editor.value(path)
                    try editor.set(path, to: value)
                    mutations.append(OwnedMutation(kind: .json, file: file, path: path, before: before, after: value))
                }
            }
            changes.append(try snapshot.change(file, after: editor.data))
            let settingsFile = agent.files[1]
            var settings = try JSONSettingsEditor(snapshot.read(settingsFile), file: "settings.json")
            let hook = try Self.hookEntry(binary: cliBinaryPath)
            // PreToolUse (Read) is silent unless the outline is turned on in
            // the app; PostToolUse (Bash|Grep) adds a definition after a search.
            for registration in RuntimeContract.claudeHookEvents {
                try Self.updateHooks(&settings, event: registration.event, insert: hook, expected: nil, matcher: registration.matcher)
                mutations.append(OwnedMutation(kind: .hook, file: settingsFile, path: ["hooks", registration.event], after: hook))
            }
            changes.append(try snapshot.change(settingsFile, after: settings.data))
        }
        let instructionFile = agent.files.last!
        let original = try SettingsTransaction.text(snapshot.read(instructionFile), file: (instructionFile as NSString).lastPathComponent)
        let block = "<!-- ContextOS:begin -->\n" + ClaudeIntegration.instructionBody() + "\n<!-- ContextOS:end -->"
        let instruction = try Self.settingInstruction(original, to: block)
        mutations.append(OwnedMutation(kind: .instruction, file: instructionFile, after: Data(block.utf8)))
        changes.append(try snapshot.change(instructionFile, after: Data(instruction.utf8)))
        if let prior {
            for index in mutations.indices {
                if let old = prior.mutations.first(where: { $0.kind == mutations[index].kind && $0.file == mutations[index].file && $0.path == mutations[index].path }) {
                    mutations[index].before = old.before
                }
            }
        }
        let owner = ConnectionReceipt(agent: agent, mutations: mutations)
        changes.append(try snapshot.change(receiptPath(agent), after: Self.encodeReceipt(owner)))
        return preview(agent, action: "connect", changes: changes, warnings: warnings)
    }

    public func previewDisconnect(_ agent: ManagedAgent) throws -> ConnectionPreview {
        var snapshot = SettingsSnapshot(transaction: transaction)
        guard let owner = try receipt(agent, snapshot: &snapshot) else {
            let data = try snapshot.read(agent.files[0])
            if data != nil, (agent == .codex ? try CodexSettingsEditor(data).hasSection : try JSONSettingsEditor(data, file: ".claude.json").value(["mcpServers", "contextos"]) != nil) {
                return preview(agent, action: "disconnect", changes: [], warnings: ["관리 기록이 없는 기존 등록은 보존합니다. 연결 설정을 먼저 확인하면 ContextOS 변경만 안전하게 관리할 수 있습니다."])
            }
            return preview(agent, action: "disconnect", changes: [])
        }
        var edited: [String: Data] = [:]
        for mutation in owner.mutations {
            var data = try edited[mutation.file] ?? snapshot.read(mutation.file)
            switch mutation.kind {
            case .json:
                var editor = try JSONSettingsEditor(data, file: (mutation.file as NSString).lastPathComponent)
                let current = try editor.value(mutation.path)
                if !JSONSettingsEditor.equal(current, mutation.before) {
                    guard JSONSettingsEditor.equal(current, mutation.after) else { throw SettingsSafetyError.conflict((mutation.file as NSString).lastPathComponent) }
                    try editor.set(mutation.path, to: mutation.before)
                }
                data = editor.data
            case .hook:
                let name = (mutation.file as NSString).lastPathComponent
                var editor = try JSONSettingsEditor(data, file: name)
                try Self.updateHooks(&editor, event: mutation.path.last!, insert: nil, expected: mutation.after, file: name)
                data = editor.data
            case .instruction:
                let text = try SettingsTransaction.text(data, file: (mutation.file as NSString).lastPathComponent)
                let current = try Self.instructionRange(text).map { String(text[$0]) }
                guard current == nil || current == mutation.after.flatMap({ String(data: $0, encoding: .utf8) }) else {
                    throw SettingsSafetyError.conflict((mutation.file as NSString).lastPathComponent)
                }
                data = Data(try Self.settingInstruction(text, to: nil).utf8)
            case .tomlValue:
                var editor = try CodexSettingsEditor(data)
                let current = try editor.value(mutation.path[0]).map { Data($0.utf8) }
                if current != mutation.before {
                    guard current == mutation.after else { throw SettingsSafetyError.conflict("config.toml") }
                    try editor.set(mutation.path[0], to: mutation.before.flatMap { String(data: $0, encoding: .utf8) })
                }
                data = editor.data
            case .tomlSection:
                var editor = try CodexSettingsEditor(data)
                if try editor.hasSection {
                    try editor.removeOwnedSection(expected: String(data: mutation.after!, encoding: .utf8)!)
                }
                data = editor.data
            }
            edited[mutation.file] = data
        }
        var changes = try edited.sorted(by: { $0.key < $1.key }).map { try snapshot.change($0.key, after: $0.value) }
        changes.append(try snapshot.change(receiptPath(agent), after: nil))
        return preview(agent, action: "disconnect", changes: changes)
    }

    public func previewRestore(_ agent: ManagedAgent) throws -> ConnectionPreview {
        let allowed = Set(agent.files + [receiptPath(agent)])
        let backup = try transaction.latestBackup(agent: agent.rawValue, allowedPaths: allowed)
        var changes: [SettingsChange] = []
        for old in backup.changes {
            guard allowed.contains(old.relativePath) else { throw SettingsSafetyError.invalid("백업") }
            let current = try transaction.read(old.relativePath)
            if current == old.before { continue }
            guard current == old.after else { throw SettingsSafetyError.conflict((old.relativePath as NSString).lastPathComponent) }
            changes.append(SettingsChange(relativePath: old.relativePath, before: current, after: old.before, permissions: old.permissions))
        }
        return preview(agent, action: "restore", changes: changes,
                       warnings: [backup.committed
                           ? "최근 연결·해제 직전의 설정을 복구합니다. 이후 사용자 변경이 있으면 덮어쓰지 않고 중단합니다."
                           : "중단된 설정 변경의 백업을 복구합니다. 일부만 적용된 파일도 원래 상태로 복원하며, 이후 사용자 변경이 있으면 덮어쓰지 않고 중단합니다."])
    }

    @discardableResult
    public func apply(_ preview: ConnectionPreview) throws -> URL? {
        guard preview.home == home else { throw SettingsSafetyError.invalid("미리보기") }
        return try transaction.apply(preview.changes, agent: preview.agent.rawValue, action: preview.action)
    }

    private func preview(_ agent: ManagedAgent, action: String, changes: [SettingsChange], warnings: [String] = []) -> ConnectionPreview {
        ConnectionPreview(id: UUID(), agent: agent, action: action,
                          files: changes.filter { $0.before != $0.after && !$0.relativePath.hasPrefix(".contextos-backups/") }.map(\.relativePath),
                          warnings: warnings, home: home, changes: changes)
    }

    private static func encodeReceipt(_ owner: ConnectionReceipt) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(owner)
    }

    private func receipt(_ agent: ManagedAgent, snapshot: inout SettingsSnapshot) throws -> ConnectionReceipt? {
        guard let data = try snapshot.read(receiptPath(agent)) else { return nil }
        guard let owner = try? JSONDecoder().decode(ConnectionReceipt.self, from: data), owner.version == 1, owner.agent == agent,
              !owner.mutations.isEmpty,
              owner.mutations.allSatisfy({ mutation in
                  guard let after = mutation.after else { return false }
                  switch mutation.kind {
                  case .json:
                      return agent == .claudeCode && mutation.file == ".claude.json"
                          && [["mcpServers", "contextos"], ["mcpServers", "contextos", "command"], ["mcpServers", "contextos", "args"]].contains(mutation.path)
                          && (try? JSONSerialization.jsonObject(with: after, options: .fragmentsAllowed)) != nil
                  case .hook:
                      let events = (agent == .codex ? RuntimeContract.codexHookEvents : RuntimeContract.claudeHookEvents).map(\.event)
                      return mutation.file == agent.files[1]
                          && events.map({ ["hooks", $0] }).contains(mutation.path)
                          && (try? JSONSerialization.jsonObject(with: after)) is [String: Any]
                  case .instruction:
                      guard mutation.file == agent.files.last, mutation.path.isEmpty,
                            let text = String(data: after, encoding: .utf8),
                            let range = try? Self.instructionRange(text) else { return false }
                      return range == text.startIndex..<text.endIndex
                  case .tomlValue:
                      return agent == .codex && mutation.file == ".codex/config.toml"
                          && [["command"], ["args"]].contains(mutation.path) && String(data: after, encoding: .utf8) != nil
                  case .tomlSection:
                      guard agent == .codex && mutation.file == ".codex/config.toml", mutation.path.isEmpty,
                            let editor = try? CodexSettingsEditor(after),
                            (try? editor.hasChildSections) == false,
                            let section = try? editor.ownedSection() else { return false }
                      return Data(section.utf8) == after
                  }
              }) else { throw SettingsSafetyError.invalid("관리 기록") }
        return owner
    }

    private func verify(_ mutation: OwnedMutation, snapshot: inout SettingsSnapshot) throws {
        let data = try snapshot.read(mutation.file)
        switch mutation.kind {
        case .json:
            guard JSONSettingsEditor.equal(try JSONSettingsEditor(data, file: mutation.file).value(mutation.path), mutation.after) else { throw SettingsSafetyError.conflict((mutation.file as NSString).lastPathComponent) }
        case .tomlValue:
            guard try CodexSettingsEditor(data).value(mutation.path[0]).map({ Data($0.utf8) }) == mutation.after else { throw SettingsSafetyError.conflict("config.toml") }
        case .tomlSection:
            let editor = try CodexSettingsEditor(data)
            guard try !editor.hasChildSections,
                  try editor.ownedSection().map({ Data($0.utf8) }) == mutation.after else { throw SettingsSafetyError.conflict("config.toml") }
        case .instruction:
            // A block the user removed whole is not an edit to keep (disconnect
            // accepts it too); reconnecting adds it back, shown in the preview.
            let text = try SettingsTransaction.text(data, file: mutation.file)
            let current = try Self.instructionRange(text).map { Data(text[$0].utf8) }
            guard current == nil || current == mutation.after else { throw SettingsSafetyError.conflict((mutation.file as NSString).lastPathComponent) }
        case .hook:
            let name = (mutation.file as NSString).lastPathComponent
            var editor = try JSONSettingsEditor(data, file: name)
            try Self.updateHooks(&editor, event: mutation.path.last!, insert: mutation.after, expected: mutation.after, file: name)
        }
    }

    private static func isLegacyMCP(_ data: Data?) -> Bool {
        guard let data, let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = value["command"] as? String, (command as NSString).lastPathComponent == "contextos-mcp",
              value["args"] as? [String] == [], Set(value.keys).isSubset(of: ["command", "args", "type"]) else { return false }
        return value["type"] == nil || value["type"] as? String == "stdio"
    }

    private static func onlyManagedTOMLKeys(_ section: String) -> Bool {
        section.components(separatedBy: "\n").allSatisfy { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("[")
                || trimmed.range(of: #"^(command|args)\s*="#, options: .regularExpression) != nil
        }
    }

    static func instructionRange(_ text: String) throws -> Range<String.Index>? {
        let begin = "<!-- ContextOS:begin -->", end = "<!-- ContextOS:end -->"
        let begins = text.components(separatedBy: begin).count - 1
        let ends = text.components(separatedBy: end).count - 1
        guard begins == ends, begins <= 1 else { throw SettingsSafetyError.invalid("지침 파일") }
        guard let a = text.range(of: begin), let b = text.range(of: end), a.upperBound <= b.lowerBound else {
            if begins > 0 { throw SettingsSafetyError.invalid("지침 파일") }
            return nil
        }
        return a.lowerBound..<b.upperBound
    }

    static func settingInstruction(_ text: String, to block: String?) throws -> String {
        var text = text
        if let range = try instructionRange(text) { text.replaceSubrange(range, with: block ?? "") }
        else if let block { text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + block + "\n" }
        return text
    }

    /// The subcommand lives in the command line itself. A separate `args` array
    /// is ignored by older Claude Code releases and dropped when some releases
    /// rewrite settings.json, leaving a bare `contextos` that runs `connect`.
    static func hookEntry(binary: String) throws -> Data {
        try JSONSettingsEditor.encode(["type": "command", "command": shellWord(binary) + " hook", "timeout": 20])
    }

    private static let shellSafe = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789/._-+,:@%")

    static func shellWord(_ text: String) -> String {
        if !text.isEmpty, text.allSatisfy(shellSafe.contains) { return text }
        return "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// Inverse of `shellWord` for one word: plain, single-quoted (with `'\''`
    /// joins) or a double-quoted path without expansions. Anything else is not ours.
    static func unshellWord(_ word: String) -> String? {
        if word.count >= 2, word.hasPrefix("\""), word.hasSuffix("\"") {
            let inner = word.dropFirst().dropLast()
            return inner.contains(where: { "\"$`\\".contains($0) }) ? nil : String(inner)
        }
        var result = "", quoted = false, escaped = false
        for character in word {
            if quoted {
                if character == "'" { quoted = false } else { result.append(character) }
            } else if escaped {
                result.append(character); escaped = false
            } else if character == "'" {
                quoted = true
            } else if character == "\\" {
                escaped = true
            } else if shellSafe.contains(character) {
                result.append(character)
            } else { return nil }
        }
        return quoted || escaped || result.isEmpty ? nil : result
    }

    /// Whether Claude Code's settings register a ContextOS prompt hook whose
    /// program still exists. Read-only; a file that does not parse counts as no.
    static func registersPromptHook(settings data: Data) -> Bool {
        registersHook(settings: data, event: "UserPromptSubmit", matcher: nil)
    }

    /// The events of `registrations` whose ContextOS entry is missing (or
    /// under another matcher): what applying the connection again would add.
    /// A connection made before an event was added lacks it.
    static func missingHookEvents(settings data: Data, registrations: [RuntimeContract.HookRegistration]) -> [String] {
        registrations.filter { !registersHook(settings: data, event: $0.event, matcher: $0.matcher) }.map(\.event)
    }

    private static func registersHook(settings data: Data, event: String, matcher: String?) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = root["hooks"] as? [String: Any],
              let groups = hooks[event] as? [[String: Any]] else { return false }
        for group in groups where matcher == nil || group["matcher"] as? String == matcher {
            for entry in group["hooks"] as? [[String: Any]] ?? [] where hookSignature(entry) != nil {
                guard let command = entry["command"] as? String else { continue }
                let binary = entry["args"] != nil || !command.hasSuffix(" hook")
                    ? command : (unshellWord(String(command.dropLast(5))) ?? command)
                if AgentDetector.launches(binary) { return true }
            }
        }
        return false
    }

    /// A ContextOS hook in any form it has been registered as: `<binary> hook`,
    /// the earlier `command` + `args: ["hook"]`, or that entry after a settings
    /// rewrite dropped `args`. Normalized so these compare equal.
    private static func hookSignature(_ entry: [String: Any]) -> Data? {
        guard entry["type"] as? String == "command", let command = entry["command"] as? String else { return nil }
        let binary: String
        if let args = entry["args"] {
            guard args as? [String] == ["hook"], (command as NSString).lastPathComponent == "contextos" else { return nil }
            binary = command
        } else if command.hasPrefix("/"), command.allSatisfy({ $0 == " " || shellSafe.contains($0) }),
                  (command as NSString).lastPathComponent == "contextos" {
            binary = command
        } else if command.hasSuffix(" hook"), let path = unshellWord(String(command.dropLast(5))),
                  (path as NSString).lastPathComponent == "contextos" {
            binary = path
        } else { return nil }
        var normalized = entry
        normalized["args"] = nil
        normalized["command"] = binary
        return try? JSONSettingsEditor.encode(normalized)
    }

    /// `inPlace` puts the new entry where an earlier ContextOS entry stood
    /// instead of at the end: Codex records each hook's approval under its
    /// position in the file, so moving ours would undo approvals of the
    /// user's hooks after it and of ours.
    static func updateHooks(_ editor: inout JSONSettingsEditor, event: String, insert: Data?, expected: Data?,
                            matcher: String? = nil, file: String = "settings.json", inPlace: Bool = false) throws {
        let path = ["hooks", event]
        let current = try editor.value(path)
        var expectedSignature: Data?
        if let expected {
            guard let entry = try? JSONSerialization.jsonObject(with: expected) as? [String: Any],
                  let signature = hookSignature(entry) else { throw SettingsSafetyError.invalid("관리 기록") }
            expectedSignature = signature
        }
        var groups: [[String: Any]] = []
        if let current {
            guard let decoded = try JSONSerialization.jsonObject(with: current) as? [[String: Any]] else { throw SettingsSafetyError.invalid(file) }
            groups = decoded
        }
        let inserted = try insert.map { try JSONSerialization.jsonObject(with: $0) }
        var placed = false
        var output: [[String: Any]] = []
        var foundExpected = false
        for var group in groups {
            guard let entries = group["hooks"] as? [[String: Any]] else { throw SettingsSafetyError.invalid(file) }
            var kept: [Any] = []
            for entry in entries {
                if let signature = hookSignature(entry) {
                    if let expectedSignature {
                        guard JSONSettingsEditor.equal(signature, expectedSignature) else { throw SettingsSafetyError.conflict(file) }
                        foundExpected = true
                    } else {
                        guard Set(entry.keys).isSubset(of: ["type", "command", "args", "timeout"]) else { throw SettingsSafetyError.conflict(file) }
                    }
                    if inPlace, !placed, let inserted { kept.append(inserted); placed = true }
                } else { kept.append(entry) }
            }
            group["hooks"] = kept
            // A group left with only a matcher was ours: drop it with its entry.
            let emptied = kept.isEmpty && !entries.isEmpty && Set(group.keys).isSubset(of: ["hooks", "matcher"])
            if !emptied && (!kept.isEmpty || Set(group.keys) != ["hooks"]) { output.append(group) }
        }
        if let inserted {
            if expected != nil && !foundExpected { throw SettingsSafetyError.conflict(file) }
            if !placed {
                var group: [String: Any] = ["hooks": [inserted]]
                if let matcher { group["matcher"] = matcher }
                output.append(group)
            }
        }
        if current == nil && output.isEmpty { return }
        try editor.set(path, to: output.isEmpty ? nil : JSONSettingsEditor.encode(output))
    }
}
