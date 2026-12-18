import SwiftUI
import AppKit
import CoreServices
import Combine
import WidgetKit
import ContextOSCore
import ContextOSUsage

@main
enum ContextOSApp {
    @MainActor static func main() {
        // AppKit owns every window. A transparent SwiftUI WindowGroup still
        // opens a real default window on URL/reopen events; hiding guessed
        // scene identifiers cannot make that lifecycle reliable.
        let application = NSApplication.shared
        // Keep the native Dock tile registered alongside the menu-bar status item.
        application.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

/// Owns the status-bar item and the popover. Using AppKit's `NSStatusItem` +
/// `NSPopover` (instead of SwiftUI's `MenuBarExtra`) gives us the popover
/// **arrow anchored to the mascot** — the window visibly points back to the
/// menu-bar icon, the way native status-bar apps do.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, ObservableObject {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private lazy var model = DashboardModel()
    private let usageWindow = UsageWindowController()
    private lazy var dashboardWindow = DashboardWindowController(model: model, ui: DashboardUIState())
    private var didLaunch = false
    private var pendingPage: DashboardUIState.Page?
    private var pendingDashboardWindow = false

    func application(_ application: NSApplication, open urls: [URL]) {
        let scheme = Bundle.main.object(forInfoDictionaryKey: "ContextOSURLScheme") as? String ?? "contextos"
        guard urls.contains(where: { WidgetSnapshotStore.accepts($0, scheme: scheme) }) else { return }
        if didLaunch { showUsage() } else { pendingPage = .usage }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if popover.isShown { popover.performClose(nil) }
        if didLaunch { openDashboardWindow() } else { pendingDashboardWindow = true }
        return false
    }
    func applicationWillFinishLaunching(_ notification: Notification) {
        pendingDashboardWindow = pendingDashboardWindow || Self.isInteractiveOpen(NSAppleEventManager.shared().currentAppleEvent)
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        !isUsageReview && Self.isInteractiveOpen(NSAppleEventManager.shared().currentAppleEvent)
    }
    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        guard applicationShouldOpenUntitledFile(sender) else { return false }
        if didLaunch { openDashboardWindow() } else { pendingDashboardWindow = true }
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillHide(_ notification: Notification) {
        dashboardUI.surfaceClosed()
        if !isUsageReview { dashboardWindow.hidePrivateDetails() }
    }

    static func isInteractiveOpen(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventClass == kCoreEventClass, event.eventID == kAEOpenApplication else { return false }
        if event.paramDescriptor(forKeyword: keyAELaunchedAsLogInItem) != nil
            || event.paramDescriptor(forKeyword: keyAELaunchedAsServiceItem) != nil { return false }
        if let launch = event.paramDescriptor(forKeyword: keyAEPropData) {
            if launch.enumCodeValue == keyAELaunchedAsLogInItem || launch.enumCodeValue == keyAELaunchedAsServiceItem { return false }
            if launch.paramDescriptor(forKeyword: keyAELaunchedAsLogInItem) != nil
                || launch.paramDescriptor(forKeyword: keyAELaunchedAsServiceItem) != nil { return false }
        }
        return true
    }
    private var isUsageReview: Bool {
        Bundle.main.bundleIdentifier == "com.contextos.review" || Bundle.main.bundleIdentifier == "com.contextos.timecandidate"
            || ProcessInfo.processInfo.arguments.contains("--usage-review")
    }
    private var reviewTitle: String {
        Bundle.main.bundleIdentifier == "com.contextos.timecandidate" ? "ContextOS · 시간 후보" : "ContextOS Review · 합성 데이터"
    }
    private func showUsage() {
        if isUsageReview {
            usageWindow.show(UsageReviewRoot(), title: reviewTitle)
        } else {
            dashboardUI.navigate(to: .usage)
            showPopover()
        }
    }
    private func showPage(_ page: DashboardUIState.Page) {
        if isUsageReview { showUsage(); return }
        dashboardUI.navigate(to: page)
        showPopover()
    }
    private lazy var mascot = MascotRenderer(state: model.mascot)
    private var subscriptions: Set<AnyCancellable> = []
    /// The panel's tab and open cards, which outlive its views.
    private let dashboardUI = DashboardUIState()
    /// Releases the panel's views once it has stayed shut for a while.
    private var panelRelease: Timer?
    private static let panelReleaseDelay: TimeInterval = 120

    /// A replaced app leaves each widget showing a timeline that the old code
    /// archived (45 minutes on 17 December) until something asks for a new one.
    /// The publisher skips unchanged data and so never asks; do it once per build.
    private static func reloadWidgetsAfterUpdate() {
        let key = "widgetReloadedForBuild"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        guard !build.isEmpty, UserDefaults.standard.string(forKey: key) != build else { return }
        UserDefaults.standard.set(build, forKey: key)
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.kind)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.reloadWidgetsAfterUpdate()
        defer {
            didLaunch = true
            if let page = pendingPage { pendingPage = nil; showPage(page) }
            else if !isUsageReview && (pendingDashboardWindow || Self.isInteractiveOpen(NSAppleEventManager.shared().currentAppleEvent)) { openDashboardWindow() }
            pendingDashboardWindow = false
        }
        let menu = NSMenu()
        let item = NSMenuItem(); menu.addItem(item)
        let appMenu = NSMenu(title: "ContextOS"); item.submenu = appMenu
        let openWindow = NSMenuItem(title: "대시보드를 창으로 열기", action: #selector(openDashboardWindow), keyEquivalent: "o")
        openWindow.keyEquivalentModifierMask = [.command, .shift]
        openWindow.target = self
        appMenu.addItem(openWindow)
        appMenu.addItem(.separator())
        for (index, page) in DashboardUIState.Page.primary.enumerated() {
            let pageItem = NSMenuItem(title: page.label, action: #selector(openPageFromMenu(_:)), keyEquivalent: String(index + 1))
            pageItem.target = self
            pageItem.tag = index
            appMenu.addItem(pageItem)
        }
        appMenu.addItem(.separator())
        let detail = NSMenuItem(title: "AI 사용 현황…", action: #selector(openUsageFromMenu), keyEquivalent: "")
        detail.target = self; appMenu.addItem(detail)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "ContextOS 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "윈도우")
        windowItem.submenu = windowMenu
        menu.addItem(windowItem)
        windowMenu.addItem(withTitle: "닫기", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "최소화", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "모두 앞으로 가져오기", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windowMenu
        if isUsageReview {
            let args = ProcessInfo.processInfo.arguments
            if let index = args.firstIndex(of: "--usage-render-dir"), args.indices.contains(index + 1) {
                do { try UsageReviewRenderer.render(to: URL(fileURLWithPath: args[index + 1])) }
                catch { NSLog("Usage review rendering failed: %@", error.localizedDescription) }
                NSApp.terminate(nil)
                return
            }
            usageWindow.show(UsageReviewRoot(), title: reviewTitle)
            return
        }
        dashboardUI.openWindow = { [weak self] in self?.openDashboardWindow() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.setAccessibilityLabel("ContextOS 대시보드")
            button.toolTip = "ContextOS 대시보드"
            button.imagePosition = .imageLeading
            button.action = #selector(togglePopover)
            button.target = self
            let size = MenuBarMascotArtwork.canvasSize
            let host = MascotHostView(frame: NSRect(origin: .zero, size: size))
            mascot.host = host
            host.onEnvironmentChange = { [weak self] in self?.mascot.environmentChanged() }
            button.addSubview(host)
            // Keep the layout placeholder fixed while the glyph animates.
            button.image = NSImage(size: size)
            button.imageHugsTitle = true
        }

        popover.behavior = .transient        // closes when you click away
        popover.animates = true
        // A transient popover also closes on click-away, which never goes
        // through togglePopover — so the "it's hidden now" signal comes from the
        // popover itself rather than from our own button handler.
        popover.delegate = self
        // The panel's views are built the first time it opens, not at launch —
        // see `schedulePanelRelease`.

        mascot.start()
        model.$health
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] health in self?.showHealth(health) }
            .store(in: &subscriptions)
        Publishers.CombineLatest(model.$todaySaved, AppSettings.shared.$showMenuBarSavings)
            .map { saved, show in AppSettings.menuBarSavingsText(saved: saved, show: show) }
            .removeDuplicates()
            .sink { [weak self] title in self?.statusItem.button?.attributedTitle = Self.menuBarTitle(title) }
            .store(in: &subscriptions)
    }

    /// Today's savings as the menu bar shows it: a notch smaller and a weight
    /// heavier than the bar's own text, so it reads as a figure beside 뭉치
    /// instead of a sentence, and takes less of a crowded bar.
    private static func menuBarTitle(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .kern: -0.1
        ])
    }

