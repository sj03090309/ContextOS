import SwiftUI
import AppKit
import ContextOSUsage
import ContextOSCore

/// The main window's pages, the same set the popover's dock offers.
enum MainDashboardPage: String, CaseIterable {
    case today = "홈", connections = "연결", history = "기록", settings = "설정"
    var icon: String {
        switch self {
        case .today: "house"
        case .connections: "link"
        case .history: "calendar"
        case .settings: "gearshape"
        }
    }
}

/// Keep live claims narrower than what the local records prove.
enum MainDashboardEvidence {
    static func tokenTotal(_ snapshot: WidgetUsageSnapshot, collection: Bool, fresh: Bool) -> Int64? {
        guard !snapshot.isSample, collection, fresh else { return nil }
        return snapshot.today
    }
    static func collectionDetail(_ snapshot: WidgetUsageSnapshot, collection: Bool, fresh: Bool) -> String {
        guard collection else { return "로컬 로그 집계 꺼짐" }
        guard fresh, !snapshot.isSample, !snapshot.providers.isEmpty else { return "최신 집계 확인 중" }
        return snapshot.health == "로컬 기록 집계" ? "Codex · Claude Code 로컬 기록" : snapshot.health
    }
    static func sessionLine(working: Int, waiting: Int) -> String {
        if working > 0 { return "작업 중 \(working)개" }
        if waiting > 0 { return "응답 대기 \(waiting)개" }
        return "진행 중으로 확인된 작업 없음"
    }
}

struct MainDashboardView: View {
    @EnvironmentObject private var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState
    // Only the development-time card observes the clock, so a ticking duration
    // does not redraw the chart and lists.
    let workTime: WorkTimeController
    var openBuildLog: (_ hidePrivateDetails: Bool) -> Void = { BuildLogWindow.show(hidePrivateDetails: $0) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch ui.windowPage {
                case .today:
                    TodayDashboard(workTime: workTime)
                case .connections: connections
                case .history: MainHistoryPage()
                case .settings: settings
                }
            }.frame(maxWidth: 1040, alignment: .leading)
                .padding(.horizontal, 32).padding(.top, 24).padding(.bottom, 20)
                .frame(maxWidth: .infinity)
        }
        // Content scrolls beneath the glass rather than stopping above it, and
        // the glass rides down out of the way while the page is in use.
        .modifier(AutoHidingDock { MainDashboardDock() })
        .background(SoftBackdrop().ignoresSafeArea())
        .tint(Brand.accent)
        .background {
            // The shortcut the settings page shows, as the popover registers it.
            Button("빌드 로그") { openBuildLog(ui.hidePrivateDetails) }
                .keyboardShortcut("b", modifiers: .command)
                .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
        .onAppear { model.setHistoryVisible(ui.windowPage == .history, surface: .window) }
        .onChange(of: ui.windowPage) { _, page in model.setHistoryVisible(page == .history, surface: .window) }
        .sheet(item: $ui.connectionPreview) { preview in
            ConnectionPreviewSheet(preview: preview).environmentObject(model).environmentObject(ui)
        }
    }

    private func pageHeader(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 24, weight: .bold)).accessibilityAddTraits(.isHeader)
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var connections: some View {
        VStack(alignment: .leading, spacing: 12) {
            pageHeader("연결", "설정 여부와 실제 호출을 따로 보여줘요. 개인 정보 숨김은 경로만 가리고 연결 버튼은 막지 않아요.")
            RuntimeCheckRow()
            AgentsList()
            LogCollectionToggle()
            LargeReadToggle()
            LongSessionNoticeToggle()
            SlimToggle()
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            pageHeader("설정", "뭉치, 코딩 시간, 위젯, 개인 정보와 앱 설정")
            SettingsOverlay(workTime: workTime, showsClose: false)
                .frame(maxWidth: 560, alignment: .leading)
        }
    }
}

/// The main window's history: the month, the picked day's figures and the
/// project and delivery lists the popover also has.
private struct MainHistoryPage: View {
    @EnvironmentObject private var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("기록").font(.system(size: 24, weight: .bold)).accessibilityAddTraits(.isHeader)
                Text("팝오버와 같은 달력·프로젝트·전달 기록").font(.subheadline).foregroundStyle(.secondary)
                if let warning = UsageNotices.formatWarning(agents: model.usageFormatWarningAgents) {
                    UsageNoticeLines(notices: [UsageNotice(text: warning, caution: true)], size: DashboardFont.caption)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 10) {
                    CalendarCard().frame(minWidth: 380)
                    DayContextCard().frame(width: 300)
                }
                VStack(spacing: 10) { CalendarCard(); DayContextCard() }
            }
            VStack(alignment: .leading, spacing: 10) {
                PanelTabBar(selection: $ui.tab).frame(maxWidth: 360)
                switch ui.tab {
                case .files: ProjectsList()
                case .activity: ActivityList()
                }
            }
            .animation(PanelMotion.feedback(reduced: reduced), value: ui.tab)
        }
        .onAppear(perform: loadPickedDay)
        // The window keeps its views, so opening it again is not an appearance.
        .onReceive(NotificationCenter.default.publisher(for: .contextOSPopoverOpened)) { notification in
            if notification.object as? DashboardSurface == .window { loadPickedDay() }
        }
    }

    private func loadPickedDay() {
        if let day = ui.selectedDay { model.loadDetail(for: day) }
    }
}

