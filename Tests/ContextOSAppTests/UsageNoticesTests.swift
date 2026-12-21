import Foundation
import Testing
import ContextOSUsage
@testable import ContextOSApp

/// The lines under usage figures and the connection card's prompt-hook fact.
@Suite("Usage notices and prompt hook wording")
struct UsageNoticesTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func limits(observedAgo: TimeInterval, _ windows: [RateLimitWindow]) -> AgentRateLimits {
        AgentRateLimits(agent: "Codex", observedAt: now.addingTimeInterval(-observedAgo), windows: windows)
    }

    @Test("Nothing shows when records read normally and Codex logged no limits")
    func quietByDefault() {
        #expect(UsageNotices.lines(warningAgents: [], rateLimits: nil, now: now).isEmpty)
        #expect(UsageNotices.formatWarning(agents: []) == nil)
        #expect(UsageNotices.rateLimitLine(nil, now: now) == nil)
    }

    @Test("A format warning names the agents and comes first, in caution")
    func formatWarning() {
        #expect(UsageNotices.formatWarning(agents: ["Codex"])
                == "Codex 기록 형식이 바뀐 것 같아요 · 사용량이 실제보다 적게 보일 수 있어요")
        #expect(UsageNotices.formatWarning(agents: ["Codex", "Claude Code", "Codex"])?
            .hasPrefix("Claude Code·Codex 기록 형식이") == true)
        let window = RateLimitWindow(name: "primary", windowMinutes: 300, usedPercent: 42,
                                     resetsAt: now.addingTimeInterval(130 * 60))
        let lines = UsageNotices.lines(warningAgents: ["Codex"], rateLimits: limits(observedAgo: 60, [window]), now: now)
        #expect(lines.map(\.caution) == [true, false])
    }

    @Test("One current window reads as a sentence")
    func oneWindow() {
        let window = RateLimitWindow(name: "primary", windowMinutes: 300, usedPercent: 41.6,
                                     resetsAt: now.addingTimeInterval(130 * 60))
        #expect(UsageNotices.rateLimitLine(limits(observedAgo: 60, [window]), now: now)
                == "Codex 한도 · 5시간 42% · 2시간 10분 뒤 초기화")
    }

    @Test("Several windows keep each reset beside its share, shortest first")
    func severalWindows() {
        let week = RateLimitWindow(name: "secondary", windowMinutes: 10_080, usedPercent: 13,
                                   resetsAt: now.addingTimeInterval(3 * 86_400))
        let five = RateLimitWindow(name: "primary", windowMinutes: 300, usedPercent: 42,
                                   resetsAt: now.addingTimeInterval(45 * 60))
        #expect(UsageNotices.rateLimitLine(limits(observedAgo: 0, [week, five]), now: now)
                == "Codex 한도 · 5시간 42%(45분 뒤 초기화) · 7일 13%(3일 뒤 초기화)")
    }

    @Test("Old observations say how old; reset or future ones are not shown")
    func staleness() {
        let window = RateLimitWindow(name: "primary", windowMinutes: 300, usedPercent: 42,
                                     resetsAt: now.addingTimeInterval(3_600))
        #expect(UsageNotices.rateLimitLine(limits(observedAgo: 25 * 60, [window]), now: now)
                == "Codex 한도 · 5시간 42% · 1시간 뒤 초기화 (25분 전 기준)")
        #expect(UsageNotices.rateLimitLine(limits(observedAgo: 2 * 3_600, [window]), now: now)?
            .hasSuffix("(2시간 전 기준)") == true)
        // Already reset: the real share is unknown, so nothing is shown.
        let reset = RateLimitWindow(name: "primary", windowMinutes: 300, usedPercent: 90,
                                    resetsAt: now.addingTimeInterval(-60))
        #expect(UsageNotices.rateLimitLine(limits(observedAgo: 600, [reset]), now: now) == nil)
        // No reset time: cannot be judged current.
        let unknown = RateLimitWindow(name: "primary", windowMinutes: 300, usedPercent: 10, resetsAt: nil)
        #expect(UsageNotices.rateLimitLine(limits(observedAgo: 60, [unknown]), now: now) == nil)
        // Observed in the future (clock skew beyond five minutes).
        #expect(UsageNotices.rateLimitLine(limits(observedAgo: -3_600, [window]), now: now) == nil)
    }

    @Test("Window lengths, reset times and shares read naturally")
    func pieces() {
        #expect(UsageNotices.windowLength(minutes: 300) == "5시간")
        #expect(UsageNotices.windowLength(minutes: 10_080) == "7일")
        #expect(UsageNotices.windowLength(minutes: 1_440) == "1일")
        #expect(UsageNotices.windowLength(minutes: 90) == "90분")
        #expect(UsageNotices.resetText(in: 30) == "곧 초기화")
        #expect(UsageNotices.resetText(in: 59 * 60) == "59분 뒤 초기화")
        #expect(UsageNotices.resetText(in: 2 * 3_600) == "2시간 뒤 초기화")
        #expect(UsageNotices.resetText(in: 86_400 + 4 * 3_600) == "1일 4시간 뒤 초기화")
        #expect(UsageNotices.percent(-3) == "0%")
        #expect(UsageNotices.percent(104.4) == "104%")
        #expect(UsageNotices.percent(.nan) == "—")
        let noLength = RateLimitWindow(name: "primary", windowMinutes: nil, usedPercent: 7,
                                       resetsAt: now.addingTimeInterval(600))
        #expect(UsageNotices.rateLimitLine(limits(observedAgo: 0, [noLength]), now: now)
                == "Codex 한도 · 7% · 10분 뒤 초기화")
    }

    @Test("Codex's card shows its hook, asks for /hooks approval, and offers to add a missing hook")
    func codexHookFact() {
        let on = PromptHookFact.of(agent: "Codex", registered: true, configured: true, hintsToday: 0, toolsWithHook: 1)
        #expect(on.value == "✓ 훅 등록됨" && on.tone == .good)
        #expect(PromptHookFact.note(agent: "Codex", registered: true, configured: true)
                == "Codex에서 /hooks를 열어 ContextOS 훅을 승인해야 실행돼요.")
        let off = PromptHookFact.of(agent: "Codex", registered: false, configured: true, hintsToday: 0, toolsWithHook: 1)
        #expect(off.value == "꺼짐 · 연결을 다시 적용하면 훅이 추가돼요" && off.tone == .warn)
        #expect(PromptHookFact.note(agent: "Codex", registered: false, configured: true) == nil)
        #expect(PromptHookFact.note(agent: "Claude Code", registered: true, configured: true) == nil)
        let never = PromptHookFact.of(agent: "Codex", registered: false, configured: false, hintsToday: 0, toolsWithHook: 0)
        #expect(never.value == "꺼짐 · 연결하면 훅이 추가돼요" && never.tone == .plain)
        // Codex's config.toml says whether /hooks approved the hooks.
        #expect(PromptHookFact.note(agent: "Codex", registered: true, configured: true, approval: .approved) == nil)
        let pending = PromptHookFact.of(agent: "Codex", registered: true, configured: true, hintsToday: 3, toolsWithHook: 2,
                                        approval: .needsApproval(events: ["UserPromptSubmit", "Stop"], changed: false))
        #expect(pending.value == "훅 등록됨 · 승인 필요" && pending.tone == .warn)
        #expect(pending.help.contains("/hooks"))
        #expect(PromptHookFact.note(agent: "Codex", registered: true, configured: true,
                                    approval: .needsApproval(events: ["Stop"], changed: true))?.contains("다시 승인") == true)
        let turnedOff = PromptHookFact.of(agent: "Codex", registered: true, configured: true, hintsToday: 0, toolsWithHook: 1,
                                    approval: .disabled(events: ["Stop"]))
        #expect(turnedOff.value == "훅 등록됨 · Codex에서 꺼짐" && turnedOff.tone == .warn)
        let approved = PromptHookFact.of(agent: "Codex", registered: true, configured: true, hintsToday: 0, toolsWithHook: 1,
                                         approval: .approved)
        #expect(approved.value == "✓ 훅 등록됨" && approved.tone == .good)
    }

    @Test("A Claude Code connection without the search hook asks to apply the connection again")
    func claudeHookUpdate() {
        let current = PromptHookFact.of(agent: "Claude Code", registered: true, configured: true, hintsToday: 0, toolsWithHook: 1)
        #expect(current.value == "✓ 켜짐" && current.tone == .good)
        let older = PromptHookFact.of(agent: "Claude Code", registered: true, configured: true, hintsToday: 3,
                                      toolsWithHook: 1, missing: ["PostToolUse"])
        #expect(older.value == "✓ 켜짐 · 연결을 다시 적용해 주세요" && older.tone == .warn)
        #expect(older.help.contains("PostToolUse"))
    }

    @Test("A connection whose instruction file still holds the old block asks to apply the connection again")
    func leftoverInstructionBlock() {
        let claude = PromptHookFact.of(agent: "Claude Code", registered: true, configured: true, hintsToday: 3,
                                       toolsWithHook: 1, leftoverInstruction: true)
        #expect(claude.value == "✓ 켜짐 · 연결을 다시 적용해 주세요" && claude.tone == .warn)
        #expect(claude.help.contains("CLAUDE.md") && claude.help.contains("지워요") && !claude.help.contains("훅("))
        let codex = PromptHookFact.of(agent: "Codex", registered: true, configured: true, hintsToday: 0,
                                      toolsWithHook: 1, leftoverInstruction: true)
        #expect(codex.value == "✓ 훅 등록됨 · 연결을 다시 적용해 주세요" && codex.tone == .warn)
        #expect(codex.help.contains("AGENTS.md"))
        let both = PromptHookFact.of(agent: "Claude Code", registered: true, configured: true, hintsToday: 0,
                                     toolsWithHook: 1, missing: ["PostToolUse"], leftoverInstruction: true)
        #expect(both.help.contains("PostToolUse") && both.help.contains("CLAUDE.md"))
        // Without a hook the card already asks to apply again; the reason is added.
        let off = PromptHookFact.of(agent: "Codex", registered: false, configured: true, hintsToday: 0,
                                    toolsWithHook: 0, leftoverInstruction: true)
        #expect(off.value == "꺼짐 · 연결을 다시 적용하면 훅이 추가돼요" && off.help.contains("AGENTS.md"))
        // Not connected: there is no connection to apply again.
        let never = PromptHookFact.of(agent: "Codex", registered: false, configured: false, hintsToday: 0,
                                      toolsWithHook: 0, leftoverInstruction: true)
        #expect(never.value == "꺼짐 · 연결하면 훅이 추가돼요" && never.tone == .plain && !never.help.contains("AGENTS.md"))
    }

    @Test("A hint count shared by two tools' hooks says so")
    func sharedHintCount() {
        let alone = PromptHookFact.of(agent: "Claude Code", registered: true, configured: true, hintsToday: 4, toolsWithHook: 1)
        #expect(alone.value == "✓ 켜짐 · 오늘 4회")
        let both = PromptHookFact.of(agent: "Claude Code", registered: true, configured: true, hintsToday: 4, toolsWithHook: 2)
        #expect(both.value == "✓ 켜짐 · 오늘 4회 · 두 도구 합계")
        #expect(both.help.contains("합친 값"))
        let none = PromptHookFact.of(agent: "Claude Code", registered: true, configured: true, hintsToday: 0, toolsWithHook: 2)
        #expect(none.value == "✓ 켜짐")
    }
}
