import SwiftUI
import AppKit
import ContextOSUsage
import ContextOSCore

/// The ContextOS brand palette — the ink + cream of the app icon (뭉치 in cream
/// on a charcoal tile), used consistently across the dashboard.
enum Brand {
    static let cream = Color(red: 0.937, green: 0.906, blue: 0.839)      // #EFE7D6
    static let ink = Color(red: 0.090, green: 0.090, blue: 0.106)        // #17171B
    static let canvas = adaptive(
        dark: NSColor(srgbRed: 0.090, green: 0.090, blue: 0.110, alpha: 1),     // #17171C
        light: NSColor(srgbRed: 0.949, green: 0.957, blue: 0.965, alpha: 1))    // #F2F4F6
    static let surface = adaptive(
        dark: NSColor(srgbRed: 0.137, green: 0.137, blue: 0.165, alpha: 1),     // #23232A
        light: NSColor.white)
    /// A tile or icon chip resting on a surface.
    static let soft = adaptive(
        dark: NSColor(srgbRed: 0.176, green: 0.176, blue: 0.212, alpha: 1),     // #2D2D36
        light: NSColor(srgbRed: 0.949, green: 0.957, blue: 0.965, alpha: 1))
    static let caution = adaptive(dark: .systemOrange, light: .systemBrown)

    /// An appearance-adaptive color: `dark` in dark mode, `light` in light mode.
    static func adaptive(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    private static let creamNS = NSColor(calibratedRed: 0.937, green: 0.906, blue: 0.839, alpha: 1)
    private static let inkNS = NSColor(calibratedRed: 0.090, green: 0.090, blue: 0.106, alpha: 1)

    /// Monochrome accent that reads on both appearances: cream on dark, ink on
    /// light — literally the two icon colors, so contrast is always high.
    static let accent = adaptive(dark: creamNS, light: inkNS)

    /// Whatever sits on an `accent` fill: ink on cream, cream on ink.
    static let onAccent = adaptive(dark: inkNS, light: creamNS)

    /// Claude Code's share in every bar and dot — Anthropic's clay.
    static let claude = Color(red: 0.851, green: 0.467, blue: 0.341)    // #D97757
    /// Codex's share: a clear blue, a step deeper on the light panel.
    static let codex = adaptive(
        dark: NSColor(calibratedRed: 0.478, green: 0.655, blue: 1.0, alpha: 1),     // #7AA7FF
        light: NSColor(calibratedRed: 0.231, green: 0.482, blue: 0.918, alpha: 1))  // #3B7BEA
    /// "Configured", "saved", "working" — a soft green that stays legible.
    static let positive = adaptive(
        dark: NSColor(calibratedRed: 0.651, green: 0.902, blue: 0.718, alpha: 1),   // #A6E6B7
        light: NSColor(calibratedRed: 0.118, green: 0.557, blue: 0.243, alpha: 1))  // #1E8E3E
    static let positiveDot = Color(red: 0.490, green: 0.863, blue: 0.588)          // #7DDC96
    /// Deleted lines — a muted red that reads on both appearances.
    static let negative = adaptive(
        dark: NSColor(calibratedRed: 1.0, green: 0.541, blue: 0.502, alpha: 1),     // #FF8A80
        light: NSColor(calibratedRed: 0.788, green: 0.196, blue: 0.180, alpha: 1))  // #C9322E

    static func color(forAgent agent: String) -> Color {
        switch agent {
        case "Claude Code": return claude
        case "Codex": return codex
        default: return .secondary
        }
    }
}

/// The lists inside dashboard history.
enum DashboardTab: Hashable, CaseIterable {
    case files, activity

    var label: String {
        switch self {
        case .files: return "프로젝트"
        case .activity: return "최적화 기록"
        }
    }
}

/// What the panel was showing — the tab, the cards that were open, the month
/// and day picked on the calendar.
///
/// Kept outside the views so it outlives them: the panel's views are released
/// while it stays closed (see `AppDelegate.schedulePanelRelease`) and rebuilt
/// on the next open, which should come back exactly as it was left.
@MainActor
final class DashboardUIState: ObservableObject {
    enum SettingsDestination: Hashable { case privacy, time }

    /// Home, connections and history sit in the dock; usage and time open
    /// from home's rows and lead back to it.
    enum Page: String, CaseIterable {
        case overview = "홈", connections = "연결", history = "기록", usage = "AI 사용량", time = "코딩한 시간"

