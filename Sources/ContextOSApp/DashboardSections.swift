import SwiftUI
import AppKit
import ContextOSCore
import ContextOSUsage

// MARK: - Live header

/// A glanceable activity banner, with space for the separately hosted mascot.
struct LiveHeader: View {
    @ObservedObject var live: LiveStatus
    @ObservedObject var mascot: MascotState
    let agentLogCollectionEnabled: Bool
    var hidePrivateDetails = false
    var surface: DashboardSurface = .popover
    /// ContextOS's own status leads; what the agent is doing follows.
    var health: ContextHealth = .unknown
    var lastCall: Date?
    @State private var expiredCompletion: Date?
    @State private var hidden = false

    var body: some View {
        let completedAt = hidden ? nil : mascot.optimizationCompletedAt
        let showsCompletion = !hidden && completedAt != expiredCompletion
            && mascot.showsOptimizationCompletion(at: Date())
        TimelineView(PanelClockSchedule(paused: hidden)) { context in
            HStack(spacing: 10) {
                Color.clear.frame(width: DashboardLayout.mascotWidth, height: DashboardLayout.mascotHeight)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(Self.healthColor(health))
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(health.title)
                            .font(.system(size: 13.5, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .layoutPriority(1)
                        Spacer(minLength: 0)
                    }
                    if showsCompletion {
                        Label {
                            Text("컨텍스트 최적화 완료")
                        } icon: {
                            Image(systemName: "checkmark.circle").foregroundStyle(Brand.positive)
                        }
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                    } else {
                        let detail = Self.headerDetail(live, enabled: agentLogCollectionEnabled,
                                                       lastCall: lastCall, now: context.date)
                        // Beside the mascot and buttons there is room for one
                        // part a line, so a longer status breaks at its "·".
                        ViewThatFits(in: .horizontal) {
                            Text(detail).lineLimit(1)
                            Text(detail.replacingOccurrences(of: " · ", with: "\n")).lineLimit(2)
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(detail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 2)
            .padding(.trailing, 4)
            .padding(.vertical, 6)
        }
        .padding(.leading, DashboardLayout.mascotLeading - 2)
        .padding(.top, DashboardLayout.mascotTop - 6)
        .onReceive(NotificationCenter.default.publisher(for: .contextOSPopoverOpened)) { notification in
            if notification.object as? DashboardSurface == surface { hidden = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .contextOSPopoverClosed)) { notification in
            if notification.object as? DashboardSurface == surface { hidden = true }
        }
        .task(id: completedAt) {
            guard let completedAt else { return }
            let delay = completedAt.addingTimeInterval(MascotState.completionDuration).timeIntervalSinceNow
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            if !Task.isCancelled { expiredCompletion = completedAt }
        }
    }

    private var phaseTitle: String { Self.phaseTitle(live, enabled: agentLogCollectionEnabled) }

    /// What the agent is doing, when known, then when ContextOS was last called.
    static func headerDetail(_ live: LiveStatus, enabled: Bool, lastCall: Date?, now: Date) -> String {
        var parts: [String] = []
        if enabled {
            if live.snapshot.optimizing { parts.append("파일 최적화 호출 중") }
            else if live.snapshot.planning { parts.append("AI가 ContextOS에 요청 중") }
            else if live.phase != .unknown { parts.append(phaseTitle(live, enabled: true)) }
        }
        parts.append(lastCall.map { "마지막 요청 " + ago($0, now: now) } ?? "AI의 요청 기록 없음")
        return parts.joined(separator: " · ")
    }

    static func healthColor(_ health: ContextHealth) -> Color {
        switch health {
        case .active: return Brand.positiveDot
        case .attention: return Brand.caution
        case .idle, .awaitingFirstCall, .unknown: return Color.secondary.opacity(0.55)
        }
    }

    // The wording is shared with the main window's status banner.
    static func statusColor(_ live: LiveStatus, enabled: Bool) -> Color {
        guard enabled else { return Color.secondary.opacity(0.55) }
        switch live.phase {
        case .working: return Brand.positiveDot
        case .waiting: return Brand.caution
        case .interrupted: return Brand.negative
        case .completed, .unknown: return Color.secondary.opacity(0.55)
        }
    }

    static func phaseTitle(_ live: LiveStatus, enabled: Bool) -> String {
        guard enabled else { return "로그 집계가 꺼져 있어요" }
        let agent = live.agent == "Claude Code" ? "Claude" : live.agent ?? "AI"
        switch live.phase {
        case .working: return agent + "가 일하고 있어요"
        case .waiting: return agent + (live.pendingTools > 0 ? " 도구 대기" : " 응답 대기")
        case .completed: return "응답이 끝났어요"
        case .interrupted: return "작업이 중단됐어요"
        case .unknown: return "AI 상태를 알 수 없어요"
        }
    }

    static func detail(_ live: LiveStatus, enabled: Bool, hidePrivateDetails: Bool,
                       now: Date) -> (status: String, project: String?) {
        guard enabled else { return ("설정에서 AI 로그 집계를 켤 수 있어요", nil) }
        if live.snapshot.optimizing { return ("파일 최적화 호출 중", nil) }
        if live.snapshot.planning { return ("AI가 ContextOS에 요청 중", nil) }

        let project = hidePrivateDetails ? nil : live.project
        if live.working {
            let elapsed = live.since.map { Self.elapsed(since: $0, now: now) } ?? "작업 신호 확인"
            let active = live.snapshot.activeSessions
            return (active > 1 ? "\(elapsed) · 진행 세션 \(active)개" : elapsed, project)
        } else if (live.phase == .completed || live.phase == .interrupted), let ended = live.endedAt {
            return (Self.ago(ended, now: now), project)
        } else if let last = live.lastEventAt {
            return ("최근 로그 변경 " + Self.ago(last, now: now), project)
        }
        return ("확인 가능한 작업 로그가 없어요", nil)
    }

    /// "방금 시작", "4분째", "2시간째".
    static func elapsed(since: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(since))
        if seconds < 60 { return "방금 시작" }
        if seconds < 3600 { return "\(seconds / 60)분째" }
        return "\(seconds / 3600)시간째"
    }

    /// "방금", "3분 전", "2시간 전", "4일 전".
    ///
    /// Date arithmetic only. A `View` type is main-actor isolated, so without
    /// `nonisolated` the plain-enum callers (`IndexRowText`, `ConnectionState`)
    /// fail to compile with the Swift 6.1 toolchain used on GitHub's runners.
    nonisolated static func ago(_ date: Date, now: Date = Date()) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "방금" }
        if seconds < 3600 { return "\(seconds / 60)분 전" }
        if seconds < 86_400 { return "\(seconds / 3600)시간 전" }
        return "\(seconds / 86_400)일 전"
    }
}

// MARK: - Calendar

/// This month in AI tokens: a real calendar grid, the Claude/Codex split, and a
/// line for the picked day — or for the week when nothing is picked.
struct CalendarCard: View {
    @EnvironmentObject var model: DashboardModel
    @EnvironmentObject var ui: DashboardUIState
    @Environment(\.accessibilityReduceMotion) private var reduced

