import Foundation

/// "claude.ai 커넥터·안 쓴 스킬 설명 빼기" for Claude Code: two keys in
/// `~/.claude/settings.json` (user scope) that shrink what every request of
/// every main and subagent thread carries. Off unless the user turns it on
/// (`contextos slim`, or the switch on the app's connections page).
///
/// - `"disableClaudeAiConnectors": true` drops the claude.ai connectors
///   (their deferred tool names, server instructions and MCP-served skills).
///   It does not touch servers passed with `--mcp-config`, and the Claude
///   desktop app's own connectors may not be affected.
/// - `"skillOverrides": {"<name>": "name-only"}` for skills that were offered
///   and not used in the last N days: the listing keeps the name and drops the
///   description; the skill can still be called by name. It does not apply to
///   marketplace plugin skills (`plugin:skill`) or MCP-served skills, so only
///   names without a prefix and `anthropic-skills:*` are chosen. Skills only
///   the user may start (their description says so) are never chosen.
///
/// Managed apart from the connection, with its own record and backups, the
/// same way as the connection's entries: preview first, apply with a private
/// backup, off removes only what ContextOS wrote and is still as written
/// (byte for byte when the file kept the shape apply left). A key or entry
/// someone else set is never changed or removed. Connect, disconnect and
/// restore-settings leave it alone: restore-settings keeps it on, and after
/// it was turned off while connected it restores with its entries left out.
///
/// Ownership: an entry is ContextOS's only while the record lists it AND
/// settings.json still holds the value as written. An entry whose value
/// vanished or changed is ignored at once and dropped from the record by the
/// next apply. What remains: if the user removes an entry and later types the
/// identical value back before ContextOS applies anything in between, the two
/// cannot be told apart, and off would remove it (the off preview names it).
public enum Slim {
    public static let connectorsKey = "disableClaudeAiConnectors"
    public static let overridesKey = "skillOverrides"
    public static let nameOnly = "name-only"
    /// The connectors key's value as ContextOS writes it.
    static let trueValue = Data("true".utf8)
    public static let defaultDays = 30
    public static let dayRange = 1...365

    public struct State: Equatable, Sendable {
        /// `disableClaudeAiConnectors: true` that ContextOS wrote, still as written.
        public var connectorsOff = false
        /// Skills ContextOS set to name-only, still as written.
        public var skills: [String] = []
        /// The connectors key someone else set (its JSON text). Never changed.
        public var userConnectors: String?
        public var isOn: Bool { connectorsOff || !skills.isEmpty }
        public init(connectorsOff: Bool = false, skills: [String] = [], userConnectors: String? = nil) {
            self.connectorsOff = connectorsOff
            self.skills = skills
            self.userConnectors = userConnectors
        }
    }

    /// Whether `skillOverrides` changes how `name` is listed: user, bundled
    /// and built-in plugin skills (no prefix) and the synced
    /// `anthropic-skills:*`. Marketplace plugin and MCP-served skills are not.
    static func overridable(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        guard let colon = name.firstIndex(of: ":") else { return true }
        return name[..<colon] == "anthropic-skills"
    }

    /// Skills only a line the user types may start. Their description says
    /// so, and it is what keeps the model from calling them (with side
    /// effects such as a push), so they always keep it. Also read from each
    /// listing's text (`SlimUsage.userOnly`); these stay out even when a
    /// shortened listing cut that sentence off.
    static let userOnlySkills: Set<String> = ["ship-local", "steward"]

    /// Offered, overridable, never used, not started only by the user and
    /// not already in the user's `skillOverrides`; sorted. A use under
    /// another prefix counts (`pdf` and `anthropic-skills:pdf`), so in doubt
    /// a skill keeps its text.
    static func select(offered: Set<String>, used: Set<String>, existing: Set<String>, userOnly: Set<String> = []) -> [String] {
        func tail(_ name: String) -> Substring { name.split(separator: ":").last ?? Substring(name) }
        let names = Set(used.map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 })
        let tails = Set(names.map(tail))
        let kept = userOnly.union(userOnlySkills)
        return offered.filter { overridable($0) && !existing.contains($0) && !kept.contains($0)
            && !names.contains($0) && !tails.contains(tail($0)) }.sorted()
    }

    /// `names` for a line of text: the first `limit`, then how many more.
    static func shortList(_ names: [String], limit: Int = 6) -> String {
        names.prefix(limit).joined(separator: ", ") + (names.count > limit ? " 외 \(names.count - limit)개" : "")
    }
}

