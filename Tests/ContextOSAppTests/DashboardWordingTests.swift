import Foundation
import Testing
import ContextOSCore
import ContextOSUsage
import ContextOSUsageUI
@testable import ContextOSApp

/// Wording, number format and first-use rules shared by the popover, the
/// window, the menu bar and the widget.
@Suite("Dashboard wording and formats", .serialized)
@MainActor
struct DashboardWordingTests {
    @Test("The widget's 만/억 text is the app's, figure for figure")
    func widgetMatchesAppNumbers() {
        let values: [Int64] = [0, 7, 999, 8_500, 9_999, 10_000, 12_345, 99_950, 3_127_000, 9_999_999,
                               39_172_000, 99_999_999, 100_000_000, 123_456_789, 12_345_000_000]
        for value in values {
            #expect(KoreanTokenText.korean(value) == TokenEstimator.korean(Int(value)), "\(value)")
        }
    }

    @Test("Narrow places drop the decimal instead of cutting the figure off")
    func shortFigures() {
        #expect(KoreanTokenText.short(nil) == "—")
        #expect(KoreanTokenText.short(0) == "0")
        #expect(KoreanTokenText.short(5_000) == "5,000")
        #expect(KoreanTokenText.short(312_700) == "31.3만")
        #expect(KoreanTokenText.short(39_172_000) == "3917만")
        #expect(KoreanTokenText.short(99_999_999) == "1억")
        #expect(KoreanTokenText.short(150_000_000) == "1.5억")
        #expect(KoreanTokenText.short(12_350_000_000) == "124억")
        // The chart bar and the widget follow one rule.
        for value: Int64 in [5_000, 39_172_000, 300_000_000] {
            #expect(TodayDashboardData.barTokens(value) == KoreanTokenText.short(value))
        }
    }