    private static let weekdays = ["일", "월", "화", "수", "목", "금", "토"]

    var body: some View {
        let month = Self.month(offset: ui.monthOffset)
        let weeks = CalendarGrid.weeks(of: month)
        let keys = Set(weeks.flatMap { $0 }.compactMap { $0?.key })
        let levels = MonthCalendarView.levels(weeks: weeks, tokensByDay: model.tokensByDay)
        let today = TimeKeys.localDay(Date().timeIntervalSince1970)

        VStack(alignment: .leading, spacing: 7) {
            header(month, total: keys.contains { model.tokensByDay[$0] != nil }
                   ? CalendarGrid.total(month, model.tokensByDay) : nil)
            if !model.agentLogCollectionEnabled {
                Text("저장된 기록 · 새 로그 집계 꺼짐")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            split(keys: keys)
            HStack(spacing: 4) {
                ForEach(Self.weekdays, id: \.self) { day in
                    Text(day)
                        .font(.system(size: DashboardFont.footnote))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            VStack(spacing: 4) {
                ForEach(weeks.indices, id: \.self) { row in
                    HStack(spacing: 4) {
                        ForEach(0..<7, id: \.self) { column in
                            cell(weeks[row][column], levels: levels, today: today)
                        }
                    }
                }
            }
            detailRow.padding(.top, 3)
        }
        .dashboardCard(radius: 22, padding: 13)
    }

    // MARK: Header and split

    private func header(_ month: Date, total: Int?) -> some View {
        let parts = Calendar.current.dateComponents([.year, .month], from: month)
        return HStack(spacing: 6) {
            Text("\(parts.month ?? 0)월")
                .font(.system(size: 15, weight: .semibold))
            Text(String(parts.year ?? 0))
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
            Spacer(minLength: 6)
            Text(total.map { TokenEstimator.korean($0) + " 토큰" } ?? "기록 없음")
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .help("Claude Code·Codex가 이 Mac에 남긴 기록 기준 — 칸이 진할수록 많이 쓴 날이에요")
            monthButton("chevron.left", label: "이전 달") { ui.monthOffset += 1 }
            monthButton("chevron.right", label: "다음 달") { ui.monthOffset -= 1 }
                .disabled(ui.monthOffset <= 0)
        }
    }

    private func monthButton(_ symbol: String, label: String, _ action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(PanelMotion.response(reduced: reduced)) {
                action()
                ui.selectedDay = nil
            }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .foregroundStyle(.secondary)
        .accessibilityLabel(label)
    }

    /// Claude vs Codex over the month shown, when there is anything to split.
    @ViewBuilder
    private func split(keys: Set<String>) -> some View {
        let claude = Self.sum(model.agentDayTokens["Claude Code"], keys)
        let codex = Self.sum(model.agentDayTokens["Codex"], keys)
        if claude > 0 || codex > 0 {
            let fraction = Self.providerFraction(claude, other: codex)
            let claudeShare = Int((fraction * 100).rounded())
            HStack(spacing: 8) {
                GeometryReader { geo in
                    HStack(spacing: codex > 0 && claude > 0 ? 2 : 0) {
                        if claude > 0 {
                            Capsule().fill(Brand.claude)
                                .frame(width: max(3, geo.size.width * fraction))
                        }
                        if codex > 0 {
                            Capsule().fill(Brand.codex)
                        }
                    }
                }
                .frame(height: 4)
                Text(codex == 0 ? "Claude 100%" : claude == 0 ? "Codex 100%"
                     : "Claude \(claudeShare)% · Codex \(100 - claudeShare)%")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        } else {
            Text("Claude Code·Codex 로컬 기록 기준")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: Cells

    @ViewBuilder
    private func cell(_ day: CalendarGrid.Day?, levels: [Int], today: String) -> some View {
        if let day {
            let tokens = model.tokensByDay[day.key] ?? 0
            DayCell(day: day,
                    tokens: tokens,
                    level: Self.level(tokens, levels),
                    isFuture: day.key > today,
                    isSelected: ui.selectedDay == day.key,
                    height: cellHeight) {
                withAnimation(PanelMotion.response(reduced: reduced)) {
                    ui.selectedDay = ui.selectedDay == day.key ? nil : day.key
                }
                if ui.selectedDay == day.key { model.loadDetail(for: day.key) }
            }
        } else {
            Color.clear.frame(maxWidth: .infinity, minHeight: cellHeight, maxHeight: cellHeight)
        }
    }

    private var cellHeight: CGFloat { 23 }

    /// 0 for nothing, then 1…4 by the month's quartiles.
    static func level(_ tokens: Int, _ levels: [Int]) -> Int {
        guard tokens > 0, !levels.isEmpty else { return 0 }
        return 1 + levels.filter { tokens > $0 }.count
    }

    // MARK: Picked day, or the week

    @ViewBuilder
    private var detailRow: some View {
        if let day = ui.selectedDay {
            let tokens = model.tokensByDay[day] ?? 0
            let detail = model.dayDetails[day]
            let usage = tokens > 0 ? TokenEstimator.korean(tokens) + " 토큰" : "AI 기록 없음"
            let use = model.contextUse.byDay[day]
            let context = use.map { figures in
                " · 파일 안내 \(figures.hints) · AI의 요청 \(figures.calls)" + (figures.incomplete > 0 ? " · 빠진 코드 \(figures.incomplete)회" : "")
            } ?? ""
            detailContent(
                title: Self.dayTitle(day),
                facts: detail.map { $0.commits > 0 ? "커밋 \($0.commits)" : "커밋 없음" } ?? "…",
                lead: usage + context,
                added: detail?.added ?? 0, deleted: detail?.deleted ?? 0,
                action: "이날 로그") { BuildLogWindow.show(day: day, hidePrivateDetails: ui.hidePrivateDetails) }
        } else {
            let week = model.week
            let ai = week.commits > 0 ? " · AI \(week.aiCommits * 100 / week.commits)%" : ""
            detailContent(
                title: "최근 7일",
                facts: "커밋 \(week.commits)" + ai,
                lead: nil,
                added: week.added, deleted: week.deleted,
                action: "빌드 로그") { BuildLogWindow.show(hidePrivateDetails: ui.hidePrivateDetails) }
        }
    }

    /// Title and its facts on top; tokens and colored line counts below.
    private func detailContent(title: String, facts: String, lead: String?, added: Int, deleted: Int,
                               action: String, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                (Text(title).fontWeight(.semibold) + Text("  " + facts).foregroundStyle(.secondary))
                    .font(.system(size: 12).monospacedDigit())
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let lead { Text(lead).foregroundStyle(.secondary) }
                    if added > 0 || deleted > 0 {
                        Text("+\(added.formatted())").foregroundStyle(Brand.positive)
                        Text("−\(deleted.formatted())").foregroundStyle(Brand.negative)
                    } else if lead == nil {
                        Text("아직 바뀐 줄이 없어요").foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 11).monospacedDigit())
                .lineLimit(1)
            }
            Spacer(minLength: 6)
            // Shown while details are hidden too: the log window hides names
            // and paths itself in that case.
            Button(action: perform) {
                HStack(spacing: 3) {
                    Text(action)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                }
                .font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(PanelPressStyle())
        }
        .padding(.leading, 11)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: Helpers

    static func month(offset: Int) -> Date {
        Calendar.current.date(byAdding: .month, value: -offset, to: Date()) ?? Date()
    }

    static func sum(_ byDay: [String: Int]?, _ keys: Set<String>) -> Int {
        guard let byDay else { return 0 }
        return keys.reduce(0) { Int(UsageNumbers.add(Int64($0), Int64(byDay[$1] ?? 0))) }
    }

    static func providerFraction(_ tokens: Int, other: Int) -> Double {
        let part = Double(max(0, tokens))
        let total = part + Double(max(0, other))
        return total > 0 ? part / total : 0
    }

    /// "9월 22일 (화)"
    static func dayTitle(_ day: String) -> String {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return day }
        let weekday = CalendarGrid.weekdayIndex(of: day).map { weekdays[$0] } ?? ""
        return "\(parts[1])월 \(parts[2])일 (\(weekday))"
    }
}

/// One day of the month: its token level as a filled squircle.
struct DayCell: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let day: CalendarGrid.Day
    let tokens: Int
    let level: Int
    let isFuture: Bool
    let isSelected: Bool
    let height: CGFloat
    let onTap: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onTap) {
            Text("\(day.number)")
                .font(.system(size: 11, weight: day.isToday ? .bold : .medium).monospacedDigit())
                .foregroundStyle(foreground)
                .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isFuture ? Color.clear : Self.fill(level)))
                // Today and the picked day are marked by a ring just outside
                // the cell, so the fill underneath keeps showing its level.
                .overlay {
                    if isSelected || day.isToday {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(isSelected ? Brand.accent : Color.primary.opacity(0.45),
                                          lineWidth: isSelected ? 1.6 : 1.1)
                            .padding(-2.5)
                    }
                }
                .scaleEffect(hovering && !isFuture && !reduced ? 1.035 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .disabled(isFuture)
        .onHover { hovering = $0 }
        .animation(PanelMotion.feedback(reduced: reduced), value: hovering)
        .help(isFuture ? "" : "\(CalendarCard.dayTitle(day.key)) · "
              + (tokens > 0 ? TokenEstimator.korean(tokens) + " 토큰" : "기록 없음"))
        .accessibilityLabel(CalendarCard.dayTitle(day.key))
        .accessibilityValue(tokens > 0 ? TokenEstimator.korean(tokens) + " 토큰" : "기록 없음")
    }

    private var foreground: Color {
        if isFuture { return Color.primary.opacity(0.22) }
        return level >= 3 ? Brand.onAccent : Color.primary.opacity(0.78)
    }

    static func fill(_ level: Int) -> Color {
        switch level {
        case 0: return Color.primary.opacity(0.05)
        case 1: return Brand.accent.opacity(0.18)
        case 2: return Brand.accent.opacity(0.36)
        case 3: return Brand.accent.opacity(0.62)
        default: return Brand.accent.opacity(0.95)
        }
    }
}

// MARK: - Projects

struct ProjectsList: View {
    @EnvironmentObject var model: DashboardModel
    @EnvironmentObject var ui: DashboardUIState
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.projectUsage.isEmpty {
                PanelEmptyState(symbol: "folder", title: "아직 프로젝트 기록이 없어요", detail: "Claude Code·Codex의 관측 가능한 로컬 기록이 여기에 모여요.")
            } else {
                let everything = max(1, model.projectUsage.reduce(model.otherProjects.tokens) { $0 + Double($1.total) })
                ForEach(Array(model.projectUsage.enumerated()), id: \.element.id) { index, project in
                    ProjectCard(project: project,
                                share: Int((Double(project.total) / Double(everything) * 100).rounded()),
                                isOpen: ui.expanded.contains(project.id),
                                privateLabel: ui.hidePrivateDetails ? "프로젝트 \(index + 1)" : nil) {
                        withAnimation(PanelMotion.response(reduced: reduced)) {
                            if ui.expanded.contains(project.id) {
                                ui.expanded.remove(project.id)
                            } else {
                                ui.expanded.insert(project.id)
                            }
                        }
                    }
                }
                if model.otherProjects.count > 0 {
                    Text("외 \(model.otherProjects.count)개 · 전체의 \(Int((model.otherProjects.tokens / everything * 100).rounded()))%")
                        .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
            }
        }
    }
}

struct ProjectCard: View {
    let project: ProjectAIUsage
    let share: Int
    let isOpen: Bool
    var privateLabel: String? = nil
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button(action: toggle) {
                HStack(spacing: 10) {
                    if privateLabel == nil {
                        LogoBadge(subject: .project(path: project.path, mainAgent: project.byAgent.first?.agent))
                    } else {
                        Image(systemName: "folder").font(.system(size: 15)).foregroundStyle(.secondary)
                            .frame(width: 28, height: 28).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(privateLabel ?? project.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Text(privateLabel != nil ? "이름·경로 숨김" : (project.path as NSString).abbreviatingWithTildeInPath)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(TokenEstimator.korean(project.total))
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                        Text("전체의 \(share)%")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isOpen ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PanelPressStyle())
            .accessibilityValue(isOpen ? "펼쳐짐" : "접힘")
            .accessibilityHint(isOpen ? "접기" : "AI별 사용량 펼치기")

            SplitBar(parts: project.byAgent.map { ($0.tokens, Brand.color(forAgent: $0.agent)) })
                .frame(height: 4)

            if isOpen {
                details
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .dashboardCard(radius: 14, padding: 11)
    }

    private var details: some View {
        let top = max(1, project.byAgent.map(\.tokens).max() ?? 1)
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(project.byAgent) { agent in
                HStack(spacing: 8) {
                    Circle().fill(Brand.color(forAgent: agent.agent)).frame(width: 7, height: 7)
                    Text(agent.agent == "Claude Code" ? "Claude" : agent.agent)
                        .font(.system(size: 12))
                        .frame(width: 58, alignment: .leading)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.06))
                            Capsule().fill(Brand.color(forAgent: agent.agent))
                                .frame(width: max(3, geo.size.width * CGFloat(agent.tokens) / CGFloat(top)))
                        }
                    }
                    .frame(height: 4)
                    Text(TokenEstimator.korean(agent.tokens))
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .frame(minWidth: 44, alignment: .trailing)
                }
            }
            // Quick actions — only for projects that still exist on disk.
            if privateLabel == nil, ProjectActionPolicy.isDirectory(project.path) {
                HStack(spacing: 6) {
                    chip("Finder", "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.path)])
                    }
                    chip("터미널", "terminal") { Self.openTerminal(at: project.path) }
                    if FileManager.default.fileExists(atPath: project.path + "/.git") {
                        // Only drawn while details are shown (`privateLabel == nil`).
                        chip("코드 부채", "checklist") {
                            BuildLogWindow.show(debtProject: project.path, hidePrivateDetails: false)
                        }
                    }
                }
                .padding(.top, 3)
            }
        }
        .padding(.top, 1)
    }

    private func chip(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 11.5))
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
    }

    /// Open Terminal.app at the given directory.
    private static func openTerminal(at path: String) {
        // Re-checked at click time: the path may have been replaced by a file since it was drawn.
        guard ProjectActionPolicy.isDirectory(path) else { return }
        let url = URL(fileURLWithPath: path)
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([url], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// One horizontal bar split into proportional colored segments.
struct SplitBar: View {
    var parts: [(value: Int, color: Color)]

    var body: some View {
        GeometryReader { geo in
            let shown = parts.filter { $0.value > 0 }
            let total = max(1, shown.reduce(CGFloat.zero) { $0 + CGFloat($1.value) })
            let gaps = CGFloat(max(0, shown.count - 1)) * 2
            HStack(spacing: 2) {
                ForEach(shown.indices, id: \.self) { index in
                    Capsule().fill(shown[index].color)
                        .frame(width: max(3, (geo.size.width - gaps) * CGFloat(shown[index].value) / total))
                }
            }
        }
    }
}

// MARK: - Activity

struct ActivityList: View {
    @EnvironmentObject var model: DashboardModel
    @EnvironmentObject var ui: DashboardUIState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.recent.isEmpty {
                PanelEmptyState(symbol: "sparkle", title: "아직 최적화 기록이 없어요", detail: "ContextOS의 최적화 호출이 기록되면 여기에 표시돼요.")
            } else {
                ForEach(Self.groups(model.recent), id: \.day) { group in
                    Text(CalendarGrid.heading(group.day))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                        .padding(.leading, 2)
                    ForEach(group.events, id: \.timestamp) { event in
                        row(event, today: group.day == TimeKeys.localDay(Date().timeIntervalSince1970))
                    }
                }
            }
        }
    }

    private func row(_ e: UsageEvent, today: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 11))
                .foregroundStyle(Brand.accent)
                .frame(width: 26, height: 26)
                .background(Brand.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(ui.hidePrivateDetails || e.query.isEmpty ? "컨텍스트 최적화" : e.query)
                    .font(.system(size: 12.5))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text((ui.hidePrivateDetails ? "프로젝트 숨김" : (e.project as NSString).lastPathComponent) + " · 파일 \(e.fileCount)개 · "
                     + (today ? LiveHeader.ago(Date(timeIntervalSince1970: e.timestamp))
                              : Self.clock.string(from: Date(timeIntervalSince1970: e.timestamp))))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Text("−" + TokenEstimator.korean(e.savedTokens))
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(Brand.positive)
                .help("덜 전달한 토큰 · 추정 — 전체 파일을 보냈을 때와 비교한 값이에요")
                .accessibilityLabel("덜 전달한 토큰 추정 \(TokenEstimator.korean(e.savedTokens))")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Brand.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "a h:mm"
        return formatter
    }()

    /// Events grouped by local day, newest day first, keeping their order.
    static func groups(_ events: [UsageEvent]) -> [(day: String, events: [UsageEvent])] {
        var out: [(day: String, events: [UsageEvent])] = []
        for event in events {
            let day = TimeKeys.localDay(event.timestamp)
            if let last = out.indices.last, out[last].day == day {
                out[last].events.append(event)
            } else {
                out.append((day, [event]))
            }
        }
        return out
    }
}