public enum SlimError: Error, LocalizedError, Equatable {
    case days
    public var errorDescription: String? {
        "기간은 \(Slim.dayRange.lowerBound)~\(Slim.dayRange.upperBound)일 사이로 정해 주세요."
    }
}

/// What ContextOS wrote. `skillOverridesAfter` is the object's bytes as
/// written (nil once that is no longer known), `skillOverridesBefore` the
/// bytes it replaced (nil when ContextOS created the object).
struct SlimReceipt: Codable, Equatable {
    var version = 1
    var connectors: Bool
    var skills: [String]
    var createdSkillOverrides: Bool
    var skillOverridesBefore: Data?
    var skillOverridesAfter: Data?
    var createdFile: Bool
}

/// What of a record a file still holds as written.
struct SlimOwnership: Equatable {
    var connectors = false
    var skills: [String] = []
    var any: Bool { connectors || !skills.isEmpty }
}

extension ConnectionManager {
    static let slimReceiptPath = ".contextos-backups/owners/claude-slim.json"
    /// Backups under their own name, so `restore-settings` (the connection's)
    /// never offers one of these.
    static let slimBackupLabel = "Claude Code · Slim"
    public static let slimAction = "slim"
    public static let slimOffAction = "slim-off"
    private static var slimFile: String { ManagedAgent.claudeCode.files[1] }
    private static let appliesNote = "새로 여는 Claude Code 세션부터 적용돼요(도구 목록은 세션 첫 요청 때 정해져요). Claude 데스크톱 앱 자체의 커넥터는 영향이 없을 수 있어요."

    /// Read-only. Throws when settings.json cannot be edited safely (JSONC,
    /// duplicate keys, a link) or the record is damaged.
    public func slimState() throws -> Slim.State {
        var snapshot = SettingsSnapshot(transaction: transaction)
        let editor = try JSONSettingsEditor(snapshot.read(Self.slimFile), file: "settings.json")
        let receipt = try slimReceipt(snapshot: &snapshot)
        let ours = try Self.slimOwnership(editor, receipt)
        var state = Slim.State(connectorsOff: ours.connectors, skills: ours.skills)
        if !ours.connectors, let value = try editor.value([Slim.connectorsKey]) {
            var text = String(decoding: value, as: UTF8.self)
            if text.count > 24 { text = String(text.prefix(24)) + "…" }
            state.userConnectors = text
        }
        return state
    }

    /// Turning it on (reading the last `days` of Claude Code transcripts) or
    /// off. Read-only until applied with `apply`.
    public func previewSlim(on: Bool, days: Int = Slim.defaultDays, now: Date = Date()) throws -> ConnectionPreview {
        try previewSlim(on: on, days: days, now: now, maxFiles: SlimUsageScanner.maxFiles)
    }