    private func showHealth(_ health: ContextHealth) {
        guard let button = statusItem?.button, let host = mascot.host else { return }
        host.show(health, dark: button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        let words: String? = switch health {
        case .active: "작동 중"
        case .idle: "연결됨, 최근 호출 없음"
        case .awaitingFirstCall: "연결됨, 첫 호출 대기"
        case .attention: "확인 필요"
        case .unknown: nil
        }
        let label = ["ContextOS 대시보드", words].compactMap { $0 }.joined(separator: " · ")
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }

    @objc private func openUsageFromMenu() { showUsage() }

    @objc private func openDashboardWindow() {
        guard !isUsageReview else { showUsage(); return }
        dashboardWindow.show(preferredScreen: statusItem?.button?.window?.screen)
    }

    @objc private func openPageFromMenu(_ sender: NSMenuItem) {
        guard DashboardUIState.Page.primary.indices.contains(sender.tag) else { return }
        dashboardUI.navigate(to: DashboardUIState.Page.primary[sender.tag])
        showPopover()
    }

    @objc private func togglePopover() {
        guard statusItem?.button != nil else { return }
        mascot.userInteracted()
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem?.button else { return }
        if !popover.isShown {
            popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            panelRelease?.invalidate()
            panelRelease = nil
            if popover.contentViewController == nil {
                // Two hosting views, not one: see `PopoverContentController`.
                popover.contentViewController = PopoverContentController(model: model, ui: dashboardUI)
            }
            if let controller = popover.contentViewController as? PopoverContentController {
                controller.prepare(for: button.window?.screen)
                popover.contentSize = controller.preferredContentSize
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            // Usage, agents and git only refresh while someone can see them.
            model.panelDidOpen()
            // NSPopover reuses its hosted view, so onAppear only fires once. Signal
            // the dashboard to replay the droplet melt-in on every open.
            NotificationCenter.default.post(name: .contextOSPopoverOpened, object: DashboardSurface.popover)
        }
    }
}

extension AppDelegate {
    /// NSPopover keeps its hosted view alive after dismissal, so the dashboard
    /// has to be told to stop animating; nothing else will.
    func popoverWillClose(_ notification: Notification) {
        dashboardUI.surfaceClosed()
    }

    func popoverDidClose(_ notification: Notification) {
        NotificationCenter.default.post(name: .contextOSPopoverClosed, object: DashboardSurface.popover)
        model.panelDidClose()
        schedulePanelRelease()
    }

    /// NSPopover holds on to its content view controller — and with it both
    /// SwiftUI trees, the calendar, the cards and 뭉치's metaball — for as long
    /// as the app runs, though the panel is on screen for seconds a day. Once
    /// it has stayed shut for a couple of minutes, let it all go; opening it
    /// again rebuilds it the way the very first open always did, and
    /// `dashboardUI` brings back the tab and the cards that were open.
    private func schedulePanelRelease() {
        panelRelease?.invalidate()
        let timer = Timer(timeInterval: Self.panelReleaseDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.popover.isShown else { return }
                self.popover.contentViewController = nil
                self.panelRelease = nil
            }
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        panelRelease = timer
    }
}

extension Notification.Name {
    static let contextOSPopoverOpened = Notification.Name("contextOSPopoverOpened")
    static let contextOSPopoverClosed = Notification.Name("contextOSPopoverClosed")
}

/// The menu-bar button owns layout and input. The glyph uses private layers
/// so their transforms never change the button's frame or hit target.
final class MascotHostView: NSView {
    let poseLayer = CALayer()
    let artworkLayer = CALayer()
    /// ContextOS's status as a small dot at the lower right, outside the pose
    /// layer so 뭉치's motion never moves it.
    let statusLayer = CALayer()
    var onEnvironmentChange: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer = CALayer()
        wantsLayer = true
        poseLayer.frame = bounds
        artworkLayer.frame = bounds
        artworkLayer.contentsGravity = .resizeAspect
        poseLayer.addSublayer(artworkLayer)
        layer?.addSublayer(poseLayer)
        let side: CGFloat = 6.5
        statusLayer.frame = CGRect(x: bounds.width - side - 0.5, y: 2.5, width: side, height: side)
        statusLayer.cornerRadius = side / 2
        statusLayer.borderWidth = 1
        statusLayer.isHidden = true
        layer?.addSublayer(statusLayer)
    }

    /// Green while agents use ContextOS, orange when something needs a look,
    /// and a quieter 뭉치 with no dot while it sits connected but unused.
    func show(_ health: ContextHealth, dark: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let color: NSColor? = switch health {
        case .active: NSColor(srgbRed: 0.204, green: 0.780, blue: 0.349, alpha: 1)
        case .attention: NSColor.systemOrange
        case .idle, .awaitingFirstCall, .unknown: nil
        }
        statusLayer.isHidden = color == nil
        statusLayer.backgroundColor = color?.cgColor
        statusLayer.borderColor = (dark ? NSColor.black : NSColor.white).withAlphaComponent(0.85).cgColor
        artworkLayer.opacity = health == .idle || health == .awaitingFirstCall ? 0.55 : 1
        CATransaction.commit()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onEnvironmentChange?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onEnvironmentChange?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onEnvironmentChange?()
    }
}

@MainActor
final class MascotRenderer {
    private struct ArtworkKey: Equatable {
        let scale: CGFloat
        let dark: Bool
        let tint: String
    }