// MARK: - AI connections

/// Each card keeps four facts apart: the MCP entry, the prompt hook, the last
/// real tool call, and the week's calls. A configured entry is never taken as
/// proof of use; only a recorded call is.
struct AgentsList: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @EnvironmentObject var model: DashboardModel
    @EnvironmentObject var ui: DashboardUIState
    var compact = false

    var body: some View {
        let managed = Self.ordered(model.agents.filter { ManagedAgent(rawValue: $0.name) != nil })
        let detectedOnly = model.agents.filter { ManagedAgent(rawValue: $0.name) == nil }
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            if let notice = ui.notice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: ui.noticeIsSticky ? "arrow.clockwise.circle" : "info.circle")
                        .accessibilityHidden(true)
                    Text(notice)
                        .foregroundStyle(ui.noticeIsSticky ? Color.primary : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { ui.dismissNotice() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PanelPressStyle())
                    .help("안내 닫기")
                    .accessibilityLabel("안내 닫기")
                }
                .font(.system(size: DashboardFont.caption))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .transition(.opacity)
            }
            if model.agents.isEmpty {
                emptyState(model.agentsKnown ? "찾은 AI 도구가 없어요." : "AI 도구를 확인하고 있어요.")
            }
            ForEach(managed) { agent in
                AgentCard(agent: agent, compact: compact)
            }
            if !detectedOnly.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("감지만 하는 도구").font(.system(size: compact ? 12 : 13, weight: .semibold))
                    Text(detectedOnly.map(\.name).joined(separator: " · ") + " — 설치 확인됨, 자동 연결 미지원")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(compact ? 12 : 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Brand.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
        .animation(PanelMotion.response(reduced: reduced), value: ui.notice)
        // A restart notice clears itself once that tool's first call arrives.
        .onAppear { ui.resolveNotice(with: model.contextUse) }
        .onChange(of: model.contextUse) { _, use in ui.resolveNotice(with: use) }
    }

    /// Connected tools first, then the ones a click away, then the rest.
    static func ordered(_ agents: [DetectedAgent]) -> [DetectedAgent] {
        func rank(_ agent: DetectedAgent) -> Int {
            switch agent.connection {
            case .configured: return 0
            case .notConfigured: return 1
            case .unsupported: return 2
            }
        }
        return agents.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }
}