/// ContextOS's own figures for the day picked on the calendar, or today.
struct DayContextCard: View {
    @EnvironmentObject private var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState

    var body: some View {
        let day = ui.selectedDay ?? TimeKeys.localDay(Date().timeIntervalSince1970)
        let figures = model.contextUse.byDay[day] ?? ContextUse.Figures()
        let tokens = model.tokensByDay[day]
        VStack(alignment: .leading, spacing: 10) {
            Text(ui.selectedDay == nil ? "오늘" : CalendarCard.dayTitle(day))
                .font(.headline).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                tile("파일 안내 → AI의 요청", "\(figures.hints) → \(figures.calls)")
                tile(ContextTerms.receipt, "\(figures.receiptSent) / \(figures.reads)")
                    .help(ContextTerms.receiptExplanation(sent: figures.receiptSent, reads: figures.reads))
                tile(ContextTerms.incomplete, "\(figures.incomplete)회", warn: figures.incomplete > 0)
                tile("AI 사용량", tokens.map { TokenEstimator.korean($0) } ?? "기록 없음")
            }
            if let memory = figures.memoryLine {
                Label(memory, systemImage: "bookmark").font(.caption).foregroundStyle(.secondary)
            }
            if figures.isEmpty {
                Text("이날 기록된 ContextOS 호출이 없어요.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardCard(radius: 22, padding: 16)
    }

    private func tile(_ title: String, _ value: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 17, weight: .semibold).monospacedDigit())
                .foregroundStyle(warn ? Brand.caution : Color.primary)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Brand.soft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// The window's floating chrome: page tabs in one glass capsule, and the two
/// actions that act on the whole window as separate glass buttons beside it.
private struct MainDashboardDock: View {
    @EnvironmentObject private var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Namespace private var highlight
    @State private var refreshTurn = 0.0

    var body: some View {
        GlassCluster {
            HStack(spacing: GlassDock.gap) {
                tabs
                privacy
                refresh
            }
        }
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(MainDashboardPage.allCases, id: \.self) { item in
                let selected = ui.windowPage == item
                Button { ui.windowPage = item } label: {
                    Label(item.rawValue, systemImage: item.icon)
                        .lineLimit(1)
                        .fixedSize()
                        .symbolVariant(selected ? .fill : .none)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        // Secondary text fades into the glass; keep inactive tabs readable.
                        .foregroundStyle(selected ? Brand.accent : Color.primary.opacity(0.72))
                        .padding(.horizontal, 16)
                        .frame(minHeight: GlassDock.inlineTab)
                        .background {
                            if selected {
                                DockSelection().matchedGeometryEffect(id: "window-dock-highlight", in: highlight)
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(PanelPressStyle())
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        // Only the highlight springs; the page itself switches at once.
        .animation(PanelMotion.rubber(reduced: reduced), value: ui.windowPage)
        .padding(GlassDock.inset)
        .glassCapsule()
    }

    /// Display only: hides project names, paths and requests in this window.
    private var privacy: some View {
        let hidden = ui.hidePrivateDetails
        return DockCircleButton(symbol: hidden ? "eye.slash" : "eye",
                                help: hidden ? "개인 정보 표시" : "개인 정보 숨기기",
                                tint: hidden ? Color.primary.opacity(0.72) : Brand.accent) {
            ui.hidePrivateDetails.toggle()
        }
        .accessibilityValue(hidden ? "숨김" : "표시 중")
    }

    /// Rereads the local AI logs and project records; nothing is fetched remotely.
    private var refresh: some View {
        DockCircleButton(symbol: "arrow.clockwise", help: "로컬 기록 다시 읽기 (⌘R)",
                         tint: Color.primary.opacity(0.72), rotation: .degrees(refreshTurn)) {
            refreshTurn += 360
            model.refresh()
        }
        .keyboardShortcut("r", modifiers: .command)
    }
}

/// Where the pointer is, for the window dock. The dock comes back when the
/// pointer reaches the glass (or the window's bottom edge) or leaves the
/// window, and rides down while the pointer works on the page above it.
enum DockReveal {
    enum Pointer: Equatable { case outside, nearDock, onPage }

    /// Room the pointer may drift past the glass before it leaves, so a pointer
    /// resting on the glass's rim cannot make it bob.
    static let slack: CGFloat = 24
    /// Sideways reach of the reveal area beyond the glass on each side.
    static let reach: CGFloat = 48
    /// A strip along the whole bottom edge also brings the glass back, as the
    /// system Dock does, for a pointer that does not aim at the centre.
    static let edge: CGFloat = 14
    /// A pointer crossing the page on its way elsewhere does not send the glass
    /// down; one that stays on the page this long does.
    static let hideDelay: Duration = .milliseconds(320)

    /// - Parameters:
    ///   - size: the window content the pointer is measured in.
    ///   - dockWidth: the glass's own width; it sits centred.
    ///   - band: height of the bottom inset that holds the glass and its margins.
    static func pointer(at location: CGPoint?, in size: CGSize, dockWidth: CGFloat,
                        band: CGFloat, dockShown: Bool) -> Pointer {
        guard let location, size.width > 0, size.height > 0 else { return .outside }
        if location.y >= size.height - edge { return .nearDock }
        let slack = dockShown ? Self.slack : 0
        let top = size.height - max(0, band) - slack
        let halfWidth = max(0, dockWidth) / 2 + reach + slack
        return location.y >= top && abs(location.x - size.width / 2) <= halfWidth ? .nearDock : .onPage
    }

    /// Scrolling is using the page when the pointer is on it. A pointer on the
    /// glass, or not seen yet (a window opened under a still pointer), keeps it.
    static func hidesOnScroll(_ pointer: Pointer) -> Bool { pointer == .onPage }
}

/// The window's floating dock, kept out of the page's way: it slides below the
/// window edge while the page is scrolled or the pointer works on it, and
/// slides back when the pointer comes to it. The layout never moves, so content
/// does not jump. VoiceOver, Switch Control and keyboard navigation keep the
/// glass in place, as their focus would still reach a hidden one; Reduce Motion
/// fades it.
///
/// State lives here, not in the page, so a pointer move redraws only the dock,
/// and only when the pointer crosses into another `DockReveal.Pointer` area.
struct AutoHidingDock<Dock: View>: ViewModifier {
    @ViewBuilder let dock: Dock
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.appearsActive) private var appearsActive
    @State private var shown = true
    @State private var pointer = DockReveal.Pointer.outside
    @State private var size = CGSize.zero
    @State private var dockWidth: CGFloat = 0
    @State private var band = GlassDock.inlineHeight + 26

    func body(content: Content) -> some View {
        let pinned = voiceOver || switchControl || NSApplication.shared.isFullKeyboardAccessEnabled
        let hidden = !shown && !pinned
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                dock
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { dockWidth = $0 }
                    .padding(.top, 8).padding(.bottom, 18)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { band = $0 }
                    // Past the window edge, with room for the glass's shadow.
                    .offset(y: hidden && !reduced ? band + 12 : 0)
                    .opacity(hidden && reduced ? 0 : 1)
                    .allowsHitTesting(!hidden)
                    .animation(reduced ? .easeOut(duration: 0.15) : .spring(response: 0.42, dampingFraction: 0.86),
                               value: hidden)
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .onContinuousHover(coordinateSpace: .local) { phase in
                var location: CGPoint?
                if case .active(let point) = phase { location = point }
                let next = DockReveal.pointer(at: location, in: size, dockWidth: dockWidth,
                                              band: band, dockShown: shown)
                guard next != pointer else { return }
                pointer = next
                if next != .onPage, !shown { shown = true }
            }
            .task(id: pointer) {
                guard pointer == .onPage, shown else { return }
                try? await Task.sleep(for: DockReveal.hideDelay)
                if !Task.isCancelled, pointer == .onPage { shown = false }
            }
            .modifier(OnPageScroll {
                if shown, DockReveal.hidesOnScroll(pointer) { shown = false }
            })
            .onChange(of: appearsActive) { _, active in
                // A window brought back (closed with ⌘W and reopened, or after
                // another app) never saw the old pointer leave: start shown.
                guard active else { return }
                shown = true
                pointer = .outside
            }
    }
}

/// Runs `action` when the person starts scrolling the page. macOS 14 has no
/// scroll phase; there the pointer alone moves the dock.
private struct OnPageScroll: ViewModifier {
    let action: () -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollPhaseChange { _, phase in
                if phase == .interacting { action() }
            }
        } else {
            content
        }
    }
}

private struct DockCircleButton: View {
    let symbol: String
    let help: String
    let tint: Color
    var rotation: Angle = .zero
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(tint)
                .contentTransition(reduced ? .identity : .symbolEffect(.replace))
                .rotationEffect(reduced ? .zero : rotation)
                .animation(reduced ? nil : .easeOut(duration: 0.32), value: rotation)
                .frame(width: GlassDock.inlineHeight, height: GlassDock.inlineHeight)
                .contentShape(Circle())
        }
        .buttonStyle(PanelPressStyle())
        .glassCircle()
        .help(help)
        .accessibilityLabel(help)
    }
}
