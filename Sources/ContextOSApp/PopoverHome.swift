import SwiftUI
import ContextOSCore
import ContextOSUsage

/// The popover's first page: today's hints → calls → reuse, three rows that
/// lead somewhere, and the last seven days.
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
                guidance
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

    // MARK: First use and reasons

    /// What the popover says before its figures, and only when there is
    /// something to do: no tool connected, a reason the status needs a look,
    /// or usage collection still off. Nothing at all otherwise.
    @ViewBuilder
    private var guidance: some View {
        let shown = Self.guidance(health: model.health,
                                  configured: model.agents.contains { $0.connection.isConfigured },
                                  runtime: model.runtimeCheck, collecting: collecting)
        if shown.startGuide { startGuide }
        if let reason = shown.reason { reasonRow(reason) }
        if shown.collectionOff { collectionCard }
    }

    struct Guidance: Equatable {
        /// No AI tool is connected: a short how-to-start.
        var startGuide = false
        /// Why the status says "확인이 필요해요", when the start guide does not already say it.
        var reason: String?
        /// Usage collection is off: offer the same switch as settings.
        var collectionOff = false
    }

    static func guidance(health: ContextHealth, configured: Bool, runtime: RuntimeCheck,
                         collecting: Bool) -> Guidance {
        var shown = Guidance()
        if health == .attention {
            shown.startGuide = !configured
            // With the start guide on screen, "no tool connected" is already said.
            let reasons = ContextHealth.attentionReasons(configured: configured || shown.startGuide,
                                                         runtime: runtime)
            if !reasons.isEmpty { shown.reason = reasons.joined(separator: " · ") }
        }
        shown.collectionOff = !collecting
        return shown
    }

    private var startGuide: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("시작하기").font(.system(size: DashboardFont.headline, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(["연결 탭에서 Claude Code나 Codex를 연결해요",
                           "연결한 도구를 다시 시작해요",
                           "평소처럼 코딩하면 여기에 기록이 쌓여요"].enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(index + 1)").font(.system(size: DashboardFont.footnote, weight: .bold)).monospacedDigit()
                        .foregroundStyle(.secondary)
                    Text(step).font(.system(size: DashboardFont.body))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button { ui.navigate(to: .connections) } label: {
                Label("연결하기", systemImage: "link")
                    .font(.system(size: DashboardFont.body, weight: .semibold))
                    .foregroundStyle(Brand.onAccent)
                    .padding(.horizontal, 12).frame(height: 28)
                    .background(Brand.accent, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(PanelPressStyle())
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardCard(radius: 22, padding: compact ? 12 : 14)
    }

    private func reasonRow(_ reason: String) -> some View {
        Button { ui.navigate(to: .connections) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(Brand.caution)
                    .accessibilityHidden(true)
                Text("확인할 것 · " + reason)
                    .font(.system(size: DashboardFont.body, weight: .medium))
                    .foregroundStyle(Brand.caution)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .dashboardCard(radius: 16, padding: 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .accessibilityHint("연결 화면 열기")
    }

    private var collectionCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("AI 사용량 집계가 꺼져 있어요").font(.system(size: DashboardFont.headline, weight: .semibold))
            Text("켜면 Claude Code·Codex의 로컬 세션 기록을 읽어 사용량과 작업 상태를 보여 줘요. 기록에는 대화와 도구 출력이 들어 있을 수 있어요.")
                .font(.system(size: DashboardFont.footnote)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                // The same switch as 설정 → 개인 정보 → AI 로컬 로그 집계.
                Button("집계 켜기") { AppSettings.shared.agentLogsEnabled = true }
                    .controlSize(.small)
                Button("설정에서 보기") { ui.openSettings(at: .privacy) }
                    .buttonStyle(.plain)
                    .font(.system(size: DashboardFont.caption))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardCard(radius: 22, padding: compact ? 12 : 14)
    }

    // MARK: Today in ContextOS

    private var hero: some View {
        let today = model.contextUse.today
        return Button {
            ui.tab = .activity
            ui.navigate(to: .history)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("오늘 AI를 도운 기록").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    Spacer()
                }
                HStack(spacing: 6) {
                    tile("\(today.hints)", nil, "파일 안내")
                        .help(ContextTerms.hintsScope)
                    tile("\(today.calls)", nil, "AI의 요청")
                    tile("\(today.receiptSent)", "/\(today.reads)", ContextTerms.receipt)
                        .help(ContextTerms.receiptExplanation(sent: today.receiptSent, reads: today.reads))
                }
                if let line = today.automaticLine {
                    Text(line).font(.system(size: 12, weight: .medium)).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                        .help(ContextTerms.automaticScope)
                }
                Text("요청에 나온 파일·함수 위치를 알려 주고, AI가 이미 받은 코드는 다시 안 보내요")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if today.incomplete > 0 {
                    Text("\(ContextTerms.incomplete) \(today.incomplete)회 · 필요한 코드를 일부 못 보냈어요")
                        .font(.system(size: 12)).foregroundStyle(Brand.caution)
                        .fixedSize(horizontal: false, vertical: true)
                } else if today.isEmpty && !today.deliveredOnItsOwn {
                    Text("오늘 기록된 ContextOS 호출이 아직 없어요")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .dashboardCard(radius: 22, padding: compact ? 12 : 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .help("ContextOS가 이 Mac에 남긴 호출 횟수예요. 요청 문장이나 파일 이름은 기록하지 않아요.")
        .accessibilityHint("전달 기록 열기")
    }

    private func tile(_ value: String, _ suffix: String?, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.system(size: compact ? 18 : 20, weight: .bold)).monospacedDigit()
                    .rollingFigure(value, reduced: reduced)
                if let suffix { Text(suffix).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary) }
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, compact ? 6 : 8)
        .background(Brand.soft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    // MARK: Rows

    private var rows: some View {
        let today = fresh ? usage.today : nil
        let usageValue: String = !collecting ? "로그 집계 꺼짐"
            : !fresh ? "집계 확인 중"
            : today.map { TodayDashboardData.tokens($0) + " 토큰" } ?? (reading ? "기록 읽는 중" : "기록 없음")
        return VStack(spacing: 0) {
            PopoverRow(symbol: "chart.bar", tint: Brand.accent, title: "AI 사용량 · 오늘 · 한도 아님",
                       value: usageValue, notices: model.usageNotices(), compact: compact) {
                if collecting { ui.navigate(to: .usage) } else { ui.openSettings(at: .privacy) }
            }
            .help("Codex·Claude Code의 로컬 기록에 남은 토큰이에요. 전체 계정 사용량이나 남은 한도가 아니에요.")
            PopoverDevelopmentRow(model: workTime, compact: compact) { ui.navigate(to: .time) }
            PopoverRow(symbol: "link", tint: Brand.accent, title: "연결",
                       value: Self.connectionSummary(model.agents, use: model.contextUse),
                       warn: Self.connectionNeedsAttention(model.agents, use: model.contextUse),
                       action: model.connected ? nil : "연결", compact: compact) {
                ui.navigate(to: .connections)
            }
        }
        .dashboardCard(radius: 22, padding: 6)
    }

    /// "Claude 사용 중 · Codex 7일 넘게 호출 없음"
    static func connectionSummary(_ agents: [DetectedAgent], use: ContextUse, now: Date = Date()) -> String {
        let configured = agents.filter { $0.connection.isConfigured && ManagedAgent(rawValue: $0.name) != nil }
        guard !configured.isEmpty else { return "연결된 도구 없음" }
        return configured.map { agent in
            let name = agent.name == "Claude Code" ? "Claude" : agent.name
            switch AgentCardStatus.of(configured: true, lastCall: use.clients[agent.name]?.lastCall, now: now) {
            case .inUse: return name + " 사용 중"
            case .calledRecently(let date): return name + " " + LiveHeader.ago(date, now: now) + " 호출"
            case .awaitingFirstCall: return name + " 첫 호출 대기"
            case .quiet: return name + " 7일 넘게 호출 없음"
            case .notConnected: return name + " 연결 안 됨"
            }
        }.joined(separator: " · ")
    }

    /// Only a tool that was called before and then went quiet is a warning;
    /// one just connected and not yet called is not.
    static func connectionNeedsAttention(_ agents: [DetectedAgent], use: ContextUse, now: Date = Date()) -> Bool {
        agents.contains { agent in
            agent.connection.isConfigured && ManagedAgent(rawValue: agent.name) != nil
                && AgentCardStatus.of(configured: true, lastCall: use.clients[agent.name]?.lastCall, now: now).isWarning
        }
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
            let key = TimeKeys.localDay(date.timeIntervalSince1970)
            let tokens = model.tokensByDay[key]
            return TodayDashboardData.Day(date: date, total: tokens.map(Int64.init),
                                          claude: Int64(model.agentDayTokens["Claude Code"]?[key] ?? 0),
                                          codex: Int64(model.agentDayTokens["Codex"]?[key] ?? 0))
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
                PopoverWeekBars(days: shown, height: compact ? 40 : 52)
                HStack(spacing: 10) {
                    legend("Claude", Brand.claude)
                    legend("Codex", Brand.codex)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardCard(radius: 22, padding: compact ? 12 : 14)
    }

    private func legend(_ name: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 7, height: 7)
            Text(name).font(.system(size: 10.5)).foregroundStyle(.secondary)
        }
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
    var warn = false
    /// Extra lines under the value; none in the ordinary case.
    var notices: [UsageNotice] = []
    var action: String? = nil
    let compact: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 11) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: compact ? 30 : 32, height: compact ? 30 : 32)
                    .background(Brand.soft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
                    // The popover is narrow: a value that does not fit breaks
                    // at its "·" instead of cutting off what follows.
                    ViewThatFits(in: .horizontal) {
                        Text(value)
                        Text(value.replacingOccurrences(of: " · ", with: "\n")).lineLimit(2)
                    }
                    .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(warn ? Brand.caution : Color.primary)
                    UsageNoticeLines(notices: notices).lineLimit(nil).padding(.top, 2)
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
            .padding(.vertical, compact ? 5 : 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .accessibilityLabel(title)
        .accessibilityValue(([value] + notices.map(\.text)).joined(separator: ", "))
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
        PopoverRow(symbol: "clock", tint: Brand.accent, title: "코딩한 시간 · 추정",
                   value: value.map { $0 + (activity.partial ? " · 일부 기록" : "") } ?? model.developmentTimeStatus,
                   compact: compact, open: open)
            .help("지원 IDE·터미널에서 활동한 시간의 추정치예요. 5분간 입력이 없거나 잠금·절전 중이면 기록을 쉬어요.")
    }
}

/// Seven days split by provider, drawn the same way as the main window's chart.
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
        let target = total > 0 ? max(4, height * CGFloat(Double(total) / Double(top))) : 2
        let split = Double(day.claude) + Double(day.codex)
        let claude = split > 0 ? target * CGFloat(Double(day.claude) / split) : 0
        let date = day.date.formatted(date: .abbreviated, time: .omitted)
        let spoken = day.total == nil ? "기록 없음" : TodayDashboardData.tokens(day.total) + " 토큰"
        return VStack(spacing: 5) {
            VStack(spacing: claude > 0 && claude < target ? 1 : 0) {
                if split == 0 {
                    Rectangle().fill(total > 0 ? Brand.accent.opacity(0.5) : Brand.accent.opacity(0.14)).frame(height: target)
                } else {
                    if target - claude > 0 { Rectangle().fill(Brand.codex).frame(height: target - claude) }
                    if claude > 0 { Rectangle().fill(Brand.claude).frame(height: claude) }
                }
            }
            .frame(maxWidth: 26)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                if today { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Brand.accent, lineWidth: 1.5).padding(-2) }
            }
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

/// The floating glass tab bar, the same pages as the main window's.
struct PanelDock: View {
    @EnvironmentObject private var ui: DashboardUIState
    @Environment(\.accessibilityReduceMotion) private var reduced
    @FocusState private var focused: DashboardUIState.Page?
    @Namespace private var highlight

    private static let items: [(page: DashboardUIState.Page, title: String, symbol: String)] = [
        (.overview, "홈", "house.fill"), (.connections, "연결", "link"), (.history, "기록", "calendar")]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Self.items, id: \.page) { item in
                // Usage and time open from home, so they keep home selected.
                let selected = !ui.showSettings && (ui.page == item.page || (item.page == .overview && ui.page.isSecondary))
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
            // Available while details are hidden too; the log window then
            // hides names and paths itself.
            Button("빌드 로그") { BuildLogWindow.show(hidePrivateDetails: ui.hidePrivateDetails) }
                .keyboardShortcut("b", modifiers: .command)
                .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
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