    func previewSlim(on: Bool, days: Int, now: Date, maxFiles: Int) throws -> ConnectionPreview {
        guard Slim.dayRange.contains(days) else { throw SlimError.days }
        var snapshot = SettingsSnapshot(transaction: transaction)
        let data = try snapshot.read(Self.slimFile)
        let editor = try JSONSettingsEditor(data, file: "settings.json")
        let receipt = try slimReceipt(snapshot: &snapshot)
        let ours = try Self.slimOwnership(editor, receipt)
        func done(_ changes: [SettingsChange], _ warnings: [String], summary: String? = nil) -> ConnectionPreview {
            preview(.claudeCode, action: on ? Self.slimAction : Self.slimOffAction, changes: changes,
                    warnings: warnings, backupLabel: Self.slimBackupLabel, summary: summary)
        }

        guard on else {
            guard let receipt, ours.any else {
                // A record whose entries are all gone is only bookkeeping:
                // removing it keeps a value typed later from looking like ours.
                let prune = receipt == nil ? [] : [try snapshot.change(Self.slimReceiptPath, after: nil)]
                return done(prune, [receipt == nil ? "켜져 있지 않아요. 바꿀 설정이 없어요."
                                                   : "ContextOS가 넣은 항목이 settings.json에 더는 없어요. 남은 관리 기록만 지워요."])
            }
            var after = try Self.slimRemoving(data, receipt: receipt)
            if receipt.createdFile, after == Data("{}\n".utf8) { after = nil }
            var parts: [String] = []
            if ours.connectors { parts.append("claude.ai 커넥터 다시 켜기") }
            if !ours.skills.isEmpty { parts.append("스킬 \(ours.skills.count)개 설명 되살리기(\(Slim.shortList(ours.skills)))") }
            return done([try snapshot.change(Self.slimFile, after: after),
                         try snapshot.change(Self.slimReceiptPath, after: nil)],
                        ["ContextOS가 넣은 것만 되돌려요: " + parts.joined(separator: ", ") + ".", Self.appliesNote],
                        summary: Self.slimSummary(on: false, connectors: ours.connectors, skills: ours.skills.count))
        }

        var warnings: [String] = []
        // Connectors.
        let connectorsValue = try editor.value([Slim.connectorsKey])
        let turnsConnectorsOff = connectorsValue == nil
        let usage = SlimUsageScanner.scan(home: home, days: days, now: now, maxFiles: maxFiles)
        if turnsConnectorsOff {
            warnings.append("claude.ai 커넥터를 Claude Code에서 꺼요(\(Slim.connectorsKey)).")
            let calls = usage.connectorCalls.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            if !calls.isEmpty {
                warnings.append("최근 \(days)일에 쓴 커넥터: " + calls.map { "\($0.key) \($0.value)회" }.joined(separator: ", ")
                                + ". 다시 켤 때까지 Claude Code에서 못 써요.")
            }
        } else if !ours.connectors, let connectorsValue {
            let text = String(decoding: connectorsValue, as: UTF8.self)
            warnings.append("\(Slim.connectorsKey)는 이미 settings.json에 있어요(\(text.count > 24 ? String(text.prefix(24)) + "…" : text)). 사용자가 정한 값이라 그대로 둬요.")
        }
        // Skills.
        let overrides = try editor.value([Slim.overridesKey])
        var chosen: [String] = []
        if overrides != nil, Self.object(overrides) == nil {
            warnings.append("settings.json의 \(Slim.overridesKey)가 객체가 아니어서 스킬은 그대로 둬요.")
        } else if usage.truncated {
            // Unread transcripts may hold a use: in doubt a skill keeps its text.
            warnings.append("최근 \(days)일 기록 파일이 너무 많아(\(maxFiles)개 넘음) 다 읽지 못해 스킬은 그대로 둬요. 기간을 줄여 다시 해 보세요.")
        } else if usage.transcripts == 0 || usage.offered.isEmpty {
            warnings.append("최근 \(days)일 Claude Code 기록에서 스킬 목록을 찾지 못해 스킬은 그대로 둬요.")
        } else {
            chosen = Slim.select(offered: usage.offered, used: usage.used, existing: Set((Self.object(overrides) ?? [:]).keys),
                                 userOnly: usage.userOnly)
            if chosen.isEmpty {
                warnings.append("최근 \(days)일에 안 쓴 스킬 중 새로 이름만 남길 것이 없어요.")
            } else {
                warnings.append("최근 \(days)일에 안 쓴 스킬 \(chosen.count)개는 설명을 빼고 이름만 남겨요(이름으로는 계속 쓸 수 있어요): \(Slim.shortList(chosen))")
            }
        }
        let added = try Self.slimAdding(connectors: true, skills: chosen, to: data, prior: receipt, ours: ours)
        let settingsChange = try snapshot.change(Self.slimFile, after: added.data)
        guard settingsChange.before != settingsChange.after else {
            // Nothing new to write. A record left with gone entries is pruned
            // only together with a real change, so a preview with nothing to
            // apply stays "nothing to apply".
            return done([], warnings)
        }
        warnings.append(Self.appliesNote)
        // The record first: stopped between the two writes, it lists entries
        // the file lacks, which count as gone. The other way round, entries in
        // the file with no record would look like the user's and stay for good.
        let newSkills = (added.receipt?.skills ?? []).filter { !ours.skills.contains($0) }
        return done([try snapshot.change(Self.slimReceiptPath, after: Self.encodeSlim(added.receipt)), settingsChange], warnings,
                    summary: Self.slimSummary(on: true, connectors: turnsConnectorsOff, skills: newSkills.count))
    }

