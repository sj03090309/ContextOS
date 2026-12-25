import Foundation
import Testing
import ContextOSCore
import ContextOSUsage
@testable import ContextOSApp

/// The figures the redesigned home leads with, built from stored counters.
@Suite("ContextOS use on the dashboard")
@MainActor
struct ContextUseTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return calendar
    }
    /// 2026-12-05 12:00 in Seoul.
    private let now = Date(timeIntervalSince1970: 1_796_439_600)

    private func row(_ day: String, _ project: String, _ tool: String, calls: Int, sent: Int = 0,
                     incomplete: Int = 0) -> ToolCallDayRow {
        ToolCallDayRow(day: day, project: project, tool: tool,
                       totals: ToolCallTotals(calls: calls, receiptSent: sent, incomplete: incomplete))
    }

    @Test("Hints, calls, receipts and incomplete answers split into today, the week and each day")
    func figures() {
        let use = ContextUse.make(rows: [
            row("2026-12-05", "/a", ToolCallCount.promptHook, calls: 10),
            row("2026-12-05", "/a", "read_optimized", calls: 4, sent: 3, incomplete: 1),
            row("2026-12-05", "/b", "get_project_rules", calls: 2),
            row("2026-12-01", "/b", "read_optimized", calls: 5, sent: 1),
            // Older than seven days: only the calendar has it.
            row("2026-11-20", "/c", "read_optimized", calls: 9),
        ], clientRows: [], now: now, calendar: calendar)

        #expect(use.today == ContextUse.Figures(hints: 10, calls: 6, reads: 4, receiptSent: 3, incomplete: 1))
        #expect(use.week.calls == 11 && use.week.reads == 9 && use.week.receiptSent == 4)
        #expect(use.byDay["2026-11-20"]?.calls == 9)
        #expect(use.figures(.today) == use.today && use.figures(.week) == use.week)
        // Most recent day first, then more calls; the hook alone does not make a project.
        #expect(use.projects == ["/b", "/a", "/c"])
    }

    @Test("Memory calls count as calls; notes handed over on their own count apart")
    func memory() {
        let use = ContextUse.make(rows: [
            row("2026-12-05", "/a", "remember", calls: 2),
            row("2026-12-05", "/a", "recall", calls: 3),
            row("2026-12-05", "/b", ToolCallCount.memoryNote, calls: 4),
        ], clientRows: [], now: now, calendar: calendar)
        #expect(use.today.calls == 5)
        #expect(use.today.remembered == 2 && use.today.recalled == 3 && use.today.notesShown == 4)
        #expect(use.today.memoryLine == "기억 · 저장 요청 2회 · 찾기 3회 · 자동 전달 4회")
        // A project that only received notes is not one an agent called from.
        #expect(use.projects == ["/a"])
        #expect(ContextUse.Figures().memoryLine == nil)
    }

    @Test("Deliveries made without a request are listed, and count as working that day")
    func automatic() {
        let use = ContextUse.make(rows: [
            row("2026-12-05", "/a", ToolCallCount.readOutline, calls: 1),
            row("2026-12-05", "/a", ToolCallCount.searchFollowUp, calls: 2),
            row("2026-12-05", "/a", ToolCallCount.memoryNote, calls: 3),
        ], clientRows: [], now: now, calendar: calendar)
        #expect(use.today.calls == 0 && use.today.hints == 0 && use.today.deliveredOnItsOwn)
        #expect(use.today.automaticLine == "자동으로 도움 · 큰 파일 목차 1회 · 검색 뒤 정의 2회 · 메모 전달 3회")
        // Hints have their own figure, so they do not make the line.
        let hinted = ContextUse.Figures(hints: 4)
        #expect(hinted.deliveredOnItsOwn && hinted.automaticLine == nil)
        #expect(!ContextUse.Figures(calls: 2).deliveredOnItsOwn)
        let old = now.addingTimeInterval(-3 * 86_400)
        #expect(ContextHealth.evaluate(configured: true, agentsKnown: true, runtime: .unknown,
                                       lastCall: old, deliveredToday: true, now: now) == .active)
        #expect(ContextHealth.evaluate(configured: true, agentsKnown: true, runtime: .mismatched,
                                       lastCall: old, deliveredToday: true, now: now) == .attention)
    }

    @Test("A delivery from an earlier day does not keep the status working")
    func automaticRollsOver() {
        let model = DashboardModel(startServices: false)
        let today = Date()
        let day = TimeKeys.localDay(today.timeIntervalSince1970)
        model.agents = [.init(name: "Claude Code", present: true,
                              connection: .configured(path: "/fixture/settings.json"))]
        model.contextUse = ContextUse.make(rows: [row(day, "/a", ToolCallCount.searchFollowUp, calls: 1)],
                                           clientRows: [], now: today)
        model.updateHealth(now: today)
        #expect(model.health == .active)
        model.updateHealth(now: today.addingTimeInterval(2 * 86_400))
        #expect(model.health != .active)
    }

    @Test("Agents keep their own today, week and last call")
    func clients() {
        let last = now.timeIntervalSince1970 - 300
        let use = ContextUse.make(rows: [], clientRows: [
            ClientCallRow(day: "2026-12-05", client: "Codex", calls: 3, lastCall: last),
            ClientCallRow(day: "2026-12-02", client: "Codex", calls: 2, lastCall: last - 3 * 86_400),
            ClientCallRow(day: "2026-11-01", client: "Claude Code", calls: 7, lastCall: last - 34 * 86_400),
        ], now: now, calendar: calendar)
        #expect(use.clients["Codex"] == ContextUse.Client(today: 3, week: 5, lastCall: Date(timeIntervalSince1970: last)))
        #expect(use.clients["Claude Code"]?.week == 0)
        #expect(use.lastCall == Date(timeIntervalSince1970: last))
    }

    @Test("Status: a version mismatch or nothing connected needs a look; a recent call means working")
    func health() {
        let recent = now.addingTimeInterval(-600), old = now.addingTimeInterval(-3 * 86_400)
        #expect(ContextHealth.evaluate(configured: true, agentsKnown: true, runtime: .mismatched, lastCall: recent, now: now) == .attention)
        #expect(ContextHealth.evaluate(configured: true, agentsKnown: true, runtime: .matched(version: "1"), lastCall: recent, now: now) == .active)
        #expect(ContextHealth.evaluate(configured: true, agentsKnown: true, runtime: .unknown, lastCall: old, now: now) == .idle)
        #expect(ContextHealth.evaluate(configured: false, agentsKnown: true, runtime: .unknown, lastCall: nil, now: now) == .attention)
        #expect(ContextHealth.evaluate(configured: false, agentsKnown: false, runtime: .unknown, lastCall: nil, now: now) == .unknown)
    }

    @Test("Just connected and never called is a neutral wait, not a warning, on the dot and the status line")
    func healthBeforeFirstCall() {
        let health = ContextHealth.evaluate(configured: true, agentsKnown: true, runtime: .matched(version: "1"),
                                            lastCall: nil, now: now)
        #expect(health == .awaitingFirstCall)
        #expect(health.title == "연결됨 · 첫 호출 대기")
        #expect(LiveHeader.healthColor(health) == LiveHeader.healthColor(.idle))
        // A version mismatch still wins over waiting.
        #expect(ContextHealth.evaluate(configured: true, agentsKnown: true, runtime: .mismatched,
                                       lastCall: nil, now: now) == .attention)
    }

    @Test("The window banner and the popover give the same reasons for 확인이 필요해요")
    func attentionReasons() {
        #expect(ContextHealth.attentionReasons(configured: true, runtime: .matched(version: "1")).isEmpty)
        #expect(ContextHealth.attentionReasons(configured: false, runtime: .mismatched)
                == ["연결된 AI 도구 없음", "CLI·MCP 버전 확인 필요"])
    }

    @Test("An agent card never takes a configured entry as proof of use")
    func agentCardStatus() {
        #expect(AgentCardStatus.of(configured: false, lastCall: now, now: now) == .notConnected)
        #expect(AgentCardStatus.of(configured: true, lastCall: nil, now: now) == .awaitingFirstCall)
        #expect(!AgentCardStatus.awaitingFirstCall.isWarning)
        #expect(AgentCardStatus.awaitingFirstCall.label(now: now) == "연결됨 · 첫 호출 대기")
        #expect(AgentCardStatus.of(configured: true, lastCall: now.addingTimeInterval(-60), now: now) == .inUse)
        let twoDays = now.addingTimeInterval(-2 * 86_400)
        #expect(AgentCardStatus.of(configured: true, lastCall: twoDays, now: now) == .calledRecently(twoDays))
        #expect(AgentCardStatus.of(configured: true, lastCall: now.addingTimeInterval(-8 * 86_400), now: now) == .quiet)
        #expect(AgentCardStatus.quiet.isWarning)
        #expect(AgentCardStatus.quiet.label(now: now) == "7일 넘게 호출 없음")
    }

    @Test("The popover's connection row names the agent that has gone quiet")
    func connectionSummary() {
        let agents = [
            DetectedAgent(name: "Claude Code", present: true, connection: .configured(path: "/fixture/a")),
            DetectedAgent(name: "Codex", present: true, connection: .configured(path: "/fixture/b")),
        ]
        var use = ContextUse()
        use.clients["Claude Code"] = .init(today: 2, week: 2, lastCall: now.addingTimeInterval(-60))
        // Codex was just connected and has not called yet: a wait, not a warning.
        #expect(PopoverHome.connectionSummary(agents, use: use, now: now) == "Claude 사용 중 · Codex 첫 호출 대기")
        #expect(!PopoverHome.connectionNeedsAttention(agents, use: use, now: now))
        // Called before, then silent for more than seven days: a warning.
        use.clients["Codex"] = .init(today: 0, week: 0, lastCall: now.addingTimeInterval(-8 * 86_400))
        #expect(PopoverHome.connectionSummary(agents, use: use, now: now) == "Claude 사용 중 · Codex 7일 넘게 호출 없음")
        #expect(PopoverHome.connectionNeedsAttention(agents, use: use, now: now))
        use.clients["Codex"] = .init(today: 1, week: 1, lastCall: now.addingTimeInterval(-120))
        #expect(!PopoverHome.connectionNeedsAttention(agents, use: use, now: now))
        #expect(PopoverHome.connectionSummary([], use: use, now: now) == "연결된 도구 없음")
    }

    @Test("A chart bar drops the decimal only when the figure would not fit")
    func barTokens() {
        #expect(TodayDashboardData.barTokens(39_172_000) == "3917만")
        #expect(TodayDashboardData.barTokens(33_385_000) == "3339만")
        #expect(TodayDashboardData.barTokens(3_127_000) == "312.7만")
        #expect(TodayDashboardData.barTokens(300_000_000) == "3억")
        #expect(TodayDashboardData.barTokens(nil) == "—")
        // Rounding up to 10000만 reads as 1억, never "10000만".
        #expect(TodayDashboardData.barTokens(99_999_999) == "1억")
        #expect(TodayDashboardData.barTokens(12_345_000_000) == "123억")
        #expect(TodayDashboardData.barTokens(8_500) == "8,500")
    }

    @Test("Deliveries from before completeness was kept show no pill")
    func deliveryPill() {
        #expect(DeliveryRow.pill(nil) == nil)
        #expect(DeliveryRow.pill(0)?.text == "빠짐 없음")
        #expect(DeliveryRow.pill(2)?.text == "빠진 코드 2개" && DeliveryRow.pill(2)?.warn == true)
    }

    @Test("The period switch picks today's or the week's models")
    func modelsFollowPeriod() {
        let snapshot = ConcurrentUsageSnapshot(
            todayModels: [TodayModelUsage(provider: "Codex", model: "gpt", tokens: 5)],
            week: WeekUsage(models: [UsageModelKey(provider: "Codex", model: "gpt"): 50,
                                     UsageModelKey(provider: "Claude Code", model: "opus"): 80]))
        #expect(TodayDashboardData.models(snapshot, period: .today).map(\.tokens) == [5])
        #expect(TodayDashboardData.models(snapshot, period: .week).map(\.key.model) == ["opus", "gpt"])
    }
}