    private enum Breath {
        case resting, working

        @MainActor var period: TimeInterval {
            self == .working ? 3 : MascotState.restBreathPeriod
        }
    }

    weak var host: MascotHostView?
    private let state: MascotState
    private let workPose = MascotState()
    private let settings = AppSettings.shared
    private var artworkKey: ArtworkKey?
    private var attached = false
    private var breath: Breath?
    private var breathTimer: Timer?

    private var screensAsleep = false
    private var screenLocked = false
    private var sessionInactive = false
    private var reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var subscriptions: Set<AnyCancellable> = []

    init(state: MascotState) {
        self.state = state
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        screenLocked = (session?["CGSSessionScreenIsLocked"] as? Bool) ?? false
        screensAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    func start() {
        guard subscriptions.isEmpty else { return }
        state.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMotion() }
            .store(in: &subscriptions)
        WorkTimeController.shared.$estimatedActivity
            .map { $0.phase == .active }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMotion() }
            .store(in: &subscriptions)
        settings.$mascotMotion
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMotion() }
            .store(in: &subscriptions)
        settings.$mascotTint
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.environmentChanged() }
            .store(in: &subscriptions)
        observeScreens()
        environmentChanged()
    }

    func environmentChanged() {
        guard let host else { return }
        let isAttached = host.window != nil
        if let window = host.window {
            let appearance = host.superview?.effectiveAppearance ?? host.effectiveAppearance
            let key = ArtworkKey(scale: window.backingScaleFactor,
                                 dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
                                 tint: settings.mascotTint)
            if artworkKey != key,
               let image = MenuBarMascotArtwork.image(hex: key.tint, dark: key.dark, scale: key.scale) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                host.artworkLayer.contentsScale = key.scale
                host.artworkLayer.contents = image
                CATransaction.commit()
                artworkKey = key
            }
        }
        guard isAttached != attached else { return }
        attached = isAttached
        updateMotion()
    }

    func userInteracted() {
        setSuspended(asleep: false, locked: false, inactive: false)
    }

    private func updateMotion() {
        guard let host else { return }
        let motion = settings.mascotMotion
        let animates = attached && !screensAsleep && !screenLocked && !sessionInactive
            && !reducedMotion && motion != .off
        let now = Date()
        let developing = WorkTimeController.shared.estimatedActivity.phase == .active
        workPose.setWorking(state.isWorking || developing, now: now)
        updatePose(on: host.poseLayer, animates: animates, at: now)

        let next: Breath? = animates ? (workPose.isWorking ? .working : motion.breathes ? .resting : nil) : nil
        if !animates { host.artworkLayer.removeAnimation(forKey: "breath") }
        guard next != breath else { return }
        breathTimer?.invalidate()
        breathTimer = nil
        breath = next
        if let next {
            startBreath(next)
            let timer = Timer(timeInterval: next.period, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.startBreath(next) }
            }
            // The compositor handles the pulse. Wake the app once per cycle.
            timer.tolerance = 0.15
            RunLoop.main.add(timer, forMode: .common)
            breathTimer = timer
        } else if animates, let current = host.artworkLayer.presentation()?.transform {
            let settle = CABasicAnimation(keyPath: "transform")
            settle.fromValue = NSValue(caTransform3D: current)
            settle.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            settle.duration = 0.18
            settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
            settle.preferredFrameRateRange = CAFrameRateRange(minimum: 12, maximum: 30, preferred: 24)
            host.artworkLayer.add(settle, forKey: "breath")
        } else {
            host.artworkLayer.removeAnimation(forKey: "breath")
        }
    }

    private func startBreath(_ breath: Breath) {
        guard self.breath == breath, let layer = host?.artworkLayer else { return }
        let current = layer.presentation()?.transform ?? CATransform3DIdentity
        let working = breath == .working
        let pulse = CAKeyframeAnimation(keyPath: "transform")
        let frames: [CATransform3D]
        if working {
            // Keep the base nearly level while the top visibly lowers and rises.
            let gather = CGAffineTransform(translationX: 0, y: -0.25).scaledBy(x: 1.035, y: 0.965)
            let stretch = CGAffineTransform(translationX: 0, y: 1.05).scaledBy(x: 0.97, y: 1.14)
            frames = [current, CATransform3DMakeAffineTransform(gather),
                      CATransform3DMakeAffineTransform(stretch), CATransform3DIdentity]
            pulse.keyTimes = [0, 0.15, 0.48, 1]
        } else {
            frames = [current, CATransform3DMakeScale(0.98, 1.045, 1), CATransform3DIdentity]
            pulse.keyTimes = [0, NSNumber(value: MascotState.breathPeakFraction), 1]
        }
        pulse.values = frames.map { NSValue(caTransform3D: $0) }
        let easing = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.timingFunctions = Array(repeating: easing, count: frames.count - 1)
        // Each breath has a quiet pause, with no animation registered between pulses.
        pulse.duration = breath.period * (working ? 0.68 : MascotState.breathActiveFraction)
        pulse.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 24, preferred: working ? 24 : 18)
        layer.add(pulse, forKey: "breath")
    }

    private func updatePose(on layer: CALayer, animates: Bool, at now: Date) {
        let current = layer.presentation()?.transform ?? layer.transform
        let target = poseTransform(work: workPose.isWorking ? 1 : 0, nod: 0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()
        guard animates else {
            layer.removeAnimation(forKey: "pose")
            return
        }

        let workEnd = workPose.isWorkTransitioning(at: now) ? workPose.workTransitionEnd ?? now : now
        let nodEnd = state.isNodding(at: now)
            ? state.optimizationCompletedAt?.addingTimeInterval(MascotState.nodDuration) ?? now : now
        let duration = max(workEnd, nodEnd).timeIntervalSince(now)
        guard duration > 0 else {
            layer.removeAnimation(forKey: "pose")
            return
        }
        // Join the same progress curves as the dashboard, including when work
        // reverses or a completion arrives partway through a posture change.
        let samples = 8
        var transforms = [NSValue(caTransform3D: current)]
        for step in 1...samples {
            let instant = now.addingTimeInterval(duration * Double(step) / Double(samples))
            let transform = step == samples ? target
                : poseTransform(work: workPose.workProgress(at: instant), nod: state.nodProgress(at: instant))
            transforms.append(NSValue(caTransform3D: transform))
        }
        let gesture = CAKeyframeAnimation(keyPath: "transform")
        gesture.values = transforms
        gesture.duration = duration
        gesture.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        layer.add(gesture, forKey: "pose")
    }

    private func poseTransform(work: Double, nod: Double) -> CATransform3D {
        CATransform3DMakeAffineTransform(
            CGAffineTransform(translationX: 0, y: 0.55 * work - 0.8 * nod)
                .rotated(by: -0.055 * work + 0.035 * nod)
                .scaledBy(x: 1.03 - 0.08 * work + 0.035 * nod, y: 0.96 + 0.12 * work - 0.07 * nod))
    }

    private func setSuspended(asleep: Bool? = nil, locked: Bool? = nil, inactive: Bool? = nil) {
        let wasSuspended = screensAsleep || screenLocked || sessionInactive
        if let asleep { screensAsleep = asleep }
        if let locked { screenLocked = locked }
        if let inactive { sessionInactive = inactive }
        guard wasSuspended != (screensAsleep || screenLocked || sessionInactive) else { return }
        updateMotion()
    }

    private func observeScreens() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        func on(_ center: NotificationCenter, _ name: Notification.Name,
                _ body: @escaping @MainActor (MascotRenderer) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { body(self) } }
            }
            observers.append((center, token))
        }
        on(workspace, NSWorkspace.screensDidSleepNotification) { $0.setSuspended(asleep: true) }
        on(workspace, NSWorkspace.screensDidWakeNotification) { $0.setSuspended(asleep: false) }
        on(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.setSuspended(locked: true) }
        on(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.setSuspended(locked: false) }
        on(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.setSuspended(inactive: true) }
        on(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.setSuspended(inactive: false) }
        on(workspace, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification) { renderer in
            renderer.reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            renderer.updateMotion()
        }
    }
}