    /// What applying changes, for the notice after it: only what really
    /// changes (a connectors key the user set stays as it is).
    static func slimSummary(on: Bool, connectors: Bool, skills: Int) -> String? {
        switch (connectors, skills > 0) {
        case (true, true): on ? "claude.ai 커넥터를 끄고 스킬 \(skills)개 설명을 뺐어요" : "claude.ai 커넥터를 다시 켜고 스킬 \(skills)개 설명을 되살렸어요"
        case (true, false): on ? "claude.ai 커넥터를 껐어요" : "claude.ai 커넥터를 다시 켰어요"
        case (false, true): on ? "스킬 \(skills)개 설명을 뺐어요" : "스킬 \(skills)개 설명을 되살렸어요"
        case (false, false): nil
        }
    }

    /// For the connection's disconnect preview: the setting stays.
    func slimKeptNote(_ agent: ManagedAgent) -> [String] {
        guard agent == .claudeCode, (try? slimState())?.isOn == true else { return [] }
        return ["‘claude.ai 커넥터·안 쓴 스킬 설명 빼기’는 따로 켠 설정이라 그대로 둬요. 끄려면 앱에서 끄거나 contextos slim --off를 쓰세요."]
    }

    /// What restore-settings does about these entries.
    enum ThroughRestore {
        /// Restore as recorded, with these changes in place of settings.json's.
        case kept([SettingsChange])
        /// These entries were taken out after the backup by turning it off.
        case removed([SettingsChange])
        var changes: [SettingsChange] {
            switch self { case .kept(let changes), .removed(let changes): changes }
        }
    }

    /// restore-settings when settings.json is not the backup's `after`
    /// because of these entries alone: added since (still on), or taken out
    /// since (turned off while connected, after the backup made at `date`).
    /// nil otherwise (restore refuses).
    func slimThroughRestore(current: Data?, backup: SettingsChange, date: Date) throws -> ThroughRestore? {
        guard backup.relativePath == Self.slimFile else { return nil }
        if let kept = try slimKeptThroughRestore(current: current, backup: backup) { return .kept(kept) }
        return try Self.slimRemovedThroughRestore(current: current, backup: backup, turnedOff: slimTurnedOff(since: date))
            .map(ThroughRestore.removed)
    }

    /// What turning it off took out of settings.json since `date`: the
    /// latest of its own backups, when that is a completed off made after
    /// `date`. Nothing otherwise: the same entries removed by hand are the
    /// user's edit, and restore refuses as for any other.
    private func slimTurnedOff(since date: Date) -> SlimOwnership {
        guard let off = try? transaction.latestBackup(agent: Self.slimBackupLabel, allowedPaths: [Self.slimFile, Self.slimReceiptPath]),
              off.committed, off.action == Self.slimOffAction, off.date >= date,
              let change = off.changes.first(where: { $0.relativePath == Self.slimFile }), let before = change.before,
              let gone = try? Self.slimEntriesGone(was: before, now: change.after) else { return SlimOwnership() }
        return gone
    }

    /// The entries this setting writes (`disableClaudeAiConnectors: true`,
    /// `"<skill>": "name-only"`) that `was` holds and `now` lacks.
    static func slimEntriesGone(was: Data, now: Data?) throws -> SlimOwnership {
        let wasEditor = try JSONSettingsEditor(was, file: "settings.json")
        let nowEditor = try JSONSettingsEditor(now, file: "settings.json")
        var gone = SlimOwnership()
        gone.connectors = try wasEditor.value([Slim.connectorsKey]) == Slim.trueValue && nowEditor.value([Slim.connectorsKey]) == nil
        let wasObject = object(try wasEditor.value([Slim.overridesKey])) ?? [:]
        let nowObject = object(try nowEditor.value([Slim.overridesKey])) ?? [:]
        gone.skills = wasObject.filter { $0.value as? String == Slim.nameOnly && Slim.overridable($0.key) && nowObject[$0.key] == nil }
            .keys.sorted()
        return gone
    }

