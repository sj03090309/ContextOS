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
        #expect(owner.prepareConnection(agent: old.agent.rawValue) { old } == nil)
        owner.hidePrivateDetails = false
        var resume: CheckedContinuation<Void, Never>?
        let first = try #require(owner.prepareConnection(agent: old.agent.rawValue) {
            await withCheckedContinuation { resume = $0 }
            return old
        })
        while resume == nil { await Task.yield() }
        #expect(owner.prepareConnection(agent: new.agent.rawValue) { new } == nil)
        owner.hidePrivateDetails = true
        owner.hidePrivateDetails = false
        let latest = try #require(owner.prepareConnection(agent: new.agent.rawValue) { new })
        await latest.value
        resume?.resume()
        await first.value
        #expect(owner.connectionPreview?.id == new.id)
        #expect(other.connectionPreview == nil)
        owner.hidePrivateDetails = true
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
        popoverUI.hidePrivateDetails = true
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