/// The card's "요청 때 파일 안내" fact: whether the agent's prompt hook runs
/// ContextOS. Both Claude Code (settings.json) and Codex (hooks.json) have one.
struct PromptHookFact: Equatable {
    enum Tone: Equatable { case plain, good, warn }
    var value: String
    var tone: Tone
    var help: String

    /// `hintsToday` counts hints from every tool's hook together: the hook
    /// does not record which tool ran it, so a shared figure says so.
    /// `missing` lists hook events an older connection lacks (`PostToolUse`
    /// before 2026-12-16): the hint works, and applying again adds the rest.
    /// `leftoverInstruction` is the block an older connection wrote into the
    /// agent's instruction file: applying again removes it.
    static func of(agent: String, registered: Bool?, configured: Bool,
                   hintsToday: Int, toolsWithHook: Int, missing: [String] = [],
                   leftoverInstruction: Bool = false, approval: CodexHookApproval? = nil) -> PromptHookFact {
        let codex = agent == "Codex"
        let settingsFile = codex ? "Codex hooks.json" : "Claude Code 설정"
        let leftover = "\(codex ? "AGENTS.md" : "CLAUDE.md")에 예전 연결이 넣은 ContextOS 지침 블록이 남아 있어요. "
            + "모든 요청에 실리는 글이라, '연결'에서 다시 적용하면 지워요."
        switch registered {
        case .some(true) where approval?.blocksHook == true:
            // Registered but skipped: Codex runs it only once approved.
            return PromptHookFact(
                value: approval?.isDisabled == true ? "훅 등록됨 · Codex에서 꺼짐" : "훅 등록됨 · 승인 필요", tone: .warn,
                help: note(agent: agent, registered: true, configured: configured, approval: approval) ?? "")
        case .some(true) where !missing.isEmpty || leftoverInstruction:
            var reasons: [String] = []
            if !missing.isEmpty {
                reasons.append("\(settingsFile)에 새 ContextOS 훅(\(missing.joined(separator: "·")))이 없어요. "
                    + "'연결'에서 다시 적용하면 grep 검색 뒤에 찾은 이름의 정의 본문을 붙여 줘요.")
            }
            if leftoverInstruction { reasons.append(leftover) }
            return PromptHookFact(
                value: (codex ? "✓ 훅 등록됨" : "✓ 켜짐") + " · 연결을 다시 적용해 주세요", tone: .warn,
                help: reasons.joined(separator: " "))
        case .some(true):
            // A hint goes out only when a request names a file or function,
            // so a day without one is normal: say nothing rather than "0회".
            let shared = toolsWithHook > 1
            let count = hintsToday > 0
                ? " · 오늘 \(hintsToday.formatted())회" + (shared ? " · 두 도구 합계" : "") : ""
            return PromptHookFact(
                value: (codex ? "✓ 훅 등록됨" : "✓ 켜짐") + count, tone: .good,
                help: "요청에 파일·함수 이름이 나오면 그 위치를 AI에게 자동으로 알려 줘요 (\(agent) 프롬프트 훅)."
                    + (shared ? " 횟수는 Claude Code와 Codex를 합친 값이에요. 훅 기록에는 어느 도구였는지 남지 않아요." : ""))
        case .some(false):
            return PromptHookFact(
                value: "꺼짐 · " + (configured ? "연결을 다시 적용하면 " : "연결하면 ")
                    + (codex ? "훅이 추가돼요" : "켜져요"),
                tone: configured ? .warn : .plain,
                help: "\(settingsFile)에 ContextOS 프롬프트 훅이 없어요."
                    + (configured && leftoverInstruction ? " " + leftover : ""))
        case .none:
            return PromptHookFact(value: "지원 안 함", tone: .plain,
                                  help: "\(agent)에는 ContextOS가 등록하는 프롬프트 훅이 없어요.")
        }
    }