    /// While on: the connection's backup recorded settings.json without these
    /// entries (or with them as they were then). When `current` is that
    /// recorded state plus only these entries, the restored file is the
    /// backup's `before` with the same entries put back, and the record is
    /// rewritten to match. Empty when the file already is that.
    private func slimKeptThroughRestore(current: Data?, backup: SettingsChange) throws -> [SettingsChange]? {
        var snapshot = SettingsSnapshot(transaction: transaction)
        guard let receipt = try slimReceipt(snapshot: &snapshot) else { return nil }
        let ours = try Self.slimOwnership(JSONSettingsEditor(current, file: "settings.json"), receipt)
        guard ours.any else { return nil }
        let strippedCurrent = try Self.slimRemoving(current, receipt: receipt)
        // No file before the connection: restored, it holds only these entries.
        let base = try backup.before.flatMap { try Self.slimRemoving($0, receipt: receipt) }
        // Bytes, as restore compares everywhere else: any other edit since,
        // even one that parses to an equal value, stops restore.
        if strippedCurrent == (try base ?? JSONSettingsEditor(nil, file: "settings.json").data) { return [] }
        guard let recorded = backup.after, strippedCurrent == (try Self.slimRemoving(recorded, receipt: receipt)) else { return nil }
        let kept = try Self.slimAdding(connectors: ours.connectors, skills: ours.skills, to: base, prior: nil, ours: SlimOwnership())
        let file = SettingsChange(relativePath: Self.slimFile, before: current, after: kept.data, permissions: backup.permissions)
        // The record first, as when turning it on.
        return [try snapshot.change(Self.slimReceiptPath, after: Self.encodeSlim(kept.receipt)), file]
    }

    /// Turned off since the backup: `current` is the backup's `after`
    /// without its `disableClaudeAiConnectors: true` and some
    /// `"<skill>": "name-only"` entries, all of which `turnedOff` (the off
    /// that ContextOS applied) took out, and nothing else changed. The
    /// restored file is the backup's `before` without the same entries, so
    /// they stay out. Empty when the file already is that. Only values this
    /// setting writes count; any other difference still stops restore.
    static func slimRemovedThroughRestore(current: Data?, backup: SettingsChange, turnedOff: SlimOwnership) throws -> [SettingsChange]? {
        guard let current, turnedOff.any else { return nil }
        func gone(from reference: Data?) throws -> SlimReceipt? {
            guard let reference else { return nil }
            let entries = try slimEntriesGone(was: reference, now: current)
            guard entries.any, !entries.connectors || turnedOff.connectors,
                  Set(entries.skills).isSubset(of: turnedOff.skills) else { return nil }
            let wasObject = object(try JSONSettingsEditor(reference, file: "settings.json").value([Slim.overridesKey])) ?? [:]
            let nowValue = try JSONSettingsEditor(current, file: "settings.json").value([Slim.overridesKey])
            let skills = entries.skills, connectors = entries.connectors
            let receipt = SlimReceipt(connectors: connectors, skills: skills,
                                      createdSkillOverrides: nowValue == nil && skills.count == wasObject.count,
                                      skillOverridesBefore: nil, skillOverridesAfter: nil, createdFile: false)
            guard current == (try slimRemoving(reference, receipt: receipt)) else { return nil }
            return receipt
        }
        if try gone(from: backup.before) != nil { return [] }
        guard let receipt = try gone(from: backup.after) else { return nil }
        let restored = try slimRemoving(backup.before, receipt: receipt)
        return [SettingsChange(relativePath: slimFile, before: current, after: restored, permissions: backup.permissions)]
    }

    // MARK: - Reading

    private func slimReceipt(snapshot: inout SettingsSnapshot) throws -> SlimReceipt? {
        guard let data = try snapshot.read(Self.slimReceiptPath) else { return nil }
        guard let receipt = try? JSONDecoder().decode(SlimReceipt.self, from: data), receipt.version == 1,
              receipt.connectors || !receipt.skills.isEmpty,
              receipt.skills.count <= 10_000, Set(receipt.skills).count == receipt.skills.count,
              receipt.skills.allSatisfy(Slim.overridable),
              !(receipt.createdSkillOverrides && receipt.skillOverridesBefore != nil) else {
            throw SettingsSafetyError.invalid("관리 기록")
        }
        return receipt
    }

