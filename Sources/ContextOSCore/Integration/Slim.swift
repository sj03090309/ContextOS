import Foundation

/// "claude.ai 커넥터·안 쓴 스킬 설명 빼기" for Claude Code: entries in
/// `~/.claude/settings.json` (user scope) that shrink what every request of
/// every main and subagent thread carries. Off unless the user turns it on
/// (`contextos slim`, or the switch on the app's connections page).
///
/// - `"disableClaudeAiConnectors": true` drops the claude.ai connectors
///   (their deferred tool names, server instructions and MCP-served skills).
///   It does not touch servers passed with `--mcp-config`, and the Claude
///   desktop app's own connectors may not be affected. All of it sits in
///   `SlimConnectors`, so the mechanism can be swapped in one place.
/// - `"skillOverrides": {"<name>": "name-only"}` for skills that were offered
///   and not used in the last N days: the listing keeps the name and drops the
///   description; the skill can still be called by name. It does not apply to
///   marketplace plugin skills (`plugin:skill`) or MCP-served skills, so only
///   names without a prefix and `anthropic-skills:*` are chosen. Skills only
///   the user may start (their description says so) are never chosen.
/// - `"enabledPlugins": {"<name>@synced": false}` for claude.ai plugins that
///   Claude Code syncs into `~/.claude/plugins/synced` when none of their
///   skills, agents, MCP resources or MCP tools was used in the window, and
///   they bring no agents, commands or hooks.
/// - `"permissions": {"deny": [...]}` for the plugin-suggestion tools the
///   desktop app's sessions load (`Slim.suggestionTools`) when none was
///   called in the window and the user's permissions do not name it yet.
///   A denied tool is not offered to the model at all.
///   Both only when the transcripts cover the window (`slimCoverageGap`).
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
    public static let pluginsKey = "enabledPlugins"
    public static let permissionsKey = "permissions"
    public static let denyKey = "deny"
    /// How many days Claude Code keeps transcripts (it deletes older ones).
    public static let cleanupKey = "cleanupPeriodDays"
    public static let nameOnly = "name-only"
    /// `enabledPlugins` keys of plugins synced from claude.ai.
    public static let syncedSuffix = "@synced"
    /// Tools Claude Code adds to sessions the desktop app starts, to suggest
    /// plugins and skills. Denied, they are not offered at all.
    public static let suggestionTools = ["SuggestPluginInstall", "SearchPlugins", "SuggestSkills"]
    /// The connectors key's value as ContextOS writes it.
    static let trueValue = Data("true".utf8)
    /// A synced plugin's `enabledPlugins` value as ContextOS writes it.
    static let falseValue = Data("false".utf8)
    public static let defaultDays = 30
    public static let dayRange = 1...365

    public struct State: Equatable, Sendable {
        /// `disableClaudeAiConnectors: true` that ContextOS wrote, still as written.
        public var connectorsOff = false
        /// Skills ContextOS set to name-only, still as written.
        public var skills: [String] = []
        /// Synced plugins ContextOS turned off, still as written.
        public var plugins: [String] = []
        /// Suggestion tools ContextOS denied, still listed.
        public var tools: [String] = []
        /// The connectors key someone else set (its JSON text). Never changed.
        public var userConnectors: String?
        public var isOn: Bool { connectorsOff || !skills.isEmpty || !plugins.isEmpty || !tools.isEmpty }
        public init(connectorsOff: Bool = false, skills: [String] = [], plugins: [String] = [], tools: [String] = [],
                    userConnectors: String? = nil) {
            self.connectorsOff = connectorsOff
            self.skills = skills
            self.plugins = plugins
            self.tools = tools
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

    /// A plugin or skill folder name as ContextOS will write or match it.
    static func plainName(_ name: String) -> Bool {
        (1...64).contains(name.count) && !name.hasPrefix(".")
            && name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)) }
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

    /// Synced plugins with no use in the window: no skill of theirs used
    /// (`<plugin>:<skill>`, the plugin's name, or one of its skill names
    /// alone), no agent of theirs run (`<plugin>:<agent>`), no MCP resource
    /// read from `plugin:<plugin>:<server>` and no tool called under
    /// `mcp__plugin_<plugin>_`, compared with every character but letters and
    /// digits taken as `_`, so in doubt a plugin stays on. Never a plugin
    /// with agents, commands or hooks, nor one `enabledPlugins` already names.
    static func selectPlugins(_ synced: [SyncedPlugin], used: Set<String>, toolCalls: [String: Int], existing: Set<String>,
                              agents: Set<String> = [], servers: Set<String> = []) -> [String] {
        let names = Set(used.map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 })
        let tools = toolCalls.keys.map(toolKey)
        return synced.filter { plugin in
            let prefix = toolKey("mcp__plugin_" + plugin.name + "_")
            return plainName(plugin.name) && !plugin.unseenUse && !existing.contains(plugin.name + syncedSuffix)
                && !names.contains { $0 == plugin.name || $0.hasPrefix(plugin.name + ":") || plugin.skills.contains($0) }
                && !agents.contains { $0 == plugin.name || $0.hasPrefix(plugin.name + ":") }
                && !servers.contains { $0 == "plugin:" + plugin.name || $0.hasPrefix("plugin:" + plugin.name + ":") }
                && !tools.contains { $0.hasPrefix(prefix) }
                && !names.contains { toolKey($0).hasPrefix(prefix) }
        }.map(\.name).sorted()
    }

    static func toolKey(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.map { $0.isASCII && CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" })
    }

    /// Suggestion tools never called in the window and not named by any
    /// `allow`, `deny` or `ask` rule (`Tool` or `Tool(...)`), in their order.
    static func selectTools(toolCalls: [String: Int], permissions: [String: Any]) -> [String] {
        let rules = ["allow", "deny", "ask"].flatMap { (permissions[$0] as? [Any] ?? []).compactMap { $0 as? String } }
        return suggestionTools.filter { tool in
            (toolCalls[tool] ?? 0) == 0 && !rules.contains { $0 == tool || $0.hasPrefix(tool + "(") }
        }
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

/// The claude.ai connectors part, all of it: how they are turned off (today
/// one top-level key, `true`), how ContextOS's value is told from the user's,
/// and what off takes out. Swapping the mechanism means changing only this.
enum SlimConnectors {
    /// Top-level members off takes out when ContextOS's value is still there.
    static let keys = [Slim.connectorsKey]

    /// The value someone set, whoever it was; nil when absent.
    static func value(_ editor: JSONSettingsEditor) throws -> Data? {
        try editor.value([Slim.connectorsKey])
    }

    /// Exactly what ContextOS writes: `1` is not it.
    static func asWritten(_ editor: JSONSettingsEditor) throws -> Bool {
        try value(editor) == Slim.trueValue
    }

    /// Turns them off unless the key is there already (anyone's value stays).
    /// True when it wrote.
    static func turnOff(_ editor: inout JSONSettingsEditor) throws -> Bool {
        guard try value(editor) == nil else { return false }
        try editor.set([Slim.connectorsKey], to: Slim.trueValue)
        return true
    }

    /// ContextOS's value is in `was` and gone from `now`.
    static func gone(was: JSONSettingsEditor, now: JSONSettingsEditor) throws -> Bool {
        try asWritten(was) && value(now) == nil
    }
}

/// The three lists of entries this setting adds, each inside one top-level
/// container: members of `skillOverrides` and `enabledPlugins`, strings in
/// `permissions.deny`.
enum SlimList: CaseIterable {
    case skills, plugins, tools
    var top: String {
        switch self {
        case .skills: Slim.overridesKey
        case .plugins: Slim.pluginsKey
        case .tools: Slim.permissionsKey
        }
    }
    /// The member's key for `name` (skills, plugins).
    func key(_ name: String) -> String { self == .plugins ? name + Slim.syncedSuffix : name }
    func valid(_ name: String) -> Bool {
        switch self {
        case .skills: Slim.overridable(name)
        case .plugins: Slim.plainName(name)
        case .tools: Slim.suggestionTools.contains(name)
        }
    }
}

/// What ContextOS added to one container. `after` is the container's bytes
/// as written (nil once that is no longer known), `before` the bytes it
/// replaced (nil when ContextOS created the container). `createdInner`
/// (tools): `deny` was created inside a `permissions` that was there.
struct SlimPart: Codable, Equatable {
    var names: [String]
    var created: Bool
    var createdInner = false
    var before: Data?
    var after: Data?
}

/// What ContextOS wrote. The skill fields are kept flat as the first
/// version wrote them; `plugins` and `tools` are absent in older records.
/// Version 2 when it has `plugins` or `tools`: a binary that knows only
/// version 1 then refuses the record instead of reading it without them
/// (and leaving those entries in settings.json for good).
struct SlimReceipt: Codable, Equatable {
    static let versions = 1...2
    var version = 1
    var connectors: Bool
    var skills: [String]
    var createdSkillOverrides: Bool
    var skillOverridesBefore: Data?
    var skillOverridesAfter: Data?
    var createdFile: Bool
    var plugins: SlimPart? = nil
    var tools: SlimPart? = nil

    func part(_ list: SlimList) -> SlimPart? {
        switch list {
        case .skills:
            skills.isEmpty ? nil : SlimPart(names: skills, created: createdSkillOverrides,
                                            before: skillOverridesBefore, after: skillOverridesAfter)
        case .plugins: plugins
        case .tools: tools
        }
    }

    mutating func setPart(_ list: SlimList, _ part: SlimPart?) {
        let part = part?.names.isEmpty == false ? part : nil
        switch list {
        case .skills:
            skills = part?.names ?? []
            createdSkillOverrides = part?.created ?? false
            skillOverridesBefore = part?.before
            skillOverridesAfter = part?.after
        case .plugins: plugins = part
        case .tools: tools = part
        }
    }

    var any: Bool { connectors || SlimList.allCases.contains { part($0) != nil } }
    /// The version this record needs.
    var neededVersion: Int { plugins != nil || tools != nil ? 2 : 1 }
}

/// What of a record a file still holds as written.
struct SlimOwnership: Equatable {
    var connectors = false
    var skills: [String] = []
    var plugins: [String] = []
    var tools: [String] = []
    var any: Bool { connectors || !skills.isEmpty || !plugins.isEmpty || !tools.isEmpty }
    func union(_ other: SlimOwnership) -> SlimOwnership {
        var result = self
        result.connectors = connectors || other.connectors
        for list in SlimList.allCases { result[list] += other[list].filter { !result[list].contains($0) } }
        return result
    }
    func subtracting(_ other: SlimOwnership) -> SlimOwnership {
        var result = self
        result.connectors = connectors && !other.connectors
        for list in SlimList.allCases { result[list].removeAll(where: other[list].contains) }
        return result
    }
    subscript(list: SlimList) -> [String] {
        get {
            switch list {
            case .skills: skills
            case .plugins: plugins
            case .tools: tools
            }
        }
        set {
            switch list {
            case .skills: skills = newValue
            case .plugins: plugins = newValue
            case .tools: tools = newValue
            }
        }
    }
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
        var state = Slim.State(connectorsOff: ours.connectors, skills: ours.skills, plugins: ours.plugins, tools: ours.tools)
        if !ours.connectors, let value = try SlimConnectors.value(editor) {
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
            if !ours.plugins.isEmpty { parts.append("동기화 플러그인 \(ours.plugins.count)개 다시 켜기(\(Slim.shortList(ours.plugins)))") }
            if !ours.tools.isEmpty { parts.append("플러그인 추천 도구 \(ours.tools.count)개 되돌리기") }
            return done([try snapshot.change(Self.slimFile, after: after),
                         try snapshot.change(Self.slimReceiptPath, after: nil)],
                        ["ContextOS가 넣은 것만 되돌려요: " + parts.joined(separator: ", ") + ".", Self.appliesNote],
                        summary: Self.slimSummary(on: false, connectors: ours.connectors, skills: ours.skills.count,
                                                  plugins: ours.plugins.count, tools: ours.tools.count))
        }

        var warnings: [String] = []
        // Connectors.
        let connectorsValue = try SlimConnectors.value(editor)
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
        } else if usage.truncatedFiles {
            // Unread transcripts may hold a use: in doubt a skill keeps its text.
            // (Too many tool names leaves skill uses complete: they are not capped.)
            warnings.append("최근 \(days)일 기록 파일이 너무 많아(\(maxFiles)개 넘음) 다 읽지 못해 스킬은 그대로 둬요. 기간을 줄여 다시 해 보세요.")
        } else if usage.unread {
            warnings.append("\(Self.slimUnreadReason(days)) 스킬은 그대로 둬요.")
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
        // Synced plugins and suggestion tools: only when the transcripts
        // cover the whole window and every one of them was read, so a use is
        // never missed.
        var plugins: [String] = [], tools: [String] = []
        let gap = Self.slimCoverageGap(usage, days: days, maxFiles: maxFiles,
                                       cleanupDays: try editor.value([Slim.cleanupKey]))
        if let gap {
            warnings.append(gap + " 동기화 플러그인과 플러그인 추천 도구는 그대로 둬요.")
        }
        let evidence = gap == nil
        let synced = SyncedPlugins.list(home: home)
        let enabled = try editor.value([Slim.pluginsKey])
        if !synced.isEmpty, evidence {
            if enabled != nil, Self.object(enabled) == nil {
                warnings.append("settings.json의 \(Slim.pluginsKey)가 객체가 아니어서 동기화 플러그인은 그대로 둬요.")
            } else {
                plugins = Slim.selectPlugins(synced, used: usage.used, toolCalls: usage.toolCalls,
                                             existing: Set((Self.object(enabled) ?? [:]).keys),
                                             agents: usage.agents, servers: usage.resourceServers)
                if !plugins.isEmpty {
                    warnings.append("안 쓰는 claude.ai 동기화 플러그인 \(plugins.count)개를 꺼요(\(days)일 동안 안 씀): \(Slim.shortList(plugins))")
                }
            }
        }
        if evidence {
            let permissions = try editor.value([Slim.permissionsKey])
            if let rules = Self.permissionRules(permissions) {
                tools = Slim.selectTools(toolCalls: usage.toolCalls, permissions: rules)
                if !tools.isEmpty {
                    warnings.append("데스크톱 앱의 플러그인 추천 도구 \(tools.count)개를 빼요(\(days)일 동안 안 씀): \(tools.joined(separator: ", "))")
                }
            } else {
                warnings.append("settings.json의 \(Slim.permissionsKey) 형식이 예상과 달라 플러그인 추천 도구는 그대로 둬요.")
            }
        }
        let added = try Self.slimAdding(connectors: true, skills: chosen, plugins: plugins, tools: tools,
                                        to: data, prior: receipt, ours: ours)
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
        func fresh(_ list: SlimList) -> Int { (added.receipt?.part(list)?.names ?? []).filter { !ours[list].contains($0) }.count }
        return done([try snapshot.change(Self.slimReceiptPath, after: Self.encodeSlim(added.receipt)), settingsChange], warnings,
                    summary: Self.slimSummary(on: true, connectors: turnsConnectorsOff, skills: fresh(.skills),
                                              plugins: fresh(.plugins), tools: fresh(.tools)))
    }

    /// Why the transcripts may miss a use of a plugin or suggestion tool in
    /// the window (the start of a sentence); nil when they cover it: every
    /// file of the window read and every tool name counted, at least one,
    /// Claude Code keeping transcripts at least `days` (`cleanupPeriodDays`
    /// when a number, its default 30 days when absent) and a transcript older
    /// than the window still on disk.
    static func slimCoverageGap(_ usage: SlimUsage, days: Int, maxFiles: Int, cleanupDays: Data?) -> String? {
        if usage.truncatedFiles { return "최근 \(days)일 기록 파일이 너무 많아(\(maxFiles)개 넘음) 다 읽지 못해" }
        if usage.unread { return slimUnreadReason(days) }
        if usage.truncatedNames { return "최근 \(days)일 기록의 도구 이름이 너무 많아(\(SlimUsageScanner.maxToolNames)개 넘음) 다 세지 못해" }
        if usage.transcripts == 0 { return "최근 \(days)일 Claude Code 기록이 없어" }
        if let kept = cleanupNumber(cleanupDays), kept < Double(days) {
            let shown = kept == kept.rounded() && abs(kept) < 1e9 ? String(Int(kept)) : String(kept)
            return "대화 기록이 최근 \(days)일을 다 덮지 않아(\(Slim.cleanupKey) \(shown)일)"
        }
        if cleanupDays == nil, defaultCleanupDays < days {
            return "대화 기록이 최근 \(days)일을 다 덮지 않아(\(Slim.cleanupKey) 기본 \(defaultCleanupDays)일)"
        }
        if !usage.olderSeen { return "대화 기록이 최근 \(days)일을 다 덮지 않아(\(days)일보다 오래된 기록 파일이 없음)" }
        return nil
    }

    private static func slimUnreadReason(_ days: Int) -> String {
        "최근 \(days)일 기록 중 읽지 못한 것이 있어(권한이 없거나 한 줄이 너무 긺)"
    }

    /// How long Claude Code keeps transcripts when `cleanupPeriodDays` is absent.
    static let defaultCleanupDays = 30

    /// `cleanupPeriodDays` when its value is a JSON number.
    static func cleanupNumber(_ value: Data?) -> Double? {
        guard let value, let text = String(data: value, encoding: .utf8),
              let first = text.first, first == "-" || first.isASCII && first.isNumber else { return nil }
        return Double(text)
    }

    /// `permissions` as rules to read: an empty set when absent, nil when it
    /// or one of its rule lists has a shape this setting does not touch.
    static func permissionRules(_ value: Data?) -> [String: Any]? {
        guard let value else { return [:] }
        guard let rules = object(value) else { return nil }
        for key in ["allow", "deny", "ask"] where rules[key] != nil && !(rules[key] is [Any]) { return nil }
        return rules
    }

    /// What applying changes, for the notice after it: only what really
    /// changes (a connectors key the user set stays as it is).
    static func slimSummary(on: Bool, connectors: Bool, skills: Int, plugins: Int = 0, tools: Int = 0) -> String? {
        var parts: [(and: String, end: String)] = []
        if connectors {
            parts.append(on ? ("claude.ai 커넥터를 끄고", "claude.ai 커넥터를 껐어요")
                            : ("claude.ai 커넥터를 다시 켜고", "claude.ai 커넥터를 다시 켰어요"))
        }
        if skills > 0 {
            parts.append(on ? ("스킬 \(skills)개 설명을 빼고", "스킬 \(skills)개 설명을 뺐어요")
                            : ("스킬 \(skills)개 설명을 되살리고", "스킬 \(skills)개 설명을 되살렸어요"))
        }
        if plugins > 0 {
            parts.append(on ? ("동기화 플러그인 \(plugins)개를 끄고", "동기화 플러그인 \(plugins)개를 껐어요")
                            : ("동기화 플러그인 \(plugins)개를 다시 켜고", "동기화 플러그인 \(plugins)개를 다시 켰어요"))
        }
        if tools > 0 {
            parts.append(on ? ("플러그인 추천 도구 \(tools)개를 빼고", "플러그인 추천 도구 \(tools)개를 뺐어요")
                            : ("플러그인 추천 도구 \(tools)개를 되돌리고", "플러그인 추천 도구 \(tools)개를 되돌렸어요"))
        }
        guard let last = parts.last else { return nil }
        return (parts.dropLast().map(\.and) + [last.end]).joined(separator: " ")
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
        let turnedOff = slimTurnedOff(since: date)
        if let kept = try slimKeptThroughRestore(current: current, backup: backup, turnedOff: turnedOff) { return .kept(kept) }
        return try Self.slimRemovedThroughRestore(current: current, backup: backup, turnedOff: turnedOff)
            .map(ThroughRestore.removed)
    }

    /// What turning it off took out of settings.json since `date` and no
    /// later apply put back, from its own completed backups. Entries removed
    /// by hand are the user's edit, and restore refuses as for any other.
    private func slimTurnedOff(since date: Date) -> SlimOwnership {
        var gone = SlimOwnership()
        for backup in (try? transaction.completedBackups(agent: Self.slimBackupLabel, since: date)) ?? [] {
            guard Set(backup.changes.map(\.relativePath)).isSubset(of: [Self.slimFile, Self.slimReceiptPath]),
                  let change = backup.changes.first(where: { $0.relativePath == Self.slimFile }) else { continue }
            if backup.action == Self.slimOffAction, let before = change.before,
               let taken = try? Self.slimEntriesGone(was: before, now: change.after) {
                gone = gone.union(taken)
            } else if backup.action == Self.slimAction, let after = change.after,
                      let added = try? Self.slimEntriesGone(was: after, now: change.before) {
                gone = gone.subtracting(added)
            }
        }
        return gone
    }

    /// The entries this setting writes (connectors off, `"<skill>":
    /// "name-only"`, `"<plugin>@synced": false`, a suggestion tool in
    /// `permissions.deny`) that `was` holds and `now` lacks.
    static func slimEntriesGone(was: Data, now: Data?) throws -> SlimOwnership {
        let wasEditor = try JSONSettingsEditor(was, file: "settings.json")
        let nowEditor = try JSONSettingsEditor(now, file: "settings.json")
        var gone = SlimOwnership()
        gone.connectors = try SlimConnectors.gone(was: wasEditor, now: nowEditor)
        let wasObject = object(try wasEditor.value([Slim.overridesKey])) ?? [:]
        let nowObject = object(try nowEditor.value([Slim.overridesKey])) ?? [:]
        gone.skills = wasObject.filter { $0.value as? String == Slim.nameOnly && Slim.overridable($0.key) && nowObject[$0.key] == nil }
            .keys.sorted()
        let wasPlugins = object(try wasEditor.value([Slim.pluginsKey])) ?? [:]
        let nowPlugins = object(try nowEditor.value([Slim.pluginsKey])) ?? [:]
        gone.plugins = try wasPlugins.keys.filter { $0.hasSuffix(Slim.syncedSuffix) && nowPlugins[$0] == nil }
            .filter { try wasEditor.value([Slim.pluginsKey, $0]) == Slim.falseValue }
            .map { String($0.dropLast(Slim.syncedSuffix.count)) }.filter(Slim.plainName).sorted()
        let wasDeny = denyRules(try wasEditor.value([Slim.permissionsKey])) ?? []
        let nowDeny = denyRules(try nowEditor.value([Slim.permissionsKey])) ?? []
        gone.tools = Slim.suggestionTools.filter { wasDeny.contains($0) && !nowDeny.contains($0) }
        return gone
    }

    /// While on: the connection's backup recorded settings.json without these
    /// entries (or with them as they were then). When `current` is that
    /// recorded state plus only these entries, the restored file is the
    /// backup's `before` with the same entries put back, and the record is
    /// rewritten to match. Empty when the file already is that.
    private func slimKeptThroughRestore(current: Data?, backup: SettingsChange, turnedOff: SlimOwnership) throws -> [SettingsChange]? {
        var snapshot = SettingsSnapshot(transaction: transaction)
        guard let receipt = try slimReceipt(snapshot: &snapshot) else { return nil }
        let ours = try Self.slimOwnership(JSONSettingsEditor(current, file: "settings.json"), receipt)
        guard ours.any else { return nil }
        let strippedCurrent = try Self.slimRemoving(current, receipt: receipt)
        // No file before the connection: restored, it holds only these entries.
        var base = try backup.before.flatMap { try Self.slimRemoving($0, receipt: receipt) }
        // Bytes, as restore compares everywhere else: any other edit since,
        // even one that parses to an equal value, stops restore.
        if strippedCurrent == (try base ?? JSONSettingsEditor(nil, file: "settings.json").data) { return [] }
        guard let recorded = backup.after else { return nil }
        if strippedCurrent != (try Self.slimRemoving(recorded, receipt: receipt)) {
            // Turned off and on again with fewer entries since: the ones an
            // off took out stay out, the present ones are put back below.
            guard let removed = try Self.slimRemovedThroughRestore(current: strippedCurrent, backup: backup,
                                                                   turnedOff: turnedOff.union(ours)) else { return nil }
            guard let file = removed.first else { return [] }
            base = file.after
        }
        let kept = try Self.slimAdding(connectors: ours.connectors, skills: ours.skills, plugins: ours.plugins, tools: ours.tools,
                                       to: base, prior: nil, ours: SlimOwnership())
        let file = SettingsChange(relativePath: Self.slimFile, before: current, after: kept.data, permissions: backup.permissions)
        // The record first, as when turning it on.
        return [try snapshot.change(Self.slimReceiptPath, after: Self.encodeSlim(kept.receipt)), file]
    }

    /// Turned off since the backup: `current` is the backup's `after`
    /// without some of the entries this setting writes, all of which
    /// `turnedOff` (the off that ContextOS applied) took out, and nothing
    /// else changed. The restored file is the backup's `before` without the
    /// same entries, so they stay out. Empty when the file already is that.
    /// Only values this setting writes count; any other difference still
    /// stops restore.
    static func slimRemovedThroughRestore(current: Data?, backup: SettingsChange, turnedOff: SlimOwnership) throws -> [SettingsChange]? {
        guard let current, turnedOff.any else { return nil }
        func gone(from reference: Data?) throws -> SlimReceipt? {
            guard let reference else { return nil }
            let entries = try slimEntriesGone(was: reference, now: current)
            guard entries.any, !entries.connectors || turnedOff.connectors,
                  SlimList.allCases.allSatisfy({ Set(entries[$0]).isSubset(of: turnedOff[$0]) }) else { return nil }
            let was = try JSONSettingsEditor(reference, file: "settings.json")
            let now = try JSONSettingsEditor(current, file: "settings.json")
            var receipt = SlimReceipt(connectors: entries.connectors, skills: [], createdSkillOverrides: false,
                                      skillOverridesBefore: nil, skillOverridesAfter: nil, createdFile: false)
            for list in SlimList.allCases {
                let names = entries[list]
                let wasValue = try was.value([list.top]), nowValue = try now.value([list.top])
                var part = SlimPart(names: names, created: false)
                if list == .tools {
                    let wasDeny = denyRules(wasValue) ?? []
                    let onlyOurs = wasDeny.count == names.count
                    part.created = nowValue == nil && onlyOurs && object(wasValue)?.count == 1
                    part.createdInner = nowValue != nil && object(nowValue)?[Slim.denyKey] == nil && onlyOurs
                } else {
                    part.created = nowValue == nil && names.count == (object(wasValue) ?? [:]).count
                }
                receipt.setPart(list, part)
            }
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
        guard let receipt = try? JSONDecoder().decode(SlimReceipt.self, from: data), SlimReceipt.versions.contains(receipt.version),
              receipt.any,
              !(receipt.createdSkillOverrides && receipt.skillOverridesBefore != nil),
              SlimList.allCases.allSatisfy({ list in
                  guard let part = receipt.part(list) else { return true }
                  return part.names.count <= 10_000 && Set(part.names).count == part.names.count
                      && part.names.allSatisfy(list.valid) && !(part.created && part.before != nil)
              }),
              receipt.plugins?.names.isEmpty != true, receipt.tools?.names.isEmpty != true else {
            throw SettingsSafetyError.invalid("관리 기록")
        }
        return receipt
    }

    /// The record's entries `editor` still holds as written.
    static func slimOwnership(_ editor: JSONSettingsEditor, _ receipt: SlimReceipt?) throws -> SlimOwnership {
        guard let receipt else { return SlimOwnership() }
        var ours = SlimOwnership()
        ours.connectors = try receipt.connectors && SlimConnectors.asWritten(editor)
        for list in SlimList.allCases {
            ours[list] = try owned(list, editor, receipt.part(list)?.names ?? [])
        }
        return ours
    }

    /// `names` whose entry `editor` holds as ContextOS writes it.
    private static func owned(_ list: SlimList, _ editor: JSONSettingsEditor, _ names: [String]) throws -> [String] {
        guard !names.isEmpty else { return [] }
        let container = try editor.value([list.top])
        switch list {
        case .skills:
            guard let object = object(container) else { return [] }
            return names.filter { object[$0] as? String == Slim.nameOnly }
        case .plugins:
            // Exactly `false` as written: `0` is not what ContextOS wrote.
            guard object(container) != nil else { return [] }
            return try names.filter { try editor.value([list.top, list.key($0)]) == Slim.falseValue }
        case .tools:
            let deny = Set(denyRules(container) ?? [])
            return names.filter(deny.contains)
        }
    }

    private static func object(_ data: Data?) -> [String: Any]? {
        guard let data else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The string rules of `permissions.deny`; nil when it is not a list.
    private static func denyRules(_ permissions: Data?) -> [String]? {
        guard let deny = object(permissions)?[Slim.denyKey] as? [Any] else { return nil }
        return deny.compactMap { $0 as? String }
    }

    private static func encodeSlim(_ receipt: SlimReceipt?) throws -> Data? {
        guard var receipt else { return nil }
        receipt.version = receipt.neededVersion
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(receipt)
    }

    // MARK: - Writing

    /// `data` with the connectors turned off (when `connectors` and the key
    /// is absent) and the entries of each list that are not there yet.
    /// `ours`, what of `prior` `data` still holds, stays on the new record.
    static func slimAdding(connectors: Bool, skills: [String], plugins: [String] = [], tools: [String] = [],
                           to data: Data?, prior: SlimReceipt?, ours: SlimOwnership) throws -> (data: Data, receipt: SlimReceipt?) {
        var editor = try JSONSettingsEditor(data, file: "settings.json")
        var receipt = SlimReceipt(connectors: ours.connectors, skills: [], createdSkillOverrides: false,
                                  skillOverridesBefore: nil, skillOverridesAfter: nil, createdFile: false)
        if connectors, try SlimConnectors.turnOff(&editor) { receipt.connectors = true }
        for (list, names) in [(SlimList.skills, skills), (.plugins, plugins), (.tools, tools)] {
            receipt.setPart(list, try addingPart(list, names, editor: &editor, prior: prior?.part(list), ours: ours[list]))
        }
        guard receipt.any else { return (editor.data, nil) }
        receipt.createdFile = ours.any ? (prior?.createdFile ?? false) : data == nil
        return (editor.data, receipt)
    }

    /// One list's entries added to its container; the record of what this
    /// list now owns (`ours` and what was added), nil when nothing.
    private static func addingPart(_ list: SlimList, _ names: [String], editor: inout JSONSettingsEditor,
                                   prior: SlimPart?, ours: [String]) throws -> SlimPart? {
        var owned = ours
        let kept = !ours.isEmpty
        var created = kept && (prior?.created ?? false)
        var inner = kept && (prior?.createdInner ?? false)
        var before = kept ? prior?.before : nil
        var after = kept ? prior?.after : nil
        let current = try editor.value([list.top])
        // The container changed since it was written: exact undo is no longer known.
        if kept, current != after { after = nil; before = nil }
        if let result = adding(list, names, to: current) {
            if let current {
                if !kept { before = current; after = result.value; created = false; inner = result.createdInner }
                else if after != nil { after = result.value }
            } else {
                created = true; inner = false; before = nil; after = result.value
            }
            try editor.set([list.top], to: result.value)
            owned = list == .tools ? owned + result.added : (owned + result.added).sorted()
        }
        guard !owned.isEmpty else { return nil }
        return SlimPart(names: owned, created: created, createdInner: inner, before: created ? nil : before, after: after)
    }

    /// The container `current` (nil when absent) with the entries of `names`
    /// it lacks; nil when there are none or it has a shape not to touch.
    static func adding(_ list: SlimList, _ names: [String], to current: Data?) -> (value: Data, added: [String], createdInner: Bool)? {
        if current != nil, object(current) == nil { return nil }
        let existing = object(current) ?? [:]
        switch list {
        case .skills:
            let add = Array(Set(names.filter { existing[$0] == nil && Slim.overridable($0) })).sorted()
            guard !add.isEmpty else { return nil }
            return (current.map { appendingNameOnly(add, to: $0, existing: existing) } ?? renderNameOnly(add), add, false)
        case .plugins:
            let add = Array(Set(names.filter { existing[list.key($0)] == nil && Slim.plainName($0) })).sorted()
            guard !add.isEmpty else { return nil }
            let members = add.map { encodedString(list.key($0)) + ": false" }
            guard let current else { return (renderMembers(members), add, false) }
            var expected = existing
            for name in add { expected[list.key(name)] = false }
            return (appendingItems(members, to: current, expected: expected), add, false)
        case .tools:
            guard let rules = permissionRules(current) else { return nil }
            let deny = (rules[Slim.denyKey] as? [Any]) ?? []
            let listed = Set(deny.compactMap { $0 as? String })
            var add: [String] = []
            for name in names where list.valid(name) && !listed.contains(name) && !add.contains(name) { add.append(name) }
            guard !add.isEmpty else { return nil }
            let strings = add.map(encodedString)
            guard let current else {
                let lines = strings.map { "      " + $0 }.joined(separator: ",\n")
                return (Data("{\n    \"\(Slim.denyKey)\": [\n\(lines)\n    ]\n  }".utf8), add, false)
            }
            guard rules[Slim.denyKey] != nil else {
                var expected = existing
                expected[Slim.denyKey] = add
                let member = encodedString(Slim.denyKey) + ": [" + strings.joined(separator: ", ") + "]"
                return (appendingItems([member], to: current, expected: expected), add, true)
            }
            guard var inner = try? JSONSettingsEditor(current, file: "settings.json"),
                  let denyBytes = try? inner.value([Slim.denyKey]) else { return nil }
            let newDeny = appendingItems(strings, to: denyBytes, expected: deny + add.map { $0 as Any })
            guard (try? inner.set([Slim.denyKey], to: newDeny)) != nil else { return nil }
            return (inner.data, add, false)
        }
    }

    /// `data` without the record's entries it still holds as written: the
    /// bytes apply replaced or appended are taken back exactly when the file
    /// kept that shape; otherwise only those entries are removed.
    static func slimRemoving(_ data: Data?, receipt: SlimReceipt) throws -> Data? {
        guard let data else { return nil }
        var editor = try JSONSettingsEditor(data, file: "settings.json")
        let ours = try slimOwnership(editor, receipt)
        var topLevel: [String] = []
        for list in SlimList.allCases {
            guard let part = receipt.part(list), !ours[list].isEmpty else { continue }
            let current = try editor.value([list.top])
            if let after = part.after, current == after, part.created || part.before != nil {
                if part.created { topLevel.append(list.top) } else { try editor.set([list.top], to: part.before) }
            } else if try removingEntries(list, ours[list], part: part, editor: &editor) {
                topLevel.append(list.top)
            }
        }
        if ours.connectors { topLevel += SlimConnectors.keys }
        // Appended members come off last-first, each exactly when it can.
        var pending = topLevel
        while let index = pending.firstIndex(where: { removingAppendedMember($0, from: editor.data) != nil }) {
            editor = try JSONSettingsEditor(removingAppendedMember(pending[index], from: editor.data), file: "settings.json")
            pending.remove(at: index)
        }
        for key in pending { try editor.set([key], to: nil) }
        return editor.data
    }

    /// Takes `names` out of the list's container one by one. True when the
    /// container is ContextOS's and is left empty (then it goes too).
    private static func removingEntries(_ list: SlimList, _ names: [String], part: SlimPart,
                                        editor: inout JSONSettingsEditor) throws -> Bool {
        if list == .tools {
            guard let deny = try editor.value([list.top, Slim.denyKey]) else { return false }
            let left = removingStrings(names, from: deny)
            let empty = ((try? JSONSerialization.jsonObject(with: left)) as? [Any])?.isEmpty == true
            if empty, part.created || part.createdInner {
                try editor.set([list.top, Slim.denyKey], to: nil)
            } else {
                try editor.set([list.top, Slim.denyKey], to: left)
            }
        } else {
            for name in names { try editor.set([list.top, list.key(name)], to: nil) }
        }
        let container = try editor.value([list.top])
        return part.created && object(container)?.isEmpty == true
    }

    /// A new top-level object member's value, indented by two.
    static func renderMembers(_ members: [String]) -> Data {
        Data(("{\n" + members.map { "    " + $0 }.joined(separator: ",\n") + "\n  }").utf8)
    }

    /// A new `skillOverrides` object as a top-level member indented by two.
    static func renderNameOnly(_ names: [String]) -> Data {
        renderMembers(names.map { encodedString($0) + ": \"\(Slim.nameOnly)\"" })
    }

    private static func encodedString(_ text: String) -> String {
        (try? JSONSettingsEditor.encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    /// `object` (the bytes of an existing JSON object) with `names` added
    /// after its last member, in its own indentation; anything it cannot
    /// prove right is written as a fresh object of the same members.
    static func appendingNameOnly(_ names: [String], to object: Data, existing: [String: Any]) -> Data {
        var expected = existing
        for name in names { expected[name] = Slim.nameOnly }
        return appendingItems(names.map { encodedString($0) + ": \"\(Slim.nameOnly)\"" }, to: object, expected: expected)
    }

    /// `container` (the bytes of a JSON object or array) with `items` (member
    /// or element texts) added after its last one, in its own indentation,
    /// when that parses to `expected`; otherwise `expected` written fresh.
    /// An empty one gets them inline right after its bracket (`{}` becomes
    /// `{"a": false}`), so taking them out again leaves the bytes it had.
    static func appendingItems(_ items: [String], to container: Data, expected: Any) -> Data {
        func proves(_ data: Data) -> Bool {
            // An object is compared member by member as written: a dictionary
            // takes a composed and a decomposed spelling of one key for the
            // same, and writing it fresh would lose one of them.
            if let old = try? JSONSettingsEditor(container, file: "settings.json").members() {
                guard let new = try? JSONSettingsEditor(data, file: "settings.json").members(), new.count == old.count + items.count else { return false }
                return zip(old, new).allSatisfy { $0.key.unicodeScalars.elementsEqual($1.key.unicodeScalars) && $0.value == $1.value }
            }
            guard let parsed = (try? JSONSerialization.jsonObject(with: data)) as? NSObject,
                  parsed.isEqual(expected as AnyObject) else { return false }
            return true
        }
        let bytes = [UInt8](container)
        let blank: [UInt8] = [9, 10, 13, 32]
        if let open = bytes.firstIndex(where: { !blank.contains($0) }), [123, 91].contains(bytes[open]),
           let close = bytes.lastIndex(of: bytes[open] == 123 ? 125 : 93), close > open,
           let last = bytes[..<close].lastIndex(where: { !blank.contains($0) }) {
            let at: Int, insertion: String
            if last == open {
                at = open
                insertion = items.joined(separator: ", ")
            } else {
                let first = bytes[(open + 1)...].firstIndex(where: { !blank.contains($0) }) ?? last
                let lead = bytes[(open + 1)..<first]
                let separator: String
                if let newline = lead.lastIndex(of: 10) {
                    separator = ",\n" + String(decoding: bytes[(newline + 1)..<first], as: UTF8.self)
                } else { separator = ", " }
                at = last
                insertion = items.map { separator + $0 }.joined()
            }
            let candidate = Data(bytes[...at] + Array(insertion.utf8) + bytes[(at + 1)...])
            if proves(candidate) { return candidate }
        }
        return (try? JSONSerialization.data(withJSONObject: expected, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? container
    }

    /// `array` (the bytes of a JSON array) without the last `"<name>"`
    /// element for each name, cut out with its separator when that parses
    /// to the expected list; otherwise that list written fresh.
    static func removingStrings(_ names: [String], from array: Data) -> Data {
        var data = array
        let blank: [UInt8] = [9, 10, 13, 32]
        for name in names {
            guard var list = (try? JSONSerialization.jsonObject(with: data)) as? [Any],
                  let index = list.lastIndex(where: { $0 as? String == name }) else { continue }
            list.remove(at: index)
            let token = [UInt8](encodedString(name).utf8)
            let bytes = [UInt8](data)
            var cut: Data?
            var end = bytes.count
            while cut == nil, end >= token.count,
                  let at = (0...(end - token.count)).reversed().first(where: { Array(bytes[$0..<($0 + token.count)]) == token }) {
                end = at + token.count - 1
                guard let previous = bytes[..<at].lastIndex(where: { !blank.contains($0) }),
                      let next = bytes[(at + token.count)...].firstIndex(where: { !blank.contains($0) }) else { continue }
                var candidate = bytes
                if bytes[previous] == 44 {
                    candidate.removeSubrange(previous..<(at + token.count))
                } else if bytes[previous] == 91, bytes[next] == 44 {
                    let after = bytes[(next + 1)...].firstIndex(where: { !blank.contains($0) }) ?? (next + 1)
                    candidate.removeSubrange(at..<after)
                } else if bytes[previous] == 91, bytes[next] == 93 {
                    candidate.removeSubrange((previous + 1)..<next)
                } else { continue }
                if let parsed = (try? JSONSerialization.jsonObject(with: Data(candidate))) as? NSArray, parsed.isEqual(to: list) {
                    cut = Data(candidate)
                }
            }
            data = cut ?? (try? JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .withoutEscapingSlashes])) ?? data
        }
        return data
    }

    /// `data` as it was before `JSONSettingsEditor.set` appended `key` as the
    /// last member of the top-level object, byte for byte; nil when the file
    /// no longer has that shape (then removing the member is the fallback).
    /// Proven by appending it again and getting `data` back.
    static func removingAppendedMember(_ key: String, from data: Data) -> Data? {
        (try? JSONSettingsEditor(data, file: "settings.json"))?.removingAppended([key])
    }
}
