import SwiftUI
import ContextOSCore
import ContextOSUsage

/// The popover's first page: today's usage as a sentence, three rows that lead
/// somewhere, and the last seven days.
struct PopoverHome: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @EnvironmentObject private var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState
    let workTime: WorkTimeController
    let compact: Bool
    let surface: DashboardSurface
    @State private var hidden = false

    private var usage: WidgetUsageSnapshot { model.concurrentUsage.widget }
    private var collecting: Bool { model.agentLogCollectionEnabled }
    private var fresh: Bool { collecting && model.hasFreshConcurrentUsage() && !usage.providers.isEmpty }
    private var reading: Bool { usage.providers.contains { $0.isCollecting == true } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: compact ? 8 : 10) {
                hero.panelEntrance(0)
                rows.panelEntrance(1)
                week.panelEntrance(2)
                updated
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 8)
        }
        .onReceive(NotificationCenter.default.publisher(for: .contextOSPopoverOpened)) {
            if $0.object as? DashboardSurface == surface { hidden = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .contextOSPopoverClosed)) {
            if $0.object as? DashboardSurface == surface { hidden = true }
        }
    }

    // MARK: Today

    private var hero: some View {
        let today = fresh ? usage.today : nil
        let headline: String = !collecting ? "로그 집계가\n꺼져 있어요"
            : !fresh ? "집계를\n확인하고 있어요"
            : today.map { "\(TodayDashboardData.tokens($0)) 토큰\n썼어요" }
                ?? (reading ? "오늘 기록을\n읽고 있어요" : "아직 오늘\n기록이 없어요")
        return Button {
            if collecting { ui.navigate(to: .usage) } else { ui.openSettings(at: .privacy) }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text("오늘 AI 사용량").font(.system(size: 11)).foregroundStyle(.secondary)
                Text(headline)
                    .font(.system(size: compact ? 22 : 26, weight: .bold)).tracking(-0.5).monospacedDigit()
                    .multilineTextAlignment(.leading).lineLimit(2).minimumScaleFactor(0.7)
                    .rollingFigure(headline, reduced: reduced)
                if !collecting {
                    Text("설정에서 켤 수 있어요. 로그에는 대화와 도구 출력이 포함될 수 있어요.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if fresh {
                    Text(reading ? "집계 중 · 더 늘 수 있어요"
                         : TodayDashboardData.comparisonSentence(today: usage.today, yesterday: usage.yesterday))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    if usage.health != "로컬 기록 집계" {
                        Label(usage.health, systemImage: "info.circle")
                            .font(.system(size: 10.5))
                            .foregroundStyle(usage.providers.contains(where: \.hasCollectionFailure)
                                             ? Brand.caution : Color.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .dashboardCard(radius: 22, padding: compact ? 13 : 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .help("Codex·Claude Code의 로컬 기록에 남은 토큰이에요. 전체 계정 사용량이나 남은 한도가 아니에요.")
        .accessibilityHint(collecting ? "AI 사용량 열기" : "로컬 로그 집계 설정 열기")
    }

    // MARK: Rows

    private var rows: some View {
        let known = model.savingsDisplayAvailable && model.queryCount > 0
        let tools = model.agents.filter(\.connection.isConfigured)
            .map { $0.name == "Claude Code" ? "Claude" : $0.name }
        let toolSummary = tools.isEmpty ? "설정된 도구 없음"
            : tools.prefix(2).joined(separator: " · ") + (tools.count > 2 ? " 외 \(tools.count - 2)" : "")
        return VStack(spacing: 0) {
            PopoverRow(symbol: "leaf", tint: Brand.positive, title: "덜 전달한 토큰 · 추정",
                       value: model.savingsStatus ?? (known ? TokenEstimator.korean(model.todaySaved) : "기록 없음"),
                       compact: compact) {
                ui.tab = .activity
                ui.navigate(to: .history)
            }
            .help("전체 파일과 선택해 전달한 내용을 비교한 추정치예요. 청구액이 아니에요.")
            PopoverDevelopmentRow(model: workTime, compact: compact) { ui.navigate(to: .time) }
            PopoverRow(symbol: "link", tint: .orange, title: "AI 연결", value: toolSummary,
                       action: tools.isEmpty ? "연결" : "관리", compact: compact) {
                ui.showConnections = true
            }
        }
        .dashboardCard(radius: 22, padding: 6)
    }

    // MARK: Week

    /// Saved history stands in while new log reading is off.
    private var days: [TodayDashboardData.Day] {
        if fresh { return TodayDashboardData.week(model.concurrentUsage) }
        guard !collecting else { return [] }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let saved: [TodayDashboardData.Day] = (0..<7).map { offset in
            let date = calendar.date(byAdding: .day, value: offset - 6, to: today) ?? today
            let tokens = model.tokensByDay[TimeKeys.localDay(date.timeIntervalSince1970)]
            return TodayDashboardData.Day(date: date, total: tokens.map(Int64.init), claude: 0, codex: 0)
        }
        return saved.contains { $0.total != nil } ? saved : []
    }

    private var week: some View {
        let shown = days
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("최근 7일").font(.system(size: 14, weight: .bold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    ui.monthOffset = 0
                    ui.selectedDay = nil
                    ui.navigate(to: .history)
                } label: {
                    Text("달력 보기").font(.system(size: 11)).foregroundStyle(.secondary).contentShape(Rectangle())
                }
                .buttonStyle(PanelPressStyle())
            }
            if shown.isEmpty {
                Text(collecting ? "집계를 확인하고 있어요." : "저장된 기록이 없어요.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                Text(!collecting ? "저장된 기록 · 새 로그 집계 꺼짐"
                     : TodayDashboardData.headline(shown, reading: reading) ?? "확인 가능한 기록이 없어요")
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                PopoverWeekBars(days: shown, height: compact ? 40 : 56)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardCard(radius: 22, padding: compact ? 13 : 16)
    }

    private var updated: some View {
        TimelineView(PanelClockSchedule(paused: hidden || model.lastUpdated == nil)) { context in
            Text(model.savingsStatus
                 ?? model.lastUpdated.map { "통계 확인 " + LiveHeader.ago($0, now: context.date) } ?? "불러오는 중…")
                .font(.system(size: 10.5))
                .foregroundStyle(model.savingsUnavailable ? Brand.caution : Color.secondary)
                .frame(maxWidth: .infinity)
        }
    }
}

private struct PopoverRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let value: String
    var action: String? = nil
    let compact: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 11) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: compact ? 30 : 34, height: compact ? 30 : 34)
                    .background(Brand.soft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(value).font(.system(size: 13.5, weight: .semibold)).monospacedDigit()
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                if let action {
                    Text(action).font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 11).padding(.vertical, 5)
                        .background(Brand.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                } else {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, compact ? 5 : 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

/// Only this row observes the clock, so a ticking duration redraws nothing else.
private struct PopoverDevelopmentRow: View {
    @ObservedObject var model: WorkTimeController
    let compact: Bool
    let open: () -> Void

    var body: some View {
        let activity = model.estimatedActivity
        let value = activity.estimatedNanoseconds.map { DashboardDuration.text($0) }
        PopoverRow(symbol: "clock", tint: .purple, title: "개발 시간",
                   value: value.map { $0 + (activity.partial ? " · 일부 기록" : "") } ?? model.developmentTimeStatus,
                   compact: compact, open: open)
            .help("지원 IDE·터미널에서 활동한 시간의 추정치예요. 5분간 입력이 없거나 잠금·절전 중이면 기록을 쉬어요.")
    }
}

private struct PopoverWeekBars: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let days: [TodayDashboardData.Day]
    let height: CGFloat
    @State private var grown = false
    private static let weekdays = ["일", "월", "화", "수", "목", "금", "토"]

    var body: some View {
        let top = max(1, days.compactMap(\.total).max() ?? 1)
        HStack(alignment: .bottom, spacing: 8) {
            ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                bar(day, top: top, index: index)
            }
        }
        .frame(height: height + 19, alignment: .bottom)
        .onAppear { grown = true }
    }

    private func bar(_ day: TodayDashboardData.Day, top: Int64, index: Int) -> some View {
        let calendar = Calendar.current
        let today = calendar.isDateInToday(day.date)
        let label = today ? "오늘" : Self.weekdays[(calendar.component(.weekday, from: day.date) - 1) % 7]
        let total = day.total ?? 0
        let target = total > 0 ? max(5, height * CGFloat(Double(total) / Double(top))) : 2
        let date = day.date.formatted(date: .abbreviated, time: .omitted)
        let spoken = day.total == nil ? "기록 없음" : TodayDashboardData.tokens(day.total) + " 토큰"
        return VStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(today ? Brand.accent : Brand.accent.opacity(0.14))
                .frame(maxWidth: 26)
                .frame(height: target)
                .scaleEffect(y: grown || reduced ? 1 : 0.05, anchor: .bottom)
                .animation(PanelMotion.growth(reduced: reduced, index: index), value: grown)
                .animation(PanelMotion.meter(reduced: reduced), value: target)
            Text(label).font(.system(size: 10.5, weight: today ? .semibold : .regular))
                .foregroundStyle(today ? Color.primary : .secondary)
        }
        .frame(maxWidth: .infinity)
        .help("\(date) · \(spoken)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(date)
        .accessibilityValue(spoken)
    }
}

/// The floating glass tab bar. Settings is a destination like any other.
struct PanelDock: View {
    @EnvironmentObject private var ui: DashboardUIState
    @Environment(\.accessibilityReduceMotion) private var reduced
    @FocusState private var focused: DashboardUIState.Page?
    @Namespace private var highlight

    private static let items: [(page: DashboardUIState.Page, title: String, symbol: String)] = [
        (.overview, "홈", "house.fill"), (.usage, "사용량", "chart.bar.fill"), (.time, "시간", "clock.fill")]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Self.items, id: \.page) { item in
                // History is reached from home, so it keeps home selected.
                let selected = !ui.showSettings && (ui.page == item.page || (item.page == .overview && ui.page == .history))
                tab(item.title, item.symbol, selected: selected, label: item.page.label) { ui.navigate(to: item.page) }
                    .focused($focused, equals: item.page)
            }
            tab("설정", "gearshape.fill", selected: ui.showSettings, label: "설정") { ui.openSettings() }
                .keyboardShortcut(",", modifiers: .command)
        }
        .padding(GlassDock.inset)
        .glassCapsule()
        // The same margin on the sides and below, so the dock floats evenly.
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .background {
            if !ui.hidePrivateDetails {
                Button("빌드 로그") { BuildLogWindow.show() }
                    .keyboardShortcut("b", modifiers: .command)
                    .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .animation(PanelMotion.rubber(reduced: reduced), value: ui.page)
        .animation(PanelMotion.rubber(reduced: reduced), value: ui.showSettings)
        .onMoveCommand { direction in
            let pages = DashboardUIState.Page.primary
            guard let current = pages.firstIndex(of: ui.page) else { return }
            let delta = direction == .right ? 1 : direction == .left ? -1 : 0
            guard delta != 0 else { return }
            let next = pages[min(pages.count - 1, max(0, current + delta))]
            ui.navigate(to: next)
            focused = next
        }
    }

    private func tab(_ title: String, _ symbol: String, selected: Bool, label: String,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                    .frame(height: 17).accessibilityHidden(true)
                Text(title).font(.system(size: 10, weight: selected ? .semibold : .medium))
            }
            // Secondary text fades into the glass; keep inactive tabs readable.
            .foregroundStyle(selected ? Brand.accent : Color.primary.opacity(0.72))
            .frame(maxWidth: .infinity, minHeight: GlassDock.stackedTab)
            .background {
                if selected {
                    DockSelection().matchedGeometryEffect(id: "dock-highlight", in: highlight)
                }
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(PanelPressStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The actions that used to sit in the footer, now beside the status.
struct PanelHeaderActions: View {
    @EnvironmentObject private var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState
    let surface: DashboardSurface
    @State private var refreshTurn = 0.0

    var body: some View {
        HStack(spacing: 1) {
            if surface == .popover, let openWindow = ui.openWindow {
                PanelIconButton(symbol: "macwindow", help: "창으로 열기 (⇧⌘O)", action: openWindow)
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            PanelIconButton(symbol: ui.hidePrivateDetails ? "eye.slash" : "eye",
                            help: ui.hidePrivateDetails ? "개인 정보 표시" : "개인 정보 숨기기") {
                ui.hidePrivateDetails.toggle()
            }
            .accessibilityValue(ui.hidePrivateDetails ? "숨김" : "표시 중")
            PanelIconButton(symbol: "arrow.clockwise", help: "새로고침 (⌘R)", rotation: .degrees(refreshTurn)) {
                refreshTurn += 360
                model.refresh()
            }
            .keyboardShortcut("r", modifiers: .command)
        }
    }
}