    /// Codex runs a newly registered hook only after the user approves it in
    /// /hooks, and runs it no more once it changes. The approval is read from
    /// Codex's config.toml; when it cannot be read the reminder stays.
    static func note(agent: String, registered: Bool?, configured: Bool, approval: CodexHookApproval? = nil) -> String? {
        guard agent == "Codex", configured, registered == true else { return nil }
        switch approval {
        case .approved: return nil
        case .needsApproval(_, changed: true):
            return "ContextOS 훅이 바뀌어 Codex가 실행하지 않고 있어요. Codex에서 /hooks를 열어 다시 승인해 주세요."
        case .needsApproval:
            return "Codex가 아직 ContextOS 훅을 실행하지 않아요. Codex에서 /hooks를 열어 ContextOS 훅 두 개(요청 시작·응답 끝)를 승인해 주세요."
        case .disabled:
            return "Codex /hooks에서 ContextOS 훅이 꺼져 있어 실행되지 않아요. 쓰려면 /hooks에서 다시 켜 주세요."
        case .unknown, nil:
            return "Codex에서 /hooks를 열어 ContextOS 훅을 승인해야 실행돼요."
        }
    }
}

/// What a managed agent's card says, decided without a view so it can be tested.
enum AgentCardStatus: Equatable {
    case notConnected
    /// Configured, with no call on record yet — normal right after connecting,
    /// until the tool is restarted and used. Neutral, never a warning.
    case awaitingFirstCall
    case inUse
    case calledRecently(Date)
    /// Called before, but not in the last seven days. The only warning state.
    case quiet

