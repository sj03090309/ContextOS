import AppKit
import SwiftUI

/// A resizable main dashboard sharing the menu bar’s existing model. Available to
/// everyone through the footer, app menu and reopening ContextOS from Finder.
@MainActor
final class DashboardWindowController: NSObject, NSWindowDelegate {
    private let model: DashboardModel
    private let ui: DashboardUIState
    private(set) var window: NSWindow?
    private let workTime: WorkTimeController
    private let trackVisibility: Bool

    init(model: DashboardModel, ui: DashboardUIState = DashboardUIState(), workTime: WorkTimeController? = nil, trackVisibility: Bool = true) {
        self.model = model
        self.ui = ui
        self.workTime = workTime ?? .shared
        self.trackVisibility = trackVisibility
    }

    func show(preferredScreen: NSScreen?, activate: Bool = true) {
        if let window {
            if activate { present(window) }
            return
        }
        let content = NSHostingController(rootView: MainDashboardView(workTime: workTime)
            .environmentObject(model).environmentObject(ui))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 610),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.contentMinSize = NSSize(width: 670, height: 420)
        window.title = "ContextOS"
        window.identifier = NSUserInterfaceItemIdentifier("contextos-dashboard")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = content
        window.setFrameAutosaveName("ContextOSDashboard")
        if !window.setFrameUsingName("ContextOSDashboard") {
            if let screen = preferredScreen ?? NSScreen.main {
                let frame = screen.visibleFrame
                window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2,
                                              y: frame.midY - window.frame.height / 2))
            } else { window.center() }
        }
        self.window = window
        if activate { present(window) }
    }

    private func present(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        didOpen()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func didOpen() {
        guard trackVisibility else { return }
        model.panelDidOpen(.window)
        NotificationCenter.default.post(name: .contextOSPopoverOpened, object: DashboardSurface.window)
    }

    func hidePrivateDetails() { ui.hidePrivateDetails = true }

    private func didClose() {
        guard trackVisibility else { return }
        model.panelDidClose(.window)
        NotificationCenter.default.post(name: .contextOSPopoverClosed, object: DashboardSurface.window)
    }

    func windowWillClose(_ notification: Notification) { hidePrivateDetails(); didClose() }
    func windowWillMiniaturize(_ notification: Notification) { hidePrivateDetails() }
    func windowDidMiniaturize(_ notification: Notification) { didClose() }
    func windowDidDeminiaturize(_ notification: Notification) { didOpen() }
}
