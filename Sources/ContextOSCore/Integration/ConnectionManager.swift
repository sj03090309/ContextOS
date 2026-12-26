import Foundation
import CryptoKit

public enum ManagedAgent: String, Codable, CaseIterable, Sendable {
    case claudeCode = "Claude Code"
    case codex = "Codex"
    var key: String { self == .codex ? "codex" : "claude" }
    /// MCP registration, hooks, instruction file. Connect no longer writes the
    /// last one; it stays listed so an earlier connection's block can be
    /// removed and a backup that holds the file can be restored.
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
    /// Whose backups these are, when not the connection's: a separately
    /// managed setting keeps its own, so restore-settings never picks them.
    var backupLabel: String? = nil
    /// What applying it changes, in a few words, when the action alone does
    /// not say (Slim). nil when no settings file changes.
    public var summary: String? = nil
}

private struct OwnedMutation: Codable, Sendable {
    enum Kind: String, Codable { case json, hook, instruction, tomlValue, tomlSection }
    var kind: Kind
    var file: String
    var path: [String] = []
    var before: Data?
    var after: Data?
    /// Containers that were not there and connect created for this entry
    /// (`mcpServers`; `hooks` and the event's list): emptied, they go with
    /// it. nil in records of earlier releases, which did not note it.
    var created: [String]?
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
    /// Read only to warn about a settings folder this one does not follow.
    var environment = ProcessInfo.processInfo.environment
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                mcpBinaryPath: String, cliBinaryPath: String) {
        self.home = home.standardizedFileURL
        self.mcpBinaryPath = mcpBinaryPath
        self.cliBinaryPath = cliBinaryPath
    }
    var transaction: SettingsTransaction { SettingsTransaction(home: home) }
    private func receiptPath(_ agent: ManagedAgent) -> String { ".contextos-backups/owners/\(agent.key).json" }

    public func previewConnect(_ agent: ManagedAgent) throws -> ConnectionPreview {
        var snapshot = SettingsSnapshot(transaction: transaction)
        var changes: [SettingsChange] = [], mutations: [OwnedMutation] = [], warnings: [String] = []
        let prior = try receipt(agent, snapshot: &snapshot)
        if let prior {
            // Fail before changing any file when an owned entry was edited.
            // One that is simply gone is written again.
            // The instruction block is the exception: see `instructionLeftover`.
            for mutation in prior.mutations where mutation.kind != .instruction { try verify(mutation, snapshot: &snapshot) }
        }
        if agent == .codex {
            let file = agent.files[0]
            var editor = try CodexSettingsEditor(snapshot.read(file))
            let command = String(data: try JSONSettingsEditor.encode(mcpBinaryPath), encoding: .utf8)!
            // How the last connect owned the table decides how this one does:
            // judged by its present shape, the user's command and args would
            // be taken for ours and lost.
            let priorSection = prior?.mutations.first { $0.kind == .tomlSection }
            let priorValues = prior?.mutations.contains { $0.kind == .tomlValue } == true
            if priorSection == nil, !priorValues, try editor.markersAmbiguous { throw SettingsSafetyError.invalid("config.toml") }
            if try !editor.hasSection {
                try editor.addSection(command: mcpBinaryPath)
                mutations.append(OwnedMutation(kind: .tomlSection, file: file,
                                               after: Data(try editor.ownedSection()!.utf8)))
            } else if let priorSection {
                // Tables and keys Codex or the user added since stay as they are.
                if try editor.runs(command: command, args: "[]") {
                    mutations.append(priorSection)
                } else {
                    try editor.set("command", to: command)
                    if try editor.value("args") != nil { try editor.set("args", to: "[]") }
                    let whole = try editor.hasChildSections ? nil : editor.ownedSection().flatMap { Self.onlyManagedTOMLKeys($0) ? $0 : nil }
                    mutations.append(OwnedMutation(kind: .tomlSection, file: file,
                                                   after: Data((whole ?? editor.newBlock(command: command)).utf8)))
                }
            } else if !priorValues, let marked = try editor.ownedSection(), try !editor.hasChildSections,
                      Self.onlyManagedTOMLKeys(marked) {
                try editor.set("command", to: command)
                try editor.set("args", to: "[]")
                mutations.append(OwnedMutation(kind: .tomlSection, file: file,
                                               after: Data(try editor.ownedSection()!.utf8)))
            } else {
                warnings.append("기존 Codex 항목의 다른 키와 주석을 보존합니다. 해제하면 원래 command·args를 복원합니다.")
                for (key, value) in [("command", command), ("args", "[]")] {
                    let before = try editor.value(key).map { Data($0.utf8) }
                    try editor.set(key, to: value)
                    mutations.append(OwnedMutation(kind: .tomlValue, file: file, path: [key], before: before, after: Data(value.utf8)))
                }
            }
            changes.append(try snapshot.change(file, after: editor.data))
            if editor.serverDisabled {
                warnings.append("Codex 설정(config.toml)에서 ContextOS가 꺼져 있어요(enabled = false). ContextOS는 이 값을 바꾸지 않으니, 도구를 쓰려면 직접 켜 주세요.")
            }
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
                let created = try Self.missingContainers(hooks: snapshot.read(hooksFile), event: registration.event, file: "hooks.json")
                // In place: Codex keeps each hook's approval under its position.
                try Self.updateHooks(&hooks, event: registration.event, insert: hook, expected: nil,
                                     matcher: registration.matcher, file: "hooks.json", inPlace: true)
                mutations.append(OwnedMutation(kind: .hook, file: hooksFile, path: ["hooks", registration.event], after: hook,
                                               created: created))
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
            // As for Codex: an entry owned key by key stays so, or the user's
            // command and args would be lost by connecting twice.
            let priorKeys = prior?.mutations.contains { $0.kind == .json && $0.path.count > entryPath.count } == true
            if existing == nil || (!priorKeys && Self.isLegacyMCP(existing)) {
                let created = try editor.value(["mcpServers"]) == nil ? ["mcpServers"] : []
                let entry = try JSONSettingsEditor.encode(["command": mcpBinaryPath, "args": [String]()])
                // Claude Code reformats this file: the same value is no change.
                if !JSONSettingsEditor.equal(existing, entry) { try editor.set(entryPath, to: entry) }
                mutations.append(OwnedMutation(kind: .json, file: file, path: entryPath, after: entry, created: created))
            } else {
                guard let existing,
                      (try? JSONSerialization.jsonObject(with: existing)) is [String: Any] else { throw SettingsSafetyError.invalid(".claude.json") }
                warnings.append("기존 MCP 항목의 사용자 키를 보존합니다. 해제하면 원래 command·args를 복원합니다.")
                for (key, value) in [("command", try JSONSettingsEditor.encode(mcpBinaryPath)), ("args", try JSONSettingsEditor.encode([String]()))] {
                    let path = entryPath + [key]
                    let before = try editor.value(path)
                    if !JSONSettingsEditor.equal(before, value) { try editor.set(path, to: value) }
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
                let created = try Self.missingContainers(hooks: snapshot.read(settingsFile), event: registration.event, file: "settings.json")
                try Self.updateHooks(&settings, event: registration.event, insert: hook, expected: nil, matcher: registration.matcher)
                mutations.append(OwnedMutation(kind: .hook, file: settingsFile, path: ["hooks", registration.event], after: hook,
                                               created: created))
            }
            changes.append(try snapshot.change(settingsFile, after: settings.data))
        }
        // No instruction block is written (see `retiredInstructionDigests`).
        // One an earlier connect left is removed while it is still ours.
        let instructionFile = agent.files.last!
        let instructionName = (instructionFile as NSString).lastPathComponent
        let recorded = prior?.mutations.first { $0.kind == .instruction }
        switch Self.instructionLeftover(in: instructionFile, recorded: recorded?.after, snapshot: &snapshot) {
        case .absent:
            break
        case .owned(let cleaned):
            changes.append(try snapshot.change(instructionFile, after: Data(cleaned.utf8)))
            warnings.append("예전 연결이 \(instructionName)에 넣은 ContextOS 지침 블록을 지워요. 모든 요청에 실리는 글인데, 실험에서는 이런 지시가 토큰을 줄이지 못하고 늘렸어요. 다른 내용은 그대로 둬요.")
        case .foreign:
            // Still on record, so disconnect keeps refusing to delete the edit.
            if let recorded { mutations.append(recorded) }
            warnings.append("\(instructionName)의 ContextOS 블록은 ContextOS가 넣은 그대로가 아니어서(직접 고친 것으로 보여요) 손대지 않았어요. ContextOS는 이제 이 블록을 쓰지 않으니, 필요 없으면 직접 지워 주세요.")
        case .unreadable:
            if let recorded {
                mutations.append(recorded)
                warnings.append("\(instructionName)를 안전하게 읽을 수 없어(링크이거나 일반 파일이 아니에요) 예전 연결이 넣은 ContextOS 지침 블록이 남았는지 확인하지 못했어요. 남아 있으면 직접 지워 주세요.")
            }
        }
        if let prior {
            for index in mutations.indices {
                if let old = prior.mutations.first(where: { $0.kind == mutations[index].kind && $0.file == mutations[index].file && $0.path == mutations[index].path }) {
                    mutations[index].before = old.before
                    let created = (old.created ?? []) + (mutations[index].created ?? []).filter { old.created?.contains($0) != true }
                    mutations[index].created = created.isEmpty ? old.created : created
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
        var warnings: [String] = []
        // Last written first, so that what was appended comes off exactly.
        for mutation in owner.mutations.reversed() {
            // The file is gone, and the entry with it: do not create it again.
            guard var data = try edited[mutation.file] ?? snapshot.read(mutation.file) else { continue }
            switch mutation.kind {
            case .json:
                let name = (mutation.file as NSString).lastPathComponent
                var editor = try JSONSettingsEditor(data, file: name)
                // The registration was removed since: nothing of ours is left.
                guard try editor.value(Self.registration(mutation)) != nil else { continue }
                let current = try editor.value(mutation.path)
                if !JSONSettingsEditor.equal(current, mutation.before) {
                    guard JSONSettingsEditor.equal(current, mutation.after) else { throw SettingsSafetyError.edited(name) }
                    if let before = mutation.before { try editor.set(mutation.path, to: before) } else { try editor.remove(mutation.path) }
                }
                try Self.removeEmptied("mcpServers", createdBy: mutation, from: &editor)
                data = editor.data
            case .hook:
                let name = (mutation.file as NSString).lastPathComponent
                var editor = try JSONSettingsEditor(data, file: name)
                let event = mutation.path.last!
                try Self.updateHooks(&editor, event: event, insert: nil, expected: mutation.after, file: name,
                                     keepsEmptyEvent: mutation.created?.contains(event) == false)
                try Self.removeEmptied("hooks", createdBy: mutation, from: &editor)
                data = editor.data
            case .instruction:
                let name = (mutation.file as NSString).lastPathComponent
                guard let text = Self.instructionText(data) else { throw SettingsSafetyError.invalid(name) }
                guard let range = try Self.instructionRange(text) else { continue }
                guard Self.ownsInstruction(text[range], recorded: mutation.after) else { throw SettingsSafetyError.conflict(name) }
                data = Data(try Self.removingInstruction(text).utf8)
            case .tomlValue:
                var editor = try CodexSettingsEditor(data)
                guard try editor.hasSection else { continue }
                if try editor.value(mutation.path[0]).map({ Data($0.utf8) }) != mutation.before {
                    guard try Self.holds(mutation, editor) else { throw SettingsSafetyError.edited("config.toml") }
                    try editor.set(mutation.path[0], to: mutation.before.flatMap { String(data: $0, encoding: .utf8) })
                }
                data = editor.data
            case .tomlSection:
                var editor = try CodexSettingsEditor(data)
                if try editor.removeOwnedSection(expected: String(data: mutation.after!, encoding: .utf8)!) {
                    warnings.append("Codex가 ContextOS 항목 안에 적어 둔 값(도구 승인·켜짐 여부)도 함께 지워요. 서버 등록 없이 남으면 Codex가 시작하지 못해요. 백업에는 남아 있어요.")
                }
                data = editor.data
            }
            edited[mutation.file] = data
        }
        var changes = try edited.sorted(by: { $0.key < $1.key }).map { try snapshot.change($0.key, after: $0.value) }
        changes.append(try snapshot.change(receiptPath(agent), after: nil))
        return preview(agent, action: "disconnect", changes: changes, warnings: warnings + slimKeptNote(agent))
    }

    public func previewRestore(_ agent: ManagedAgent) throws -> ConnectionPreview {
        let allowed = Set(agent.files + [receiptPath(agent)])
        let backup = try transaction.latestBackup(agent: agent.rawValue, allowedPaths: allowed)
        var changes: [SettingsChange] = []
        var notes: [String] = []
        for old in backup.changes {
            guard allowed.contains(old.relativePath) else { throw SettingsSafetyError.invalid("백업") }
            let current = try transaction.read(old.relativePath)
            if current == old.before { continue }
            guard current == old.after else {
                // Claude Code's settings.json that differs only by the
                // separately managed Slim entries, added or taken out since:
                // restored with them as they are now.
                if agent == .claudeCode, let through = try slimThroughRestore(current: current, backup: old, date: backup.date) {
                    changes += through.changes
                    if !through.changes.isEmpty {
                        switch through {
                        case .kept: notes.append("‘claude.ai 커넥터·안 쓴 스킬 설명 빼기’는 켜진 채로 둬요.")
                        case .removed: notes.append("백업 뒤에 끈 ‘claude.ai 커넥터·안 쓴 스킬 설명 빼기’ 항목은 빼 둔 채로 복구해요.")
                        }
                    }
                    continue
                }
                // The tools write some of these files themselves: Claude Code
                // .claude.json on every run, Codex its approvals and trusted
                // projects into config.toml. Then only the registration goes
                // back and everything else stays as it is now.
                if let restored = try Self.restoringRegistration(current, backup: old) {
                    if restored == current { continue }
                    var change = try transaction.change(old.relativePath, after: restored)
                    change.before = current
                    changes.append(change)
                    notes.append("\((old.relativePath as NSString).lastPathComponent)은 백업 뒤에 \(agent.rawValue)가 다시 써서 ContextOS 항목만 되돌리고 나머지는 지금 그대로 둬요.")
                    continue
                }
                throw SettingsSafetyError.conflict((old.relativePath as NSString).lastPathComponent)
            }
            changes.append(SettingsChange(relativePath: old.relativePath, before: current, after: old.before, permissions: old.permissions))
        }
        var warnings = [backup.committed
            ? "최근 연결·해제 직전의 설정을 복구합니다. 이후 사용자 변경이 있으면 덮어쓰지 않고 중단합니다."
            : "중단된 설정 변경의 백업을 복구합니다. 일부만 적용된 파일도 원래 상태로 복원하며, 이후 사용자 변경이 있으면 덮어쓰지 않고 중단합니다."]
        warnings += notes
        return preview(agent, action: "restore", changes: changes, warnings: warnings)
    }

    @discardableResult
    public func apply(_ preview: ConnectionPreview) throws -> URL? {
        guard preview.home == home else { throw SettingsSafetyError.invalid("미리보기") }
        return try transaction.apply(preview.changes, agent: preview.backupLabel ?? preview.agent.rawValue, action: preview.action)
    }

    /// `current` with the ContextOS registration as `backup` had it before,
    /// when it is still as that operation left it. nil when it is not, when
    /// there is no file on either side, and for files only the user writes.
    private static func restoringRegistration(_ current: Data?, backup: SettingsChange) throws -> Data? {
        guard let current, let after = backup.after else { return nil }
        if backup.relativePath == ManagedAgent.codex.files[0] {
            return try CodexSettingsEditor(current).restoring(before: CodexSettingsEditor(backup.before), after: CodexSettingsEditor(after))?.data
        }
        guard backup.relativePath == ManagedAgent.claudeCode.files[0] else { return nil }
        let name = (backup.relativePath as NSString).lastPathComponent, path = ["mcpServers", "contextos"]
        let was = try JSONSettingsEditor(backup.before, file: name), left = try JSONSettingsEditor(after, file: name)
        var editor = try JSONSettingsEditor(current, file: name)
        let held = try editor.value(path), before = try was.value(path)
        if JSONSettingsEditor.equal(held, before) { return current }
        guard JSONSettingsEditor.equal(held, try left.value(path)) else { return nil }
        if let before {
            try editor.set(path, to: before)
        } else {
            try editor.remove(path)
            if try was.value(["mcpServers"]) == nil, JSONSettingsEditor.equal(try editor.value(["mcpServers"]), Data("{}".utf8)) {
                try editor.remove(["mcpServers"])
            }
        }
        return editor.data
    }

    /// A settings folder the tool was told to use instead of the default one:
    /// ContextOS edits only the default, so say that it will not see this.
    private func otherFolderNote(_ agent: ManagedAgent) -> [String] {
        let (variable, folder) = agent == .codex ? ("CODEX_HOME", ".codex") : ("CLAUDE_CONFIG_DIR", ".claude")
        guard let value = environment[variable], !value.isEmpty else { return [] }
        func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }
        guard real((value as NSString).expandingTildeInPath) != real(home.appendingPathComponent(folder).path) else { return [] }
        return ["\(variable)가 기본이 아닌 설정 폴더를 가리키고 있어요. ContextOS는 기본 폴더(~/\(folder))의 설정만 바꾸므로, 그 폴더로 실행한 \(agent.rawValue)에는 적용되지 않아요."]
    }

    func preview(_ agent: ManagedAgent, action: String, changes: [SettingsChange], warnings: [String] = [],
                 backupLabel: String? = nil, summary: String? = nil) -> ConnectionPreview {
        let files = changes.filter { $0.before != $0.after && !$0.relativePath.hasPrefix(".contextos-backups/") }.map(\.relativePath)
        return ConnectionPreview(id: UUID(), agent: agent, action: action, files: files,
                                 warnings: warnings + otherFolderNote(agent), home: home,
                                 changes: changes, backupLabel: backupLabel, summary: files.isEmpty ? nil : summary)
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
        let name = (mutation.file as NSString).lastPathComponent
        switch mutation.kind {
        case .json:
            let editor = try JSONSettingsEditor(data, file: name)
            guard try editor.value(Self.registration(mutation)) != nil else { return }
            guard JSONSettingsEditor.equal(try editor.value(mutation.path), mutation.after) else { throw SettingsSafetyError.edited(name) }
        case .tomlValue:
            let editor = try CodexSettingsEditor(data)
            guard try !editor.hasSection || Self.holds(mutation, editor) else { throw SettingsSafetyError.edited(name) }
        case .tomlSection:
            let editor = try CodexSettingsEditor(data)
            guard try !editor.hasSection || editor.runs(String(decoding: mutation.after!, as: UTF8.self)) else { throw SettingsSafetyError.edited(name) }
        case .instruction:
            // Never rewritten, so an edit is not a conflict: connect leaves it.
            break
        case .hook:
            var editor = try JSONSettingsEditor(data, file: name)
            try Self.updateHooks(&editor, event: mutation.path.last!, insert: nil, expected: mutation.after, file: name)
        }
    }

    /// The registration a `.json` entry belongs to: itself, or for `command`
    /// and `args` the entry around them.
    private static func registration(_ mutation: OwnedMutation) -> [String] { Array(mutation.path.prefix(2)) }

    /// Whether config.toml still has the value `mutation` wrote. Codex drops
    /// an empty `args` when it rewrites its server tables.
    private static func holds(_ mutation: OwnedMutation, _ editor: CodexSettingsEditor) throws -> Bool {
        let written = String(decoding: mutation.after!, as: UTF8.self)
        guard let current = try editor.value(mutation.path[0]) else { return mutation.path == ["args"] && written == "[]" }
        return CodexSettingsEditor.same(current, written)
    }

    /// Which of the containers a hook goes into `data` lacks.
    private static func missingContainers(hooks data: Data?, event: String, file: String) throws -> [String] {
        let editor = try JSONSettingsEditor(data, file: file)
        return try (editor.value(["hooks"]) == nil ? ["hooks"] : []) + (editor.value(["hooks", event]) == nil ? [event] : [])
    }

    /// Takes out the top-level `key` when `mutation` created it and nothing
    /// is left in it.
    private static func removeEmptied(_ key: String, createdBy mutation: OwnedMutation, from editor: inout JSONSettingsEditor) throws {
        guard mutation.created?.contains(key) == true,
              JSONSettingsEditor.equal(try editor.value([key]), Data("{}".utf8)) else { return }
        try editor.remove([key])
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

    /// An instruction file's text, nil when it is not UTF-8. Decoded so that
    /// a byte-order mark at its start stays in the text: `String(data:encoding:)`
    /// drops it, and removing the block would take three bytes that are not ours.
    static func instructionText(_ data: Data) -> String? {
        String(data: data, encoding: .utf8) == nil ? nil : String(decoding: data, as: UTF8.self)
    }

    /// `text` without its marked block and the line break written after it;
    /// every other byte stays.
    static func removingInstruction(_ text: String) throws -> String {
        guard let range = try instructionRange(text) else { return text }
        var text = text
        var end = range.upperBound
        // Scalars, not characters: a "\r\n" after the marker is the user's.
        if end < text.unicodeScalars.endIndex, text.unicodeScalars[end] == "\n" { end = text.unicodeScalars.index(after: end) }
        text.unicodeScalars.removeSubrange(range.lowerBound..<end)
        return text
    }

    /// SHA-256 of each marked block a release wrote (449, 616 and 746
    /// characters). Connect stopped writing one on 2026-12-19: the text is sent
    /// with every request, and telling the agent to call the MCP tool first
    /// raised total input to 1.05x on 12 private tasks and 1.23x on 8 public
    /// ones (p = 0.035), while the measured 0.87x ran without the block. The
    /// digests only tell a block that is still ours, with or without a receipt.
    private static let retiredInstructionDigests: Set<String> = [
        "a449818ed686d3f05fe85677f586be566c3a269352072e9c3a715f879245699d",
        "3f552216360763bc9dc0ed0b92ca60c195488663613f9fdda19a98a106abc31f",
        "acd37e5bcc370e1e67d4eb4cb2fdbad5ca3a469c245b443e6b7c428bfc743fa0"
    ]

    /// Whether `block` is byte for byte what ContextOS wrote: the bytes its
    /// receipt recorded, or a block some release shipped.
    static func ownsInstruction(_ block: Substring, recorded: Data?) -> Bool {
        let bytes = Data(block.utf8)
        return bytes == recorded
            || retiredInstructionDigests.contains(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
    }

    enum InstructionLeftover: Equatable {
        /// No marked block (or no file).
        case absent
        /// A block that is still ours; `cleaned` is the file without it.
        case owned(cleaned: String)
        /// Markers around text that is not ours as written, or markers that do
        /// not pair up. The user's to keep: connect has nothing to write there.
        case foreign
        /// Not a file connect may edit (a link, a folder, not UTF-8).
        case unreadable
    }

    static func instructionLeftover(_ text: String, recorded: Data?) -> InstructionLeftover {
        let range: Range<String.Index>?
        do { range = try instructionRange(text) } catch { return .foreign }
        guard let range else { return .absent }
        guard ownsInstruction(text[range], recorded: recorded),
              let cleaned = try? removingInstruction(text) else { return .foreign }
        return .owned(cleaned: cleaned)
    }

    private static func instructionLeftover(in file: String, recorded: Data?,
                                            snapshot: inout SettingsSnapshot) -> InstructionLeftover {
        let data: Data?
        do { data = try snapshot.read(file) } catch { return .unreadable }
        guard let data else { return .absent }
        guard let text = instructionText(data) else { return .unreadable }
        return instructionLeftover(text, recorded: recorded)
    }

    /// Whether applying the connection again would remove a block an earlier
    /// connect left in `agent`'s instruction file. Read-only; a file or
    /// management record that cannot be read counts as no.
    static func hasLeftoverInstruction(_ agent: ManagedAgent, home: URL) -> Bool {
        // Reading needs no binary paths.
        let manager = ConnectionManager(home: home, mcpBinaryPath: "", cliBinaryPath: "")
        var snapshot = SettingsSnapshot(transaction: manager.transaction)
        let file = agent.files.last!
        // Most files hold no marker: then the management record is not read.
        guard let data = try? snapshot.read(file),
              data.range(of: Data("<!-- ContextOS:begin -->".utf8)) != nil else { return false }
        // A record connect refuses means applying again would remove nothing.
        let prior: ConnectionReceipt?
        do { prior = try manager.receipt(agent, snapshot: &snapshot) } catch { return false }
        let recorded = prior?.mutations.first { $0.kind == .instruction }?.after
        if case .owned = instructionLeftover(in: file, recorded: recorded, snapshot: &snapshot) { return true }
        return false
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

    /// Whether a hook entry is one ContextOS registered, in any of its forms.
    static func isContextOSHook(_ entry: [String: Any]) -> Bool { hookSignature(entry) != nil }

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

    /// Puts `insert` among `event`'s hooks (nil: takes ours out) and removes
    /// every other ContextOS entry; no other byte of the list changes. An
    /// entry that is already as it should be stays where it is.
    ///
    /// `inPlace` puts the new entry where an earlier ContextOS entry stood
    /// instead of at the end: Codex records each hook's approval under its
    /// position in the file, so moving ours would undo approvals of the
    /// user's hooks after it and of ours.
    ///
    /// An event left with no group goes too, unless `keepsEmptyEvent`: the
    /// user's own empty list.
    static func updateHooks(_ editor: inout JSONSettingsEditor, event: String, insert: Data?, expected: Data?,
                            matcher: String? = nil, file: String = "settings.json", inPlace: Bool = false,
                            keepsEmptyEvent: Bool = false) throws {
        struct Place: Equatable { var group: Int, entry: Int }
        let path = ["hooks", event], list = path.map(JSONSettingsEditor.Step.key)
        func entry(_ place: Place) -> [JSONSettingsEditor.Step] { list + [.index(place.group), .key("hooks"), .index(place.entry)] }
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
        var ours: [Place] = [], sizes: [Int] = []
        for (index, group) in groups.enumerated() {
            guard let entries = group["hooks"] as? [[String: Any]] else { throw SettingsSafetyError.invalid(file) }
            sizes.append(entries.count)
            for (position, entry) in entries.enumerated() {
                guard let signature = hookSignature(entry) else { continue }
                if let expectedSignature {
                    guard JSONSettingsEditor.equal(signature, expectedSignature) else { throw SettingsSafetyError.edited(file) }
                } else {
                    guard Set(entry.keys).isSubset(of: ["type", "command", "args", "timeout"]) else { throw SettingsSafetyError.edited(file) }
                }
                ours.append(Place(group: index, entry: position))
            }
        }
        var kept: Place?
        if let insert {
            func asWritten(_ place: Place) throws -> Bool { JSONSettingsEditor.equal(try editor.value(at: entry(place)), insert) }
            kept = try inPlace ? ours.first : ours.first { try groups[$0.group]["matcher"] as? String == matcher && asWritten($0) }
            if let kept, try !asWritten(kept) { try editor.replace(at: entry(kept), with: insert) }
        }
        // Last first, so that the places still to do stay right.
        for group in Set(ours.map(\.group)).sorted(by: >) {
            let gone = ours.filter { $0.group == group && $0 != kept }
            // A group left with only a matcher was ours: drop it with its entry.
            if gone.count == sizes[group], Set(groups[group].keys).isSubset(of: ["hooks", "matcher"]) {
                try editor.removeElement(group, of: list)
            } else {
                for place in gone.reversed() { try editor.removeElement(place.entry, of: list + [.index(group), .key("hooks")]) }
            }
        }
        if let insert {
            guard kept == nil else { return }
            var group: [String: Any] = ["hooks": [try JSONSerialization.jsonObject(with: insert)]]
            if let matcher { group["matcher"] = matcher }
            if current == nil { try editor.set(path, to: JSONSettingsEditor.encode([group])) }
            else { try editor.appendElement(JSONSettingsEditor.encode(group), to: list) }
        } else if !ours.isEmpty, !keepsEmptyEvent, JSONSettingsEditor.equal(try editor.value(path), Data("[]".utf8)) {
            try editor.remove(path)
        }
    }
}