    /// The record's entries `editor` still holds as written.
    static func slimOwnership(_ editor: JSONSettingsEditor, _ receipt: SlimReceipt?) throws -> SlimOwnership {
        guard let receipt else { return SlimOwnership() }
        var ours = SlimOwnership()
        let connectors = try editor.value([Slim.connectorsKey])
        // Exactly `true` as written: `1` is not what ContextOS wrote.
        ours.connectors = receipt.connectors && connectors == Slim.trueValue
        if !receipt.skills.isEmpty, let object = object(try editor.value([Slim.overridesKey])) {
            ours.skills = receipt.skills.filter { object[$0] as? String == Slim.nameOnly }
        }
        return ours
    }

    private static func object(_ data: Data?) -> [String: Any]? {
        guard let data else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func encodeSlim(_ receipt: SlimReceipt?) throws -> Data? {
        guard let receipt else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(receipt)
    }

    // MARK: - Writing

    /// `data` with the connectors key (when `connectors` and the key is
    /// absent) and `skills` that are not in the object yet. `ours`, what of
    /// `prior` `data` still holds, stays on the new record.
    static func slimAdding(connectors: Bool, skills: [String], to data: Data?, prior: SlimReceipt?,
                           ours: SlimOwnership) throws -> (data: Data, receipt: SlimReceipt?) {
        var editor = try JSONSettingsEditor(data, file: "settings.json")
        var ownsConnectors = ours.connectors
        if connectors, try editor.value([Slim.connectorsKey]) == nil {
            try editor.set([Slim.connectorsKey], to: Slim.trueValue)
            ownsConnectors = true
        }
        var owned = ours.skills
        let kept = !ours.skills.isEmpty
        var created = kept && (prior?.createdSkillOverrides ?? false)
        var before = kept ? prior?.skillOverridesBefore : nil
        var after = kept ? prior?.skillOverridesAfter : nil
        let current = try editor.value([Slim.overridesKey])
        // The object changed since it was written: exact undo is no longer known.
        if kept, current != after { after = nil; before = nil }
        if current == nil || object(current) != nil {
            let existing = object(current) ?? [:]
            let add = Array(Set(skills.filter { existing[$0] == nil && Slim.overridable($0) })).sorted()
            if !add.isEmpty {
                let value: Data
                if let current {
                    value = appendingNameOnly(add, to: current, existing: existing)
                    if !kept { before = current; after = value; created = false }
                    else if after != nil { after = value }
                } else {
                    value = renderNameOnly(add)
                    created = true; before = nil; after = value
                }
                try editor.set([Slim.overridesKey], to: value)
                owned = (owned + add).sorted()
            }
        }
        guard ownsConnectors || !owned.isEmpty else { return (editor.data, nil) }
        let createdFile = ours.any ? (prior?.createdFile ?? false) : data == nil
        return (editor.data, SlimReceipt(connectors: ownsConnectors, skills: owned, createdSkillOverrides: created,
                                         skillOverridesBefore: created ? nil : before,
                                         skillOverridesAfter: after, createdFile: createdFile))
    }

    /// `data` without the record's entries it still holds as written: the
    /// bytes apply replaced or appended are taken back exactly when the file
    /// kept that shape; otherwise only those members are removed.
    static func slimRemoving(_ data: Data?, receipt: SlimReceipt) throws -> Data? {
        guard let data else { return nil }
        var editor = try JSONSettingsEditor(data, file: "settings.json")
        let ours = try slimOwnership(editor, receipt)
        var topLevel: [String] = []
        if !ours.skills.isEmpty {
            let current = try editor.value([Slim.overridesKey])
            if let after = receipt.skillOverridesAfter, current == after,
               receipt.createdSkillOverrides || receipt.skillOverridesBefore != nil {
                if receipt.createdSkillOverrides { topLevel.append(Slim.overridesKey) }
                else { try editor.set([Slim.overridesKey], to: receipt.skillOverridesBefore) }
            } else {
                for name in ours.skills { try editor.set([Slim.overridesKey, name], to: nil) }
                if receipt.createdSkillOverrides, object(try editor.value([Slim.overridesKey]))?.isEmpty == true {
                    topLevel.append(Slim.overridesKey)
                }
            }
        }
        if ours.connectors { topLevel.append(Slim.connectorsKey) }
        // Appended members come off last-first, each exactly when it can.
        var pending = topLevel
        while let index = pending.firstIndex(where: { removingAppendedMember($0, from: editor.data) != nil }) {
            editor = try JSONSettingsEditor(removingAppendedMember(pending[index], from: editor.data), file: "settings.json")
            pending.remove(at: index)
        }
        for key in pending { try editor.set([key], to: nil) }
        return editor.data
    }

    /// A new `skillOverrides` object as a top-level member indented by two.
    static func renderNameOnly(_ names: [String]) -> Data {
        let lines = names.map { name -> String in
            let key = (try? JSONSettingsEditor.encode(name)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
            return "    \(key): \"\(Slim.nameOnly)\""
        }
        return Data(("{\n" + lines.joined(separator: ",\n") + "\n  }").utf8)
    }

    /// `object` (the bytes of an existing JSON object) with `names` added
    /// after its last member, in its own indentation; anything it cannot
    /// prove right is written as a fresh object of the same members.
    static func appendingNameOnly(_ names: [String], to object: Data, existing: [String: Any]) -> Data {
        var expected = existing
        for name in names { expected[name] = Slim.nameOnly }
        func proves(_ data: Data) -> Bool {
            guard let parsed = (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary else { return false }
            return parsed.isEqual(to: expected) && (try? JSONSettingsEditor(data, file: "settings.json")) != nil
        }
        let bytes = [UInt8](object)
        if !existing.isEmpty, let close = bytes.lastIndex(of: 125),
           let last = bytes[..<close].lastIndex(where: { ![9, 10, 13, 32].contains($0) }),
           let open = bytes.firstIndex(of: 123), let firstKey = bytes[(open + 1)...].firstIndex(of: 34) {
            let lead = bytes[(open + 1)..<firstKey]
            let separator: String
            if let newline = lead.lastIndex(of: 10) {
                separator = ",\n" + String(decoding: bytes[(newline + 1)..<firstKey], as: UTF8.self)
            } else { separator = ", " }
            var insertion = ""
            for name in names {
                guard let key = try? JSONSettingsEditor.encode(name) else { continue }
                insertion += separator + String(decoding: key, as: UTF8.self) + ": \"\(Slim.nameOnly)\""
            }
            let candidate = Data(bytes[...last] + Array(insertion.utf8) + bytes[(last + 1)...])
            if proves(candidate) { return candidate }
        }
        let fresh = (try? JSONSerialization.data(withJSONObject: expected, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? object
        return fresh
    }

    /// `data` as it was before `JSONSettingsEditor.set` appended `key` as the
    /// last member of the top-level object, byte for byte; nil when the file
    /// no longer has that shape (then removing the member is the fallback).
    /// Proven by appending it again and getting `data` back.
    static func removingAppendedMember(_ key: String, from data: Data) -> Data? {
        guard let editor = try? JSONSettingsEditor(data, file: "settings.json"),
              let value = try? editor.value([key]), let name = try? JSONSettingsEditor.encode(key) else { return nil }
        let bytes = [UInt8](data)
        guard let close = bytes.lastIndex(where: { ![9, 10, 13, 32].contains($0) }), bytes[close] == 125 else { return nil }
        for separator in [",\n  ", "\n  "] {
            let appended = [UInt8](separator.utf8) + [UInt8](name) + [UInt8](": ".utf8) + [UInt8](value) + [10]
            guard close >= appended.count, Array(bytes[(close - appended.count)..<close]) == appended else { continue }
            let candidate = Data(bytes[..<(close - appended.count)] + bytes[close...])
            guard var check = try? JSONSettingsEditor(candidate, file: "settings.json"),
                  (try? check.value([key])) == .some(nil),
                  (try? check.set([key], to: value)) != nil, check.data == data else { continue }
            return candidate
        }
        return nil
    }
}