        static let primary: [Self] = [.overview, .connections, .history]
        var label: String { rawValue }
        var position: Int { Self.allCases.firstIndex(of: self) ?? 0 }
        var isSecondary: Bool { !Self.primary.contains(self) }
        var symbol: String {
            switch self {
            case .overview: "house"
            case .connections: "link"
            case .history: "calendar"
            case .usage: "chart.bar"
            case .time: "clock"
            }
        }
    }
    @Published var page: Page = .overview {
        willSet {
            if newValue != page { navigatingForward = newValue.position > page.position }
        }
    }
    // Updated with the selection, so every navigation entry (tabs, cards and
    // public menu commands) uses the same spatial relationship.
    private(set) var navigatingForward = true
    @Published var overviewExpanded = false
    @Published var usageExpanded = false
    @Published var panelHeight: CGFloat = 520
    @Published var tab: DashboardTab = .files
    @Published var expanded: Set<String> = []   // expanded project cards
    /// Months back from the current one.
    @Published var monthOffset = 0
    @Published var selectedDay: String?
    @Published var showSettings = false
    private(set) var settingsDestination: SettingsDestination?
    /// The one period every figure on home follows.
    @Published var period: DashboardPeriod = .week
    /// The main window's page; the popover uses `page`.
    @Published var windowPage: MainDashboardPage = .today
    // Display only: never mutates the project store, history or usage snapshot.
    // Safe by default when this release preview is shared or screen recorded.
    /// Display only: what names and paths show. Connection actions work either way.
    @Published var hidePrivateDetails = true

    /// The surface closed: details hide again, and a preview or passing notice
    /// from before cannot appear when it reopens. A notice that asks for a next
    /// step (restart the tool) stays: closing the popover to go and restart the
    /// tool is exactly what it asked for. It names no path or project.
    func surfaceClosed() {
        hidePrivateDetails = true
        pendingPreview?.cancel()
        pendingPreview = nil
        preparingAgent = nil
        connectionPreview = nil
        if !noticeIsSticky { dismissNotice() }
    }
    @Published var connectionPreview: ConnectionPreview?
    @Published private(set) var preparingAgent: String?
    @Published private(set) var notice: String?
    /// The notice stays until dismissed (or until `noticeAwaitsCall` is met).
    @Published private(set) var noticeIsSticky = false
    /// A sticky notice also clears itself once this agent calls after this time.
    private(set) var noticeAwaitsCall: (agent: String, after: Date)?
    private var pendingPreview: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?

    @discardableResult
    func prepareConnection(agent: String, load: @escaping @MainActor () async throws -> ConnectionPreview) -> Task<Void, Never>? {
        guard pendingPreview == nil, connectionPreview == nil else { return nil }
        preparingAgent = agent
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result: Result<ConnectionPreview, Error>
            do { result = .success(try await load()) }
            catch { result = .failure(error) }
            // Closing and reopening this same surface can already have started a new request.
            guard !Task.isCancelled, let self else { return }
            self.pendingPreview = nil
            self.preparingAgent = nil
            switch result {
            case .success(let preview): self.connectionPreview = preview
            case .failure(let error): self.showNotice(error.localizedDescription)
            }
        }
        pendingPreview = task
        return task
    }

    /// A passing confirmation fades after six seconds. A notice that asks the
    /// user to do something next is `sticky`: it stays until they dismiss it,
    /// or — with `awaitingCallFrom` — until that agent's first call arrives.
    func showNotice(_ text: String, sticky: Bool = false, awaitingCallFrom agent: String? = nil,
                    now: Date = Date()) {
        notice = text
        noticeIsSticky = sticky
        noticeAwaitsCall = sticky ? agent.map { ($0, now) } : nil
        noticeTask?.cancel()
        noticeTask = nil
        guard !sticky else { return }
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { self?.dismissNotice() }
        }
    }

    func dismissNotice() {
        noticeTask?.cancel()
        noticeTask = nil
        notice = nil
        noticeIsSticky = false
        noticeAwaitsCall = nil
    }

    /// Clears a restart notice once the connected agent has really called.
    func resolveNotice(with use: ContextUse) {
        guard let awaited = noticeAwaitsCall,
              let last = use.clients[awaited.agent]?.lastCall, last > awaited.after else { return }
        dismissNotice()
    }
    /// Wired by the app's public window command; no independent data source.
    var openWindow: (() -> Void)?

    func openSettings(at destination: SettingsDestination? = nil) {
        settingsDestination = destination
        showSettings = true
        windowPage = .settings
    }

    /// Public menu and widget routes reveal their destination even when a
    /// settings overlay was left open, including routes to the current page.
    func navigate(to destination: Page) {
        showSettings = false
        settingsDestination = nil
        page = destination
        switch destination {
        case .connections: windowPage = .connections
        case .history: windowPage = .history
        case .overview: windowPage = .today
        case .usage, .time: break
        }
    }
}