    static func of(configured: Bool, lastCall: Date?, now: Date = Date()) -> AgentCardStatus {
        guard configured else { return .notConnected }
        guard let lastCall else { return .awaitingFirstCall }
        let age = now.timeIntervalSince(lastCall)
        if age < ContextHealth.activeWindow { return .inUse }
        return age < 7 * 86_400 ? .calledRecently(lastCall) : .quiet
    }

    var isWarning: Bool { self == .quiet }

    func label(now: Date = Date()) -> String {
        switch self {
        case .notConnected: return "연결 안 됨"
        case .awaitingFirstCall: return "연결됨 · 첫 호출 대기"
        case .inUse: return "사용 중"
        case .calledRecently(let date): return "마지막 호출 " + LiveHeader.ago(date, now: now)
        case .quiet: return "7일 넘게 호출 없음"
        }
    }
}

private struct AgentCard: View {
    @EnvironmentObject var model: DashboardModel
    @EnvironmentObject var ui: DashboardUIState
    let agent: DetectedAgent
    let compact: Bool

    var body: some View {
        let client = model.contextUse.clients[agent.name]
        let status = AgentCardStatus.of(configured: agent.connection.isConfigured, lastCall: client?.lastCall)
        VStack(alignment: .leading, spacing: compact ? 10 : 12) {
            // The badge sits beside the name when both fit, and drops below it
            // in the narrow popover rather than squeezing the name away.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    identity
                    Spacer(minLength: 6)
                    badge(status).fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) {
                    identity
                    badge(status).fixedSize()
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6, alignment: .top),
                                     count: compact ? 2 : 4), alignment: .leading, spacing: 6) {
                fact("MCP 서버", agent.connection.isConfigured ? "✓ 설정됨" : "설정 안 됨",
                     tone: agent.connection.isConfigured ? .good : .plain)
                hookFact
                fact("AI의 마지막 요청", lastCallText(client, status: status),
                     tone: status.isWarning ? .warn : .plain)
                fact("7일 호출", "\((client?.week ?? 0).formatted())회")
            }
            if status == .awaitingFirstCall {
                Text("\(agent.name)를 다시 시작하면 연결돼요. 첫 요청이 오면 여기에 표시돼요.")
                    .font(.system(size: DashboardFont.footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = PromptHookFact.note(agent: agent.name, registered: agent.promptHook,
                                              configured: agent.connection.isConfigured, approval: agent.hookApproval) {
                Label(note, systemImage: "hand.raised")
                    .font(.system(size: DashboardFont.footnote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        .padding(compact ? 12 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.surface, in: RoundedRectangle(cornerRadius: compact ? 18 : 22, style: .continuous))
    }

    private var identity: some View {
        HStack(spacing: 10) {
            LogoBadge(subject: .agent(agent.name), side: compact ? 28 : 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(agent.name).font(.system(size: compact ? 13.5 : 16, weight: .semibold)).lineLimit(1)
                // A long settings path shortens in the middle; it does not
                // count toward whether the badge fits beside the name.
                Text(subtitle)
                    .font(.system(size: compact ? 10.5 : 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(idealWidth: 60, maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var subtitle: String {
        if ui.hidePrivateDetails { return agent.usage.summary }
        guard let path = agent.connection.configPath else { return agent.usage.summary }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    private var hookFact: some View {
        let hookFact = PromptHookFact.of(agent: agent.name, registered: agent.promptHook,
                                         configured: agent.connection.isConfigured,
                                         hintsToday: model.contextUse.today.hints,
                                         toolsWithHook: model.agents.filter { $0.promptHook == true && $0.hookApproval?.blocksHook != true }.count,
                                         missing: agent.missingHookEvents,
                                         leftoverInstruction: agent.leftoverInstruction,
                                         approval: agent.hookApproval)
        return fact("요청 때 파일 안내", hookFact.value, tone: hookFact.tone)
            .help(hookFact.help)
    }

    private func lastCallText(_ client: ContextUse.Client?, status: AgentCardStatus) -> String {
        guard let last = client?.lastCall else {
            return status == .awaitingFirstCall ? "아직 없음" : "기록 없음"
        }
        let today = client?.today ?? 0
        return LiveHeader.ago(last) + (today > 0 ? " · 오늘 \(today)회" : "")
    }

    private typealias Tone = PromptHookFact.Tone

    private func fact(_ title: String, _ value: String, tone: Tone = .plain) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 10.5)).foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: compact ? 11.5 : 12.5, weight: .medium).monospacedDigit())
                .foregroundStyle(tone == .good ? Brand.positive : tone == .warn ? Brand.caution : Color.primary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Brand.soft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func badge(_ status: AgentCardStatus) -> some View {
        let (fill, text): (Color, Color) = switch status {
        case .inUse: (Brand.positiveDot.opacity(0.14), Brand.positive)
        case .quiet: (Brand.caution.opacity(0.14), Brand.caution)
        case .notConnected, .awaitingFirstCall, .calledRecently: (Color.primary.opacity(0.07), Color.secondary)
        }
        Text(status.label())
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(text)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(fill, in: Capsule())
    }

    private var actions: some View {
        let busy = model.connectionBusy || ui.preparingAgent != nil
        return HStack(spacing: 8) {
            if ui.preparingAgent == agent.name { ProgressView().controlSize(.small) }
            if agent.connection.isConfigured {
                actionButton("연결 설정 미리보기") { model.connect(agent: agent.name, in: ui) }
                actionButton("해제") { model.disconnect(agent: agent.name, in: ui) }
            } else {
                Button { model.connect(agent: agent.name, in: ui) } label: {
                    Label("연결하기", systemImage: "link")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Brand.onAccent)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(Brand.accent, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(PanelPressStyle())
                .help("\(agent.name) 설정에 ContextOS MCP 서버를 등록해요. 적용 전에 바뀌는 내용을 보여줘요.")
            }
            actionButton("최근 백업 복구") { model.restoreSettings(agent: agent.name, in: ui) }
        }
        .disabled(busy)
    }

    private func actionButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 11)
                .frame(height: 28)
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.15)))
                .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressStyle())
        .foregroundStyle(Brand.accent)
    }
}

/// Whether this app's CLI and MCP are the same version, with a way to re-run
/// the check. Only this installation's binaries are inspected.
struct RuntimeCheckRow: View {
    @EnvironmentObject var model: DashboardModel
    var compact = false

    var body: some View {
        // One line with the button beside it when it fits; otherwise the whole
        // sentence wraps and the button moves underneath, so nothing is cut off.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                status.lineLimit(1)
                Spacer(minLength: 6)
                button
            }
            VStack(alignment: .leading, spacing: 8) {
                status.fixedSize(horizontal: false, vertical: true)
                button.padding(.leading, 18)
            }
        }
        .padding(.horizontal, compact ? 12 : 16).padding(.vertical, compact ? 9 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var status: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(text).font(.system(size: compact ? 11.5 : 13))
        }
    }

    private var button: some View {
        Button("진단 다시 실행") { model.checkRuntime() }
            .font(.system(size: 11.5))
            .controlSize(.small)
    }

    private var color: Color {
        switch model.runtimeCheck {
        case .matched: return Brand.positiveDot
        case .mismatched: return Brand.caution
        case .unknown: return Color.secondary.opacity(0.55)
        }
    }

    private var text: String {
        switch model.runtimeCheck {
        case .matched(let version): return "CLI·MCP 버전 일치 · \(version)"
        case .mismatched: return "CLI·MCP 버전을 확인하지 못했어요 · 앱 전체를 같은 위치에 다시 설치해 주세요"
        case .unknown: return "CLI·MCP 버전 확인 중"
        }
    }
}

/// The local log reading switch, with what turning it on means.
struct LogCollectionToggle: View {
    @ObservedObject private var settings = AppSettings.shared
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("AI 로컬 로그 집계", isOn: $settings.agentLogsEnabled)
                .font(.system(size: compact ? 12.5 : 14, weight: .semibold))
            Text("Codex·Claude Code 세션 파일에는 대화와 도구 출력이 들어 있을 수 있어요. 끄면 새 기록을 읽지 않고 기존 집계는 보존해요.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(compact ? 12 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// The large-file outline switch, off until the user turns it on.
struct LargeReadToggle: View {
    var compact = false
    @State private var enabled = ReadOutline.isEnabled()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("큰 파일은 목차 먼저 (Claude Code)", isOn: Binding(get: { enabled }, set: { on in
                try? ReadOutline.setEnabled(on)
                enabled = ReadOutline.isEnabled()
            }))
            .font(.system(size: compact ? 12.5 : 14, weight: .semibold))
            Text("2만 자가 넘는 코드 파일을 통째로 읽으려 하면 함수 목차를 먼저 보여 줘요(효과는 아직 재지 못했어요). 처음 켤 때는 '연결' 탭에서 Claude Code 연결 설정을 한 번 더 적용해 주세요. Claude Code 권한 설정에서 파일 읽기(Read)를 막거나 매번 묻도록 해 두었다면 작동하지 않아요.")
                .font(.system(size: compact ? 11 : 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(compact ? 12 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        // The menu-bar panel and the window each keep their own copy.
        .onAppear { enabled = ReadOutline.isEnabled() }
    }
}

/// Claude Code's "claude.ai 커넥터·안 쓴 스킬 설명 빼기", off until the user turns it
/// on. Flipping it opens the same preview as a connection; the switch follows
/// the file, so it only moves once the change is applied.
struct SlimToggle: View {
    @EnvironmentObject var model: DashboardModel
    @EnvironmentObject var ui: DashboardUIState
    var compact = false
    @State private var state: Slim.State? = Slim.State()
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Toggle("claude.ai 커넥터·안 쓴 스킬 설명 빼기 (Claude Code)", isOn: Binding(get: { Self.isOn(state) }, set: { on in
                    model.setSlim(on, in: ui)
                }))
                .font(.system(size: compact ? 12.5 : 14, weight: .semibold))
                .disabled(!loaded || state == nil || model.connectionBusy || ui.preparingAgent != nil)
                // Reading the transcripts can take a few seconds.
                if ui.preparingAgent == DashboardModel.slimPreparing { ProgressView().controlSize(.small) }
            }
            Text(Self.detail(state))
                .font(.system(size: compact ? 11 : 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(compact ? 12 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        // Read again when a preview closes (applied or not) and on showing.
        .task(id: ui.connectionPreview == nil) {
            state = await DashboardModel.slimState()
            loaded = true
        }
    }

    static func isOn(_ state: Slim.State?) -> Bool { state?.isOn == true }

    static func detail(_ state: Slim.State?) -> String {
        guard state != nil else { return "Claude Code 설정(settings.json)을 안전하게 읽지 못해 바꿀 수 없어요." }
        return "요청마다 실리는 claude.ai 커넥터와 최근 30일 안 쓴 스킬 설명·동기화 플러그인·플러그인 추천 도구를 빼요. 바꿀 내용을 먼저 보여 줘요."
    }
}

/// The long-conversation notice switch, on until the user turns it off.
struct LongSessionNoticeToggle: View {
    var compact = false
    @State private var enabled = LongSessionNotice.isEnabled()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("대화가 길어지면 알림 (Claude Code·Codex)", isOn: Binding(get: { enabled }, set: { on in
                try? LongSessionNotice.setEnabled(on)
                enabled = LongSessionNotice.isEnabled()
            }))
            .font(.system(size: compact ? 12.5 : 14, weight: .semibold))
            Text("한 대화가 20만 토큰을 넘으면 Claude Code·Codex 화면에 한 줄로 알려 줘요(이후 20만마다 한 번). AI에게는 전달되지 않아 토큰이 들지 않아요. Codex는 /hooks에서 훅을 승인해야 나와요.")
                .font(.system(size: compact ? 11 : 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(compact ? 12 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        // The menu-bar panel and the window each keep their own copy.
        .onAppear { enabled = LongSessionNotice.isEnabled() }
    }
}

/// A quiet sentence where a list would be.
func emptyState(_ text: String) -> some View {
    Text(text)
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
        .padding(.horizontal, 2)
}