    @Test("The widget's yesterday line follows the app's sentence and never invents a yesterday")
    func widgetDayComparison() {
        // Same thresholds and direction as the dashboard sentence, read aloud identically.
        for (today, yesterday): (Int64, Int64) in [(126, 100), (50, 100), (100, 100), (1004, 1000), (.max, 1), (0, 80)] {
            #expect(WidgetDayComparison(today: today, yesterday: yesterday)?.spoken
                    == TodayDashboardData.comparisonSentence(today: today, yesterday: yesterday), "\(today)/\(yesterday)")
        }
        #expect(WidgetDayComparison(today: 126, yesterday: 100)?.text == "▲ 어제 전체보다 +26%")
        #expect(WidgetDayComparison(today: 50, yesterday: 100)?.text == "▼ 어제 전체보다 −50%")
        #expect(WidgetDayComparison(today: 100, yesterday: 100)?.text == "어제 전체와 비슷")
        #expect(WidgetDayComparison(today: .max, yesterday: 1)?.text == "▲ 어제 전체보다 훨씬 많음")
        // No record or a zero yesterday: no line at all, rather than a made-up percentage.
        #expect(WidgetDayComparison(today: nil, yesterday: 100) == nil)
        #expect(WidgetDayComparison(today: 100, yesterday: nil) == nil)
        #expect(WidgetDayComparison(today: 100, yesterday: 0) == nil)
    }

    @Test("A half-width column shows the model id; labels without one stay whole")
    func widgetModelColumnNames() {
        #expect(WidgetDayComparison.modelOnly("Claude Code · claude-example") == "claude-example")
        #expect(WidgetDayComparison.modelOnly("Codex · 모델 미상") == "Codex · 모델 미상")
        #expect(WidgetDayComparison.modelOnly("Codex") == "Codex")
        #expect(WidgetDayComparison.modelOnly("Codex · ") == "Codex · ")
        // The short id stays only where two shown projects share a name.
        #expect(WidgetDayComparison.projectNames(["ContextOS · a1b2", "Demo · c3d4"]) == ["ContextOS", "Demo"])
        #expect(WidgetDayComparison.projectNames(["api · a1b2", "web · c3d4", "api · e5f6"]) == ["api · a1b2", "web", "api · e5f6"])
        #expect(WidgetDayComparison.projectNames(["plain", " · x"]) == ["plain", " · x"])
    }

    @Test("Today's estimated saving stays off the menu bar unless the user chose it")
    func menuBarSavingsDefault() throws {
        let suite = "ContextOS.MenuBarSavings." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!AppSettings(defaults: defaults).showMenuBarSavings)
        // A choice already saved is kept, on or off.
        defaults.set(true, forKey: "contextos.menuBar.showSavings")
        #expect(AppSettings(defaults: defaults).showMenuBarSavings)
        defaults.set(false, forKey: "contextos.menuBar.showSavings")
        #expect(!AppSettings(defaults: defaults).showMenuBarSavings)

        #expect(AppSettings.menuBarSavingsText(saved: 32_000, show: true) == "≈3.2만")
        #expect(AppSettings.menuBarSavingsText(saved: 32_000, show: false).isEmpty)
        #expect(AppSettings.menuBarSavingsText(saved: 0, show: true).isEmpty)
        #expect(AppSettings.menuBarSavingsTitle.contains("추정"))
    }

    @Test("One name per idea, and the receipt's n/m says what m counts")
    func sharedTerms() {
        #expect(ContextTerms.savedEstimate == "덜 전달한 토큰 · 추정")
        #expect(ContextTerms.incompletePill(3)?.text == "빠진 코드 3개")
        #expect(ContextTerms.receiptExplanation(sent: 2, reads: 5).hasPrefix("코드 읽기 5회 중 2회는"))
    }

    @Test("A restart request stays until dismissed or until that tool's first call")
    func stickyRestartNotice() {
        let ui = DashboardUIState()
        let applied = Date(timeIntervalSince1970: 1_000)
        let notice = DashboardModel.appliedNotice(agent: "Codex", action: "connect", hasChanges: true)
        #expect(notice.sticky && notice.awaitsCall)
        #expect(notice.text.contains("다시 시작"))
        ui.showNotice(notice.text, sticky: true, awaitingCallFrom: "Codex", now: applied)

        // Closing the popover to go and restart the tool keeps the request.
        ui.surfaceClosed()
        #expect(ui.notice == notice.text)

        // A call from before the change, or from another tool, does not count.
        var use = ContextUse()
        use.clients["Codex"] = .init(today: 1, week: 1, lastCall: applied.addingTimeInterval(-60))
        use.clients["Claude Code"] = .init(today: 1, week: 1, lastCall: applied.addingTimeInterval(60))
        ui.resolveNotice(with: use)
        #expect(ui.notice != nil)

        use.clients["Codex"] = .init(today: 2, week: 2, lastCall: applied.addingTimeInterval(30))
        ui.resolveNotice(with: use)
        #expect(ui.notice == nil && !ui.noticeIsSticky)

        // Dismissed by hand.
        ui.showNotice("Codex 연결을 해제했어요", sticky: true)
        ui.dismissNotice()
        #expect(ui.notice == nil)

        // A passing confirmation still goes away when the surface closes.
        ui.showNotice("바꿀 설정이 없어요.")
        #expect(!ui.noticeIsSticky)
        ui.surfaceClosed()
        #expect(ui.notice == nil)
    }

    @Test("Only a real change asks for a restart")
    func appliedNoticeWording() {
        #expect(DashboardModel.appliedNotice(agent: "Codex", action: "connect", hasChanges: false)
                == .init(text: "바꿀 설정이 없어요.", sticky: false, awaitsCall: false))
        let disconnect = DashboardModel.appliedNotice(agent: "Claude Code", action: "disconnect", hasChanges: true)
        #expect(disconnect.sticky && !disconnect.awaitsCall)
        for action in [ConnectionManager.slimAction, ConnectionManager.slimOffAction] {
            let notice = DashboardModel.appliedNotice(agent: "Claude Code", action: action, hasChanges: true, summary: "스킬 2개 설명을 뺐어요")
            #expect(notice.text == "스킬 2개 설명을 뺐어요 · 새로 여는 Claude Code 세션부터 반영돼요.")
            #expect(notice.sticky && !notice.awaitsCall)
            // Only the record changed: no settings file, nothing to restart.
            let recordOnly = DashboardModel.appliedNotice(agent: "Claude Code", action: action, hasChanges: true)
            #expect(recordOnly.text.hasPrefix("바꿀 설정이 없어요.") && !recordOnly.sticky)
        }
        // Its preview spins beside its own switch, not on the Claude Code connection row.
        #expect(DashboardModel.slimPreparing != ManagedAgent.claudeCode.rawValue)
    }

    @Test("Slim is on only while ContextOS's entries are there, and off when settings cannot be read")
    func slimSwitch() {
        #expect(!SlimToggle.isOn(Slim.State()))
        #expect(SlimToggle.isOn(Slim.State(connectorsOff: true)))
        #expect(SlimToggle.isOn(Slim.State(skills: ["alpha"])))
        #expect(!SlimToggle.isOn(Slim.State(userConnectors: "true")))
        #expect(!SlimToggle.isOn(nil))
        #expect(SlimToggle.isOn(Slim.State(plugins: ["design"])))
        #expect(SlimToggle.isOn(Slim.State(tools: ["SearchPlugins"])))
        #expect(SlimToggle.detail(Slim.State()).hasPrefix("요청마다 실리는 claude.ai 커넥터와 최근 30일 안 쓴 스킬 설명·동기화 플러그인·플러그인 추천 도구를 빼요."))
        #expect(SlimToggle.detail(nil).contains("바꿀 수 없어요"))
    }

    @Test("The popover explains itself only when there is something to do")
    func popoverGuidance() {
        let fine = PopoverHome.guidance(health: .active, configured: true, runtime: .matched(version: "1"),
                                        collecting: true)
        #expect(fine == PopoverHome.Guidance())

        let fresh = PopoverHome.guidance(health: .attention, configured: false, runtime: .matched(version: "1"),
                                         collecting: false)
        #expect(fresh.startGuide && fresh.collectionOff)
        #expect(fresh.reason == nil, "the start guide already says nothing is connected")

        let mismatch = PopoverHome.guidance(health: .attention, configured: true, runtime: .mismatched,
                                            collecting: true)
        #expect(!mismatch.startGuide && mismatch.reason == "CLI·MCP 버전 확인 필요")

        let both = PopoverHome.guidance(health: .attention, configured: false, runtime: .mismatched,
                                        collecting: true)
        #expect(both.startGuide && both.reason == "CLI·MCP 버전 확인 필요")

        // Waiting for the first call is not a reason to warn.
        let waiting = PopoverHome.guidance(health: .awaitingFirstCall, configured: true,
                                           runtime: .matched(version: "1"), collecting: true)
        #expect(waiting == PopoverHome.Guidance())
    }
}