/// Live activity stays visible above the overview, usage, and development time pages.
struct DashboardView: View {
    @EnvironmentObject var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState
    @Environment(\.accessibilityReduceMotion) private var reduced
    // The time cards observe their own controller so a ticking duration does
    // not invalidate the calendar and every other dashboard section.
    let workTime: WorkTimeController
    private let surface: DashboardSurface

    init(workTime: WorkTimeController = .shared, surface: DashboardSurface = .popover) {
        self.workTime = workTime
        self.surface = surface
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                LiveHeader(live: model.live, mascot: model.mascot,
                           agentLogCollectionEnabled: model.agentLogCollectionEnabled,
                           hidePrivateDetails: ui.hidePrivateDetails, surface: surface,
                           health: model.health, lastCall: model.contextUse.lastCall)
                PanelHeaderActions(surface: surface)
                    .padding(.trailing, 10)
                    .padding(.top, DashboardLayout.mascotTop - 6)
            }
            .fixedSize(horizontal: false, vertical: true)

            if ui.page.isSecondary, !ui.showSettings {
                backBar.padding(.horizontal, 16).padding(.top, 4)
            }

            ZStack(alignment: .top) {
                if ui.showSettings {
                    SettingsOverlay(workTime: workTime)
                        .transition(PanelMotion.overlay(reduced: reduced))
                } else {
                    pageContent
                        .id(ui.page)
                        .transition(PanelMotion.page(reduced: reduced, forward: ui.navigatingForward))
                }
            }
            .padding(.top, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(PanelMotion.navigation(reduced: reduced), value: ui.page)
            // Content scrolls beneath the glass rather than stopping above it.
            .safeAreaInset(edge: .bottom, spacing: 0) { PanelDock() }
        }
        .frame(width: DashboardLayout.width, height: ui.panelHeight)
        .tint(Brand.accent)
        .background(SoftBackdrop())
        .animation(PanelMotion.response(reduced: reduced), value: ui.showSettings)
        .transaction { if reduced { $0.animation = nil; $0.disablesAnimations = true } }
        .onAppear { model.setHistoryVisible(ui.page == .history, surface: surface) }
        .onChange(of: ui.page) { _, page in
            model.setHistoryVisible(page == .history, surface: surface)
            loadSelectedHistoryDay()
        }
        .onReceive(NotificationCenter.default.publisher(for: .contextOSPopoverOpened)) { notification in
            guard notification.object as? DashboardSurface == surface else { return }
            loadSelectedHistoryDay()
        }
        .sheet(item: $ui.connectionPreview) { preview in
            ConnectionPreviewSheet(preview: preview)
                .environmentObject(model).environmentObject(ui)
        }
    }

    private func loadSelectedHistoryDay() {
        guard ui.page == .history, let selectedDay = ui.selectedDay else { return }
        model.loadDetail(for: selectedDay)
    }

    private var backBar: some View {
        ZStack(alignment: .leading) {
            Text(ui.page.label)
                .font(.system(size: 13, weight: .bold))
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
            Button { ui.navigate(to: .overview) } label: {
                Label("홈", systemImage: "chevron.left")
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.trailing, 8)
                    .frame(height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PanelPressStyle())
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("대시보드로 돌아가기")
        }
        .frame(height: 30)
    }

    @ViewBuilder
    private var pageContent: some View {
        switch ui.page {
        case .overview:
            PopoverHome(workTime: workTime, compact: ui.panelHeight < 480, surface: surface)
        case .connections:
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    RuntimeCheckRow(compact: true)
                    AgentsList(compact: true)
                    LogCollectionToggle(compact: true)
                    LargeReadToggle(compact: true)
                    LongSessionNoticeToggle(compact: true)
                    SlimToggle(compact: true)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
        case .usage:
            PopoverUsageDetail()
        case .time:
            WorkTimePanel(model: workTime, compact: true)
        case .history:
            historyPage
        }
    }

    private var historyPage: some View {
        ScrollView {
            VStack(spacing: 10) {
                CalendarCard()
                PanelTabBar(selection: $ui.tab)
                ZStack(alignment: .top) {
                    switch ui.tab {
                    case .files: ProjectsList()
                    case .activity: ActivityList()
                    }
                }
                .animation(PanelMotion.feedback(reduced: reduced), value: ui.tab)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
    }
}

// MARK: - Shared surfaces

extension View {
    /// A content card: a solid, borderless surface with the corner radius asked for.
    func dashboardCard(radius: CGFloat = 16, padding: CGFloat = 12) -> some View {
        self
            .padding(padding)
            .background(Brand.surface,
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}
