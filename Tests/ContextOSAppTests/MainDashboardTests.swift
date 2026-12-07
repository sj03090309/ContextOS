import AppKit
import CoreServices
import SwiftUI
import Testing
import ContextOSUsage
import ContextOSCore
@testable import ContextOSApp

@Suite("Main dashboard", .serialized)
@MainActor
struct MainDashboardTests {
    private func openEvent() -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEOpenApplication,
                               targetDescriptor: nil, returnID: -1, transactionID: 0)
    }
    @Test func launchDistinguishesInteractiveAndLogin() {
        #expect(AppDelegate.isInteractiveOpen(openEvent()))
        #expect(!AppDelegate.isInteractiveOpen(nil))
        let login = openEvent()
        login.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: keyAELaunchedAsLogInItem)
        #expect(!AppDelegate.isInteractiveOpen(login))
        let loginParameter = openEvent()
        loginParameter.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
        #expect(!AppDelegate.isInteractiveOpen(loginParameter))
        let service = openEvent()
        service.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: keyAELaunchedAsServiceItem)
        #expect(!AppDelegate.isInteractiveOpen(service))
        #expect(!AppDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }
    @Test func mainWindowReusesAResizableNativeWindow() throws {
        _ = NSApplication.shared
        let workTime = WorkTimeController(restoreConnections: false)
        let controller = DashboardWindowController(model: DashboardModel(startServices: false), ui: DashboardUIState(),
                                                   workTime: workTime, trackVisibility: false)
        controller.show(preferredScreen: nil, activate: false)
        let first = try #require(controller.window)
        #expect(first.styleMask.contains(.resizable))
        #expect(first.title == "ContextOS")
        first.close()
        controller.show(preferredScreen: nil, activate: false)
        #expect(controller.window === first)
        #expect(MainDashboardPage.allCases.first == .today)
    }
    @Test func dashboardEvidenceDistinguishesMissingAndZero() {
        let recorded = WidgetUsageSnapshot(days: [.init(date: Date(), tokens: 0)])
        #expect(MainDashboardEvidence.tokenTotal(recorded, collection: true, fresh: true) == 0)
        #expect(MainDashboardEvidence.tokenTotal(recorded, collection: false, fresh: true) == nil)
        #expect(MainDashboardEvidence.tokenTotal(recorded, collection: true, fresh: false) == nil)
        #expect(!MainDashboardEvidence.sessionLine(working: 0, waiting: 0).contains("완료"))
    }
    @Test func usageTotalsKeepTheirCollectionStatus() {
        let good = UsageProvider(name: "Codex", state: .ready)
        let failed = UsageProvider(name: "Claude Code", state: .unavailable, issues: [.unreadable])
        let snapshot = WidgetUsageSnapshot(days: [.init(date: Date(), tokens: 123)], providers: [good, failed])
        #expect(MainDashboardEvidence.tokenTotal(snapshot, collection: true, fresh: true) == 123)
        #expect(MainDashboardEvidence.collectionDetail(snapshot, collection: true, fresh: true) == "일부 수집 불가")
        let reading = WidgetUsageSnapshot(providers: [.init(name: "Codex", state: .partial, isCollecting: true, issues: [.readBudget])])
        #expect(MainDashboardEvidence.collectionDetail(reading, collection: true, fresh: true) == "기록 집계 중")
    }

    @Test func closedRequestCannotReplaceAReopenedPreview() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ConnectionManager(home: home, mcpBinaryPath: "/fixture/mcp", cliBinaryPath: "/fixture/cli")
        let old = try manager.previewConnect(.codex)
        let new = try manager.previewConnect(.claudeCode)
        let owner = DashboardUIState()
        let other = DashboardUIState()
        // Hidden details no longer block a connection; they only mask paths.
        #expect(owner.hidePrivateDetails)
        var resume: CheckedContinuation<Void, Never>?
        let first = try #require(owner.prepareConnection(agent: old.agent.rawValue) {
            await withCheckedContinuation { resume = $0 }
            return old
        })
        while resume == nil { await Task.yield() }
        #expect(owner.prepareConnection(agent: new.agent.rawValue) { new } == nil)
        owner.surfaceClosed()
        let latest = try #require(owner.prepareConnection(agent: new.agent.rawValue) { new })
        await latest.value
        resume?.resume()
        await first.value
        #expect(owner.connectionPreview?.id == new.id)
        #expect(other.connectionPreview == nil)
        owner.hidePrivateDetails.toggle()
        #expect(owner.connectionPreview?.id == new.id, "the eye button must not cancel an open preview")
        owner.surfaceClosed()
        #expect(owner.hidePrivateDetails)
        #expect(owner.connectionPreview == nil && owner.preparingAgent == nil && owner.notice == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CONTEXTOS_MAIN_WINDOW_LIVE_QA"] == "1"))
    func nativePopoverAndWindowPresentOnlyTheirOwnPreview() async throws {
        _ = NSApplication.shared
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ConnectionManager(home: home, mcpBinaryPath: "/fixture/mcp", cliBinaryPath: "/fixture/cli")
        let preview = try manager.previewConnect(.codex)
        let model = DashboardModel(startServices: false)
        let time = WorkTimeController(restoreConnections: false)
        let windowUI = DashboardUIState()
        let popoverUI = DashboardUIState()
        let controller = DashboardWindowController(model: model, ui: windowUI, workTime: time, trackVisibility: false)
        controller.show(preferredScreen: nil, activate: false)
        let window = try #require(controller.window)
        window.setFrameAutosaveName("")
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        let anchor = NSWindow(contentRect: .init(x: -11000, y: -10000, width: 100, height: 40),
                              styleMask: [.titled], backing: .buffered, defer: false)
        anchor.isReleasedWhenClosed = false
        let popover = NSPopover()
        popover.animates = false
        popover.behavior = .transient
        let popoverContent = PopoverContentController(model: model, ui: popoverUI, workTime: time)
        popoverContent.prepare(for: nil)
        popover.contentViewController = popoverContent
        defer { popover.close(); anchor.close(); window.close() }
        window.orderBack(nil)
        anchor.orderBack(nil)
        let anchorView = try #require(anchor.contentView)
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxY)
        let popoverWindow = try #require(popover.contentViewController?.view.window)

        func awaitSheet(_ parent: NSWindow, visible: Bool) async -> Bool {
            for _ in 0..<100 {
                if (parent.attachedSheet != nil) == visible { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
        popoverUI.hidePrivateDetails = false
        await popoverUI.prepareConnection(agent: preview.agent.rawValue) { preview }?.value
        #expect(await awaitSheet(popoverWindow, visible: true))
        #expect(window.attachedSheet == nil)
        popoverUI.surfaceClosed()
        #expect(await awaitSheet(popoverWindow, visible: false))
        windowUI.hidePrivateDetails = false
        await windowUI.prepareConnection(agent: preview.agent.rawValue) { preview }?.value
        #expect(await awaitSheet(window, visible: true))
        #expect(popoverWindow.attachedSheet == nil)
        window.close()
        #expect(windowUI.hidePrivateDetails && windowUI.connectionPreview == nil)
        #expect(await awaitSheet(window, visible: false))
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
    }
    @Test func todayWeekSplitsByProviderAndNeverOverstatesConcentration() {
        let first = Date(timeIntervalSince1970: 1_000_000), second = first.addingTimeInterval(86_400)
        let snapshot = ConcurrentUsageSnapshot(
            widget: .init(days: [.init(date: first, tokens: nil), .init(date: second, tokens: 30)]),
            week: .init(agentDays: [second: ["Claude Code": 20, "Codex": 10]]))
        let days = TodayDashboardData.week(snapshot)
        #expect(days.map(\.total) == [nil, 30])
        #expect(days.last?.claude == 20 && days.last?.codex == 10)
        #expect(TodayDashboardData.headline(days)?.hasPrefix("가장 많은 날") == true)
        let heavy = [TodayDashboardData.Day(date: first, total: 90, claude: 90, codex: 0),
                     TodayDashboardData.Day(date: second, total: 10, claude: 10, codex: 0)]
        #expect(TodayDashboardData.headline(heavy)?.contains("몰렸어요") == true)
        #expect(TodayDashboardData.headline([]) == nil)
        #expect(TodayDashboardData.headline(heavy, reading: true)?.contains("집계 중") == true)
        #expect(TodayDashboardData.tokens(nil) == "—" && TodayDashboardData.tokens(0) == "0")
    }

    @Test func comparisonSentenceNeverInventsAYesterday() {
        #expect(TodayDashboardData.comparisonSentence(today: 126, yesterday: 100) == "어제 전체보다 26% 많아요")
        #expect(TodayDashboardData.comparisonSentence(today: 50, yesterday: 100) == "어제 전체보다 50% 적어요")
        #expect(TodayDashboardData.comparisonSentence(today: 100, yesterday: 100) == "어제 전체와 비슷해요")
        #expect(TodayDashboardData.comparisonSentence(today: .max, yesterday: 1) == "어제 전체보다 훨씬 많아요")
        #expect(TodayDashboardData.comparisonSentence(today: 1, yesterday: nil) == "어제와 비교할 기록이 없어요")
        #expect(TodayDashboardData.comparisonSentence(today: 1, yesterday: 0) == "어제는 기록이 0이었어요")
    }

    @Test func todayProjectsRankAndFoldTheRest() {
        let projects: [String: [String: Int64]] = [
            "a": ["Codex": 60], "b": ["Claude Code": 20], "c": ["Codex": 10],
            "d": ["Codex": 6], "e": ["Claude Code": 4], "empty": [:]]
        let week = WeekUsage(projects: projects)
        let shares = TodayDashboardData.projects(week)
        #expect(shares.rows.map(\.name) == ["a", "b", "c"])
        #expect(shares.rows.map(\.percent) == [60, 20, 10])
        #expect(shares.otherCount == 2 && shares.otherPercent == 10)
        #expect(TodayDashboardData.projects(.init()).rows.isEmpty)
    }

    @Test func todayProjectNamesDropThePathCodeOnlyWhenUnambiguous() {
        let shares = TodayDashboardData.projects(.init(projects: [
            "app · 1a2b": ["Codex": 3], "web · 3c4d": ["Codex": 2], "web · 5e6f": ["Codex": 1]]))
        #expect(shares.rows.map(\.name) == ["app", "web · 3c4d", "web · 5e6f"])
        #expect(TodayDashboardData.folderName("프로젝트 미상") == "프로젝트 미상")
        #expect(TodayDashboardData.folderName("notes · draft") == "notes · draft")
    }

    @Test func firstRunIsNeverALoadingOrFailedRead() {
        let empty = WidgetUsageSnapshot(days: [.init(date: Date(), tokens: nil)],
                                        providers: [.init(name: "Codex", state: .noRecords)])
        func firstRun(_ snapshot: WidgetUsageSnapshot, collection: Bool = true, fresh: Bool = true,
                      known: Bool = true, count: Int = 0) -> Bool {
            TodayDashboardData.isFirstRun(collection: collection, fresh: fresh, snapshot: snapshot,
                                          savingsKnown: known, optimizations: count)
        }
        #expect(firstRun(empty))
        #expect(firstRun(empty, collection: false, fresh: false))
        #expect(!firstRun(empty, fresh: false))
        #expect(!firstRun(empty, known: false))
        #expect(!firstRun(empty, count: 1))
        var failed = empty; failed.providers = [.init(name: "Codex", state: .unavailable)]
        #expect(!firstRun(failed))
        var recorded = empty; recorded.days = [.init(date: Date(), tokens: 0)]
        #expect(!firstRun(recorded))
    }

    /// Renders the filled Today page from fixtures; PNGs are written only on request.
    @Test func filledTodayPageRenders() throws {
        _ = NSApplication.shared
        let suite = "ContextOS.TodayTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.agentLogsEnabled = true
        let model = DashboardModel(startServices: false, settings: settings)
        let calendar = Calendar.current, today = calendar.startOfDay(for: Date())
        let totals: [Int64] = [51_900_000, 31_600_000, 24_000_000, 1_600_000_000, 59_500_000, 175_200_000, 220_100_000]
        let dates = (0..<7).map { calendar.date(byAdding: .day, value: $0 - 6, to: today)! }
        var snapshot = UsagePreviewData.snapshot()
        snapshot.widget.isSample = false
        snapshot.widget.days = zip(dates, totals).map { UsageDay(date: $0, tokens: $1) }
        snapshot.widget.providers = [.init(name: "Codex", state: .partial, issues: [.fileLimit]),
                                     .init(name: "Claude Code", state: .ready)]
        // Explicit types: Swift 6.1 on CI cannot infer these nested literals in time.
        var agentDays: [Date: [String: Int64]] = [:]
        for (date, total) in zip(dates, totals) {
            let claude: Int64 = total * 7 / 10
            let codex: Int64 = total * 3 / 10
            agentDays[date] = ["Claude Code": claude, "Codex": codex]
        }
        var projects: [String: [String: Int64]] = [:]
        projects["ContextOS"] = ["Claude Code": 440, "Codex": 180]
        projects["웹사이트"] = ["Claude Code": 280]
        projects["아주 긴 이름을 가진 실험용 프로젝트 폴더"] = ["Codex": 80]
        projects["x"] = ["Codex": 20]
        snapshot.week = WeekUsage(agentDays: agentDays, projects: projects)
        model.concurrentUsage = snapshot
        model.todaySaved = 96_200; model.totalSaved = 1_240_000; model.queryCount = 38
        model.lastUpdated = Date()
        model.recent = (0..<5).map {
            UsageEvent(timestamp: Date().timeIntervalSince1970 - Double($0) * 60, project: "/fixture/ContextOS",
                       query: "메뉴바 달력 클릭 동작 수정 \($0)", selectedTokens: 1_200, fullTokens: 41_000,
                       contextScore: 90, fileCount: 4, omitted: $0 == 1 ? 2 : 0)
        }
        let todayKey = TimeKeys.localDay(Date().timeIntervalSince1970)
        model.contextUse = ContextUse.make(rows: [
            ToolCallDayRow(day: todayKey, project: "/fixture/ContextOS", tool: ToolCallCount.promptHook, totals: .init(calls: 24)),
            ToolCallDayRow(day: todayKey, project: "/fixture/ContextOS", tool: "read_optimized",
                           totals: .init(calls: 14, receiptSent: 9, receiptMatched: 8, bodiesElided: 11, incomplete: 1)),
            ToolCallDayRow(day: todayKey, project: "/fixture/웹사이트", tool: "get_project_rules", totals: .init(calls: 3)),
        ], clientRows: [ClientCallRow(day: todayKey, client: "Claude Code", calls: 17, lastCall: Date().timeIntervalSince1970 - 180)])
        model.agents = [
            .init(name: "Claude Code", present: true, connection: .configured(path: "/fixture/.claude.json"), promptHook: true),
            .init(name: "Codex", present: true, connection: .configured(path: "/fixture/config.toml")),
            .init(name: "Cursor", present: true),
        ]
        model.indexStatuses = [
            ProjectIndexStatus(root: "/fixture/ContextOS", state: .ready(files: 412), updatedAt: Date().addingTimeInterval(-120)),
            ProjectIndexStatus(root: "/fixture/웹사이트", state: .ready(files: 88), updatedAt: Date().addingTimeInterval(-7200),
                               recoveredAt: Date().addingTimeInterval(-86_400)),
            ProjectIndexStatus(root: "/fixture/실험", state: .missing),
        ]
        model.runtimeCheck = .matched(version: "2.1.0")
        let time = WorkTimeController(restoreConnections: false)
        let windows: [(Double, Double, NSAppearance.Name, Bool, MainDashboardPage)] = [
            (880, 980, .darkAqua, true, .today), (670, 1100, .aqua, false, .today), (1470, 860, .darkAqua, false, .today),
            (1100, 900, .aqua, true, .connections), (1100, 900, .darkAqua, true, .history)]
        for (width, height, scheme, named, page) in windows {
            let ui = DashboardUIState()
            ui.hidePrivateDetails = !named
            ui.windowPage = page
            let view = MainDashboardView(workTime: time).environmentObject(model).environmentObject(ui)
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            host.frame = .init(x: 0, y: 0, width: width, height: height)
            let win = NSWindow(contentRect: .init(x: -10000, y: -10000, width: width, height: height),
                               styleMask: .borderless, backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.appearance = NSAppearance(named: scheme)
            win.contentView = host
            win.layoutIfNeeded(); host.layoutSubtreeIfNeeded(); win.displayIfNeeded()
            if ProcessInfo.processInfo.environment["CONTEXTOS_MAIN_WINDOW_QA_DIR"] != nil {
                // Let the cards' entrance finish so the picture shows them.
                RunLoop.main.run(until: Date().addingTimeInterval(1.2))
                host.layoutSubtreeIfNeeded(); win.displayIfNeeded()
            }
            let bmp = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bmp)
            let png = try #require(bmp.representation(using: .png, properties: [:]))
            #expect(png.count > 1000)
            if let folder = ProcessInfo.processInfo.environment["CONTEXTOS_MAIN_WINDOW_QA_DIR"] {
                try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("Filled-\(page)-\(Int(width)).png"))
            }
            win.close()
        }
    }
    @Test func windowDockRevealsOnlyNearTheGlassOrTheBottomEdge() {
        let size = CGSize(width: 1000, height: 700)
        // Inset band 74pt high; glass 520pt wide, centred (240...760).
        func area(_ x: CGFloat, _ y: CGFloat, shown: Bool) -> DockReveal.Pointer {
            DockReveal.pointer(at: CGPoint(x: x, y: y), in: size, dockWidth: 520, band: 74, dockShown: shown)
        }
        #expect(DockReveal.pointer(at: nil, in: size, dockWidth: 520, band: 74, dockShown: false) == .outside)
        #expect(DockReveal.pointer(at: CGPoint(x: 10, y: 10), in: .zero, dockWidth: 520, band: 74, dockShown: true) == .outside)
        // On the glass, and within reach beside it.
        #expect(area(500, 660, shown: false) == .nearDock)
        #expect(area(240 - 40, 640, shown: false) == .nearDock)
        // Beside the glass but far from it: still the page, the glass stays down.
        #expect(area(60, 660, shown: false) == .onPage)
        // The bottom edge strip works anywhere, like the system Dock.
        #expect(area(20, 695, shown: false) == .nearDock)
        // Above the band is the page; the shown glass keeps a little slack.
        #expect(area(500, 610, shown: false) == .onPage)
        #expect(area(500, 610, shown: true) == .nearDock)
        #expect(area(500, 590, shown: true) == .onPage)
        // Scrolling hides the glass only while the pointer is on the page.
        #expect(DockReveal.hidesOnScroll(.onPage))
        #expect(!DockReveal.hidesOnScroll(.outside))
        #expect(!DockReveal.hidesOnScroll(.nearDock))
    }

    @Test func dashboardRendersLightAndDark() throws {
        _ = NSApplication.shared
        let model = DashboardModel(startServices: false)
        let time = WorkTimeController(restoreConnections: false)
        for (width, height, scheme) in [(880.0, 610.0, NSAppearance.Name.darkAqua), (670.0, 420.0, .aqua)] {
            let view = MainDashboardView(workTime: time).environmentObject(model).environmentObject(DashboardUIState())
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            host.frame = .init(x: 0, y: 0, width: width, height: height)
            let win = NSWindow(contentRect: .init(x: -10000, y: -10000, width: width, height: height),
                               styleMask: .borderless, backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.appearance = NSAppearance(named: scheme)
            win.contentView = host
            win.layoutIfNeeded(); host.layoutSubtreeIfNeeded(); win.displayIfNeeded()
            let bmp = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bmp)
            let png = try #require(bmp.representation(using: .png, properties: [:]))
            #expect(png.count > 1000)
            if let folder = ProcessInfo.processInfo.environment["CONTEXTOS_MAIN_WINDOW_QA_DIR"] {
                try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("Today-\(Int(width)).png"))
            }
            win.close()
        }
    }
}
