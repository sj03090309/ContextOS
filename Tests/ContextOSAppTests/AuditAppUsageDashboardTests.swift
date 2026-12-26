import AppKit
import SwiftUI
import Testing
import ContextOSUsage
@testable import ContextOSCore
@testable import ContextOSApp

@Suite("Audit: dashboard state", .serialized)
@MainActor
struct AuditAppUsageDashboardTests {
    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock(); private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
    }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }
    /// Collection off, no services: nothing here reads the real logs or database.
    private func model() throws -> DashboardModel {
        let suite = "ContextOS.AuditDashboard." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        return DashboardModel(startServices: false, settings: AppSettings(defaults: defaults))
    }
    private func project(_ index: Int, _ total: Int) -> ProjectAIUsage {
        ProjectAIUsage(name: "p\(index)", path: "/fixture/p\(index)", total: total, byAgent: [.init(agent: "Codex", tokens: total)])
    }

    @Test("With collection off, every opening looks at the tools again")
    func presenceOnOpen() async throws {
        let model = try model(), state = Box("승인 필요")
        let make: @Sendable (String) -> DetectedAgent = {
            DetectedAgent(name: "Codex", present: true, detail: $0, connection: .configured(path: "/fixture"), usage: .paused)
        }
        model.detectPresence = { [make(state.value)] }
        #expect(!model.agentsKnown)
        model.panelDidOpen()
        try await wait { model.agents.first?.detail == "승인 필요" }
        #expect(model.agentsKnown && model.connected)
        // Approved while the main window keeps the dashboard open.
        model.panelDidOpen(.window)
        model.panelDidClose()
        state.value = "승인됨"
        model.panelDidOpen()
        try await wait { model.agents.first?.detail == "승인됨" }
        #expect(model.agents.first?.detail == "승인됨")
    }

    @Test("One surface leaving history does not take it from the other")
    func historyPerSurface() {
        var visibility = DashboardVisibility()
        visibility.setHistory(true, on: .window)
        #expect(!visibility.showsHistory)
        _ = visibility.open(.window)
        #expect(visibility.showsHistory)
        _ = visibility.open(.popover)
        visibility.setHistory(false, on: .popover)
        #expect(visibility.showsHistory)
        _ = visibility.close(.popover)
        #expect(visibility.showsHistory)
        _ = visibility.close(.window)
        #expect(!visibility.showsHistory)
    }

    @Test("The picked day is read again on reopening and on refresh, without going blank")
    func pickedDay() async throws {
        let model = try model(), commits = Box(1)
        model.detectPresence = { [] }
        model.readDay = { _ in DashboardModel.DayDetail(commits: commits.value) }
        model.setHistoryVisible(true, surface: .window)
        model.panelDidOpen(.window)
        model.loadDetail(for: "2026-12-26")
        try await wait { model.dayDetails["2026-12-26"] != nil }
        #expect(model.dayDetails["2026-12-26"]?.commits == 1)

        commits.value = 4
        model.refresh()
        #expect(model.dayDetails["2026-12-26"]?.commits == 1)
        try await wait { model.dayDetails["2026-12-26"]?.commits == 4 }
        #expect(model.dayDetails["2026-12-26"]?.commits == 4)

        model.panelDidClose(.window)
        commits.value = 6
        model.panelDidOpen(.window)
        try await wait { model.dayDetails["2026-12-26"]?.commits == 6 }
        #expect(model.dayDetails["2026-12-26"]?.commits == 6)

        // A failed read is not "no commits".
        model.readDay = { _ in nil }
        model.loadDetail(for: "2026-12-25")
        try await Task.sleep(for: .milliseconds(80))
        #expect(model.dayDetails["2026-12-25"] == nil)
    }

    @Test("Shares are of every project, and the ones without a card are named")
    func projectShares() throws {
        let model = try model()
        model.showProjects((0..<20).map { project($0, 100) })
        #expect(model.projectUsage.count == 8)
        #expect(model.otherProjects == .init(count: 12, tokens: 1_200))
        // 100 of 2,000, as the list divides it.
        let everything = model.projectUsage.reduce(model.otherProjects.tokens) { $0 + Double($1.total) }
        #expect(everything == 2_000)
        model.showProjects([project(0, 5)])
        #expect(model.otherProjects == .init())
    }

    @Test("Year-long counters, saved projects and saturated totals are read back")
    func savings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aad-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("usage.sqlite").path
        let store = try UsageStore(path: path)
        let now = Date().timeIntervalSince1970
        let old = TimeKeys.localStartOfDay(now, daysBefore: 90) + 43_200
        try store.recordToolCall(ToolCallCount(tool: "read_optimized", project: "/fixture/old", client: "Codex"), at: old)
        try store.upsertSessionCache([SessionCacheRow(path: "/fixture/log.jsonl", agent: "Codex", mtime: now, size: 1,
            lastProject: "/fixture/p", projects: ["/fixture/p": .init(tokens: 30, start: now, end: now, days: [TimeKeys.localDay(now): 30])])])
        let result = await DashboardModel.loadSavings(includeHistory: true, includeWeek: true, storePath: path)
        let use = try #require(result.contextUse)
        #expect(use.byDay[TimeKeys.localDay(old)]?.calls == 1)
        #expect(use.clients["Codex"]?.lastCall != nil && use.projects.isEmpty)
        #expect(result.projects?.map(\.total) == [30])
        let model = try model()
        model.applySavings(result, restoreHistory: true)
        #expect(model.projectUsage.map(\.total) == [30])

        let day = TimeKeys.localDay(now)
        let huge = ToolCallTotals(calls: .max, receiptSent: .max, receiptMatched: .max, bodiesElided: .max, incomplete: .max)
        let rows = ["read_optimized", "read_optimized", "remember", "recall", ToolCallCount.promptHook, ToolCallCount.promptHook]
            .map { ToolCallDayRow(day: day, project: "/fixture", tool: $0, totals: huge) }
        let full = ContextUse.make(rows: rows, clientRows: [0, 1].map { _ in ClientCallRow(day: day, client: "Codex", calls: .max, lastCall: now) })
        #expect(full.today.calls == .max && full.week.reads == .max && full.today.hints == .max && full.today.bodiesElided == .max)
        #expect(full.clients["Codex"]?.today == .max)
    }

    @Test("Before tools were looked for, nothing says there are none")
    func unknownTools() async throws {
        #expect(ContextHealth.attentionReasons(configured: false, runtime: .unknown, agentsKnown: false) == ["AI 도구 확인 중"])
        let model = try model()
        #expect(TodayStatusBanner.detail(model, now: Date()).hasPrefix("AI 도구 확인 중"))
        model.detectPresence = { [] }
        model.panelDidOpen()
        try await wait { model.agentsKnown }
        #expect(TodayStatusBanner.detail(model, now: Date()).hasPrefix("연결된 AI 도구 없음"))
    }

    @Test("A version check that ran out of time is asked again, then left unknown")
    func versionTimeout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aav-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("contextos")
        for url in [cli, root.appendingPathComponent("contextos-mcp")] {
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let calls = Box(0)
        func check(_ answer: @escaping (Int) -> String?) -> RuntimeCheck {
            calls.value = 0
            return RuntimeCheck.read(executable: cli, home: root, timeout: 0.03) { _ in calls.value += 1; return answer(calls.value) }
        }
        func slow() -> String? { Thread.sleep(forTimeInterval: 0.04); return nil }
        #expect(check { _ in slow() } == .unknown && calls.value == 4)
        #expect(check { $0 == 1 ? slow() : ContextOSVersion.current } == .matched(version: ContextOSVersion.current))
        #expect(check { _ in "0.0.1" } == .mismatched && calls.value == 2)
        // Failing at once is a broken file, not a busy Mac.
        #expect(check { _ in nil } == .mismatched)
    }

    @Test("A reset time far beyond any plan window is worded without a crash")
    func farReset() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for seconds in [1e18, 1e22, 1e300] {
            let limits = AgentRateLimits(agent: "Codex", observedAt: now,
                windows: [.init(name: "primary", windowMinutes: 300, usedPercent: 40, resetsAt: Date(timeIntervalSince1970: seconds))])
            #expect(UsageNotices.lines(warningAgents: [], rateLimits: limits, now: now).count <= 1)
        }
    }

    @Test("The main window opens the build log with the shortcut its settings show")
    func buildLogShortcut() throws {
        _ = NSApplication.shared
        let model = try model(), time = WorkTimeController(restoreConnections: false)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 880, height: 610), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        let opened = Box(0)
        let host = NSHostingView(rootView: MainDashboardView(workTime: time, openBuildLog: { _ in opened.value += 1 }).environmentObject(model).environmentObject(DashboardUIState()))
        host.sizingOptions = []; window.contentView = host
        window.layoutIfNeeded(); host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        func press(_ key: String) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 11))
            return host.performKeyEquivalent(with: event)
        }
        #expect(try press("b"))
        #expect(opened.value == 1)
    }
}
