import SwiftUI
import ContextOSCore
import ContextOSUsage

/// What the Today page shows, derived without any view so it can be tested.
enum TodayDashboardData {
    struct Day: Identifiable, Equatable {
        var date: Date
        /// nil means no record for that day, never a fabricated zero.
        var total: Int64?
        var claude: Int64
        var codex: Int64
        var id: Date { date }
    }
    struct Project: Identifiable, Equatable {
        /// The collector's label, unique even when two folders share a name.
        var key: String = ""
        var name: String
        var claude: Int64
        var codex: Int64
        var percent: Int
        var id: String { key.isEmpty ? name : key }
        var total: Int64 { UsageNumbers.add(claude, codex) }
    }

    static func tokens(_ value: Int64?) -> String {
        value.map { TokenEstimator.korean(Int($0)) } ?? "—"
    }

    static func week(_ snapshot: ConcurrentUsageSnapshot) -> [Day] {
        snapshot.widget.days.map { day in
            let agents = snapshot.week.agentDays[day.date] ?? [:]
            return Day(date: day.date, total: day.tokens,
                       claude: agents["Claude Code"] ?? 0, codex: agents["Codex"] ?? 0)
        }
    }

    /// "몰렸어요" only when one day really holds half of the week.
    /// While logs are still being read, no day is called the biggest yet.
    static func headline(_ days: [Day], reading: Bool = false) -> String? {
        if reading { return "기록 집계 중 · 숫자가 더 늘 수 있어요" }
        let known = days.compactMap { day in day.total.map { (date: day.date, tokens: $0) } }
        guard let top = known.max(by: { $0.tokens < $1.tokens }), top.tokens > 0 else { return nil }
        let sum = known.reduce(Int64(0)) { UsageNumbers.add($0, $1.tokens) }
        let parts = Calendar.current.dateComponents([.month, .day], from: top.date)
        let name = "\(parts.month ?? 0)월 \(parts.day ?? 0)일"
        let concentrated = known.count > 1 && Double(top.tokens) >= Double(sum) / 2
        let lead: String = concentrated ? "\(name)에 몰렸어요" : "가장 많은 날 \(name)"
        let amount: String = tokens(top.tokens)
        return "\(lead) · \(amount)"
    }

    static func projects(_ week: WeekUsage, limit: Int = 3) -> (rows: [Project], otherCount: Int, otherPercent: Int) {
        var all: [Project] = []
        for (name, agents) in week.projects {
            let project = Project(key: name, name: name, claude: agents["Claude Code"] ?? 0,
                                  codex: agents["Codex"] ?? 0, percent: 0)
            if project.total > 0 { all.append(project) }
        }
        all.sort { (left: Project, right: Project) -> Bool in
            if left.total != right.total { return left.total > right.total }
            return left.name < right.name
        }
        var sum: Double = 0
        for project in all { sum += Double(project.total) }
        func percent(_ value: Double) -> Int { sum > 0 ? Int((value / sum * 100).rounded()) : 0 }
        var rows: [Project] = Array(all.prefix(limit))
        var folders: [String: Int] = [:]
        for project in all { folders[folderName(project.key), default: 0] += 1 }
        for index in rows.indices {
            rows[index].percent = percent(Double(rows[index].total))
            // The path code is only worth reading when two folders share a name.
            let folder = folderName(rows[index].key)
            if folders[folder] == 1 { rows[index].name = folder }
        }
        var rest: Double = 0
        for project in all.dropFirst(limit) { rest += Double(project.total) }
        return (rows, max(0, all.count - limit), percent(rest))
    }

    /// "ContextOS · 4de0" → "ContextOS"; other labels are left alone.
    static func folderName(_ label: String) -> String {
        guard let separator = label.range(of: " · ", options: .backwards) else { return label }
        let code = label[separator.upperBound...]
        guard code.count == 4, code.allSatisfy(\.isHexDigit) else { return label }
        return String(label[..<separator.lowerBound])
    }

    /// Yesterday is a whole day, and the wording says so.
    static func comparisonSentence(today: Int64?, yesterday: Int64?) -> String {
        guard let today, let yesterday else { return "어제와 비교할 기록이 없어요" }
        guard yesterday > 0 else { return today == 0 ? "어제와 같아요" : "어제는 기록이 0이었어요" }
        let percent = (Double(today) / Double(yesterday) - 1) * 100
        if percent > 999 { return "어제 전체보다 훨씬 많아요" }
        let rounded = Int(percent.rounded())
        if rounded == 0 { return "어제 전체와 비슷해요" }
        return "어제 전체보다 \(abs(rounded))% \(rounded > 0 ? "많아요" : "적어요")"
    }

    /// Nothing has ever been recorded here. A snapshot still loading is not this.
    static func isFirstRun(collection: Bool, fresh: Bool, snapshot: WidgetUsageSnapshot,
                           savingsKnown: Bool, optimizations: Int) -> Bool {
        guard savingsKnown, optimizations == 0 else { return false }
        guard collection else { return true }
        return fresh && !snapshot.providers.isEmpty && snapshot.days.allSatisfy { $0.tokens == nil }
            && !snapshot.providers.contains { $0.isCollecting == true || $0.hasCollectionFailure }
    }
}

struct TodayDashboard: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @EnvironmentObject private var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState
    @ObservedObject private var settings = AppSettings.shared
    let workTime: WorkTimeController
    let openConnections: () -> Void
    @State private var showCollection = false
    @State private var showAllRecent = false

    private var usage: WidgetUsageSnapshot { model.concurrentUsage.widget }
    private var collecting: Bool { model.agentLogCollectionEnabled }
    private var fresh: Bool { collecting && model.hasFreshConcurrentUsage() && !usage.isSample && !usage.providers.isEmpty }
    /// A cold read after launch fills the totals in over several refreshes.
    private var reading: Bool { usage.providers.contains { $0.isCollecting == true } }
    private var hasOptimizations: Bool { model.savingsDisplayAvailable && model.queryCount > 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if TodayDashboardData.isFirstRun(collection: collecting, fresh: model.hasFreshConcurrentUsage(), snapshot: usage,
                                             savingsKnown: model.savingsDisplayAvailable, optimizations: model.queryCount) {
                firstRun
            } else {
                TodayStatusBanner(live: model.live, mascot: settings, sessions: model.concurrentUsage.sessions,
                                  collecting: collecting, hidePrivateDetails: ui.hidePrivateDetails)
                    .panelEntrance(0)
                usageCard.panelEntrance(1)
                if !collecting {
                    enableLogsCard
                } else if !fresh {
                    card { Text("최신 집계를 확인하고 있어요.").foregroundStyle(.secondary) }
                } else {
                    TodayWeekChart(days: TodayDashboardData.week(model.concurrentUsage), reading: reading)
                        .panelEntrance(2)
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 10) {
                            projectsCard.frame(minWidth: 260)
                            modelsCard.frame(minWidth: 260)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        VStack(spacing: 10) { projectsCard; modelsCard }
                    }
                    .panelEntrance(3)
                }
                recentCard.panelEntrance(4)
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) { content() }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .dashboardCard(radius: 22, padding: 18)
    }

    // MARK: Figures

    private var usageCard: some View {
        let today = MainDashboardEvidence.tokenTotal(usage, collection: collecting, fresh: model.hasFreshConcurrentUsage())
        let sentence: String = !collecting ? "로그 집계가 꺼져 있어요"
            : !fresh ? "집계를 확인하고 있어요"
            : today.map { "오늘 \(TodayDashboardData.tokens($0)) 토큰 썼어요" }
                // Right after launch the logs are still being read in bounded
                // chunks: no figure yet is not the same as no use today.
                ?? (reading ? "오늘 기록을 읽고 있어요" : "아직 오늘 기록이 없어요")
        return card {
            Text(Date().formatted(date: .complete, time: .omitted)).font(.subheadline).foregroundStyle(.secondary)
            Text(sentence)
                .font(.system(size: 28, weight: .bold)).tracking(-0.5).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6)
                .rollingFigure(sentence, reduced: reduced)
                .help("Codex·Claude Code의 로컬 기록에 남은 토큰이에요. 전체 계정 사용량이나 남은 한도가 아니에요.")
            if fresh {
                HStack(spacing: 10) {
                    note(reading ? "집계 중 · 더 늘 수 있어요"
                         : TodayDashboardData.comparisonSentence(today: usage.today, yesterday: usage.yesterday))
                    if usage.health != "로컬 기록 집계" {
                        Button { showCollection = true } label: {
                            Label(usage.health, systemImage: "info.circle").font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(usage.providers.contains(where: \.hasCollectionFailure) ? Brand.caution : Color.secondary)
                        .popover(isPresented: $showCollection, arrowEdge: .bottom) { collectionDetail }
                    }
                }
            }
            HStack(alignment: .top, spacing: 8) {
                savingsTile
                TodayDevelopmentCard(model: workTime)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 6)
        }
    }

    private var collectionDetail: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(usage.providers.filter { $0.state != .unsupported }) { provider in
                VStack(alignment: .leading, spacing: 3) {
                    Text(provider.name).font(.subheadline.bold())
                    Text(provider.statusLabel).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("이 Mac의 Codex·Claude Code 기록만 포함해요.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(14).frame(width: 300, alignment: .leading)
    }

    private var savingsTile: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("덜 전달한 토큰 · 추정").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                .minimumScaleFactor(0.8)
            TodayFigure(text: hasOptimizations ? TokenEstimator.korean(model.todaySaved) : "—",
                        known: hasOptimizations, color: Brand.positive)
            note(model.savingsStatus ?? (hasOptimizations
                 ? "누적 \(TokenEstimator.korean(model.totalSaved)) · \(model.queryCount.formatted())회" : "최적화 기록 없음"))
            note("청구액 아님")
        }
        .todayTile()
        .help("ContextOS가 선택한 컨텍스트와 전체 파일 크기를 비교한 추정치예요.")
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Breakdown

    private var projectsCard: some View {
        let shares = TodayDashboardData.projects(model.concurrentUsage.week)
        return card {
            heading("어디에 썼는지", trailing: "7일")
            if shares.rows.isEmpty { note("확인 가능한 프로젝트 기록이 없어요") }
            ForEach(Array(shares.rows.enumerated()), id: \.element.id) { index, project in
                TodayShareRow(rank: index + 1,
                              name: ui.hidePrivateDetails ? "프로젝트 \(index + 1)" : project.name,
                              value: project.percent == 0 ? "<1%" : "\(project.percent)%",
                              parts: [(project.claude, Brand.claude), (project.codex, Brand.codex)],
                              fraction: Double(project.percent) / 100,
                              spoken: "Claude \(TodayDashboardData.tokens(project.claude)), Codex \(TodayDashboardData.tokens(project.codex))")
            }
            if shares.otherCount > 0 { note("기타 \(shares.otherCount)개 · \(shares.otherPercent)%") }
        }
    }

    private var modelsCard: some View {
        let preview = ModelUsagePreview(model.concurrentUsage.todayModels)
        return card {
            heading("모델", trailing: "오늘")
            if preview.visible.isEmpty { note("확인 가능한 오늘 모델 기록이 없어요") }
            ForEach(preview.visible) { item in
                TodayShareRow(name: (item.key.provider == "Claude Code" ? "Claude" : item.key.provider) + " · " + item.key.model,
                              value: TodayDashboardData.tokens(item.tokens),
                              parts: [(item.tokens, Brand.color(forAgent: item.key.provider))],
                              fraction: preview.totalTokens > 0 ? Double(item.tokens) / Double(preview.totalTokens) : 0,
                              spoken: item.key.provider)
            }
            if preview.hiddenCount > 0 { note("기타 \(preview.hiddenCount)개 · \(TodayDashboardData.tokens(preview.hiddenTokens))") }
        }
    }

    private func heading(_ title: String, trailing: String) -> some View {
        HStack {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Spacer()
            Text(trailing).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var recentCard: some View {
        let events = model.savingsDisplayAvailable ? model.recent : []
        return card {
            HStack {
                Text("최근 최적화").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if events.count > 3 {
                    Button(showAllRecent ? "접기" : "전체 보기") { showAllRecent.toggle() }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                }
            }
            if events.isEmpty { note("확인된 최적화 기록이 아직 없어요.") }
            ForEach(Array(events.prefix(showAllRecent ? events.count : 3).enumerated()), id: \.offset) { _, event in
                Divider().opacity(0.6)
                recentRow(event)
            }
        }
    }

    private func recentRow(_ event: UsageEvent) -> some View {
        let date = Date(timeIntervalSince1970: event.timestamp)
        let when = date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
        let project = ui.hidePrivateDetails ? "프로젝트 숨김" : (event.project as NSString).lastPathComponent
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(ui.hidePrivateDetails || event.query.isEmpty ? "컨텍스트 최적화" : event.query)
                    .font(.system(size: 13)).lineLimit(1)
                Text("\(project) · 파일 \(event.fileCount)개 · \(when)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 2) {
                Text("−" + TokenEstimator.korean(event.savedTokens))
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Brand.positive)
                Text("\(TokenEstimator.korean(event.fullTokens)) → \(TokenEstimator.korean(event.selectedTokens))")
                    .font(.caption).foregroundStyle(.secondary)
                    .help("전체 파일 추정 토큰 → 선택해 전달한 추정 토큰")
            }
            .monospacedDigit().fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Empty states

    private var enableLogsCard: some View {
        card {
            Text("AI 로컬 로그 집계가 꺼져 있어요").font(.headline)
            note("켜면 사용량, 7일 흐름, 프로젝트와 모델이 보여요. 로그에는 대화와 도구 출력이 포함될 수 있어요.")
            Button("집계 켜기") { settings.agentLogsEnabled = true }
        }
    }

    private var firstRun: some View {
        card {
            Text("세 단계면 기록이 쌓여요").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            step(1, "AI 도구 연결", detail: nil, done: model.connected) {
                Button("AI 연결로 이동", action: openConnections)
            }
            Divider()
            step(2, "로컬 로그 집계 켜기", detail: "로그에는 대화와 도구 출력이 포함될 수 있어요.", done: collecting) {
                Button("집계 켜기") { settings.agentLogsEnabled = true }
            }
            Divider()
            step(3, "연결한 도구에서 첫 작업 하기", detail: nil, done: false) {
                Text("대기").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func step<Action: View>(_ number: Int, _ title: String, detail: String?, done: Bool,
                                    @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle")
                .foregroundStyle(done ? Brand.positive : Color.secondary)
                .accessibilityLabel(done ? "완료" : "\(number)단계")
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { note(detail) }
            }
            Spacer()
            if done { Text("완료").font(.caption).foregroundStyle(.secondary) } else { action() }
        }
        .padding(.vertical, 4)
    }
}

private extension View {
    /// A quieter block inside a card.
    func todayTile() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(13)
            .background(Brand.soft, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct TodayFigure: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let text: String
    let known: Bool
    var color: Color = .primary
    var body: some View {
        Text(text).font(.system(size: 25, weight: .semibold)).monospacedDigit()
            .foregroundStyle(known ? color : Color.secondary)
            .lineLimit(1).minimumScaleFactor(0.6)
            .rollingFigure(text, reduced: reduced)
    }
}

/// 뭉치 and what the agents are doing right now.
private struct TodayStatusBanner: View {
    @ObservedObject var live: LiveStatus
    @ObservedObject var mascot: AppSettings
    let sessions: [ObservedSession]
    let collecting: Bool
    let hidePrivateDetails: Bool
    @Environment(\.colorScheme) private var colorScheme
    @State private var hidden = false

    var body: some View {
        TimelineView(PanelClockSchedule(paused: hidden)) { context in
            let detail = LiveHeader.detail(live, enabled: collecting, hidePrivateDetails: hidePrivateDetails, now: context.date)
            HStack(spacing: 12) {
                MungchiFace(palette: MungchiPalette(hex: mascot.mascotTint, dark: colorScheme == .dark),
                            gaze: collecting && live.working ? 1 : 0)
                    .frame(width: 34, height: 30)
                    // A pale or white 뭉치 would vanish into the white card.
                    .frame(width: 46, height: 42)
                    .background(Brand.soft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Circle().fill(LiveHeader.statusColor(live, enabled: collecting))
                            .frame(width: 7, height: 7).accessibilityHidden(true)
                        Text(LiveHeader.phaseTitle(live, enabled: collecting)).font(.headline)
                    }
                    Text([detail.status, detail.project].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 3) {
                    ForEach(others, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                }
            }
            .dashboardCard(radius: 22, padding: 16)
        }
        .onReceive(NotificationCenter.default.publisher(for: .contextOSPopoverOpened)) {
            if $0.object as? DashboardSurface == .window { hidden = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .contextOSPopoverClosed)) {
            if $0.object as? DashboardSurface == .window { hidden = true }
        }
    }

    /// Known work in the tools the headline is not already about.
    private var others: [String] {
        guard collecting else { return [] }
        return ["Claude Code", "Codex"].compactMap { agent in
            guard agent != live.agent else { return nil }
            let mine = sessions.filter { $0.agent == agent }
            let working = mine.filter { $0.state == .working }.count
            let waiting = mine.filter { $0.state == .waiting }.count
            guard working + waiting > 0 else { return nil }
            return agent + " " + MainDashboardEvidence.sessionLine(working: working, waiting: waiting)
        }
    }
}

private struct TodayDevelopmentCard: View {
    @ObservedObject var model: WorkTimeController

    var body: some View {
        let activity = model.snapshot.activity
        let time = activity.flatMap { $0.stale(at: Date()) ? nil : $0.estimatedNanoseconds }
        VStack(alignment: .leading, spacing: 8) {
            Text("개발 시간").font(.subheadline).foregroundStyle(.secondary)
            TodayFigure(text: DashboardDuration.text(time), known: time != nil)
            Text(model.foregroundEnabled ? model.developmentTimeStatus : "자동 기록이 꺼져 있어요")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !model.foregroundEnabled {
                Button("기록 켜기") { model.setForegroundEnabled(true) }.controlSize(.small)
            }
        }
        .todayTile()
        .help("IDE·터미널에서 활동한 시간을 추정해요. 5분간 입력이 없거나 잠금·절전 중이면 쉬어요. 입력 내용과 문서 제목은 읽지 않아요.")
    }
}

/// Seven daily totals, split by provider, on one linear scale from zero.
private struct TodayWeekChart: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let days: [TodayDashboardData.Day]
    let reading: Bool
    @State private var grown = false
    private static let height: CGFloat = 84

    var body: some View {
        let top = max(1, days.compactMap(\.total).max() ?? 1)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(TodayDashboardData.headline(days, reading: reading) ?? "확인 가능한 기록이 없어요")
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    Text("최근 7일").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                legend("Claude", Brand.claude)
                legend("Codex", Brand.codex)
            }
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                    bar(day, top: top, index: index)
                }
            }
            .onAppear { grown = true }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardCard(radius: 22, padding: 18)
    }

    private func legend(_ name: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(name).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func bar(_ day: TodayDashboardData.Day, top: Int64, index: Int) -> some View {
        let isToday = Calendar.current.isDateInToday(day.date)
        let parts = Calendar.current.dateComponents([.month, .day], from: day.date)
        let label = isToday ? "오늘" : "\(parts.month ?? 0)/\(parts.day ?? 0)"
        let total = day.total ?? 0
        let height = total > 0 ? max(3, Self.height * CGFloat(Double(total) / Double(top))) : 0
        let split = Double(day.claude) + Double(day.codex)
        let claude = split > 0 ? height * CGFloat(Double(day.claude) / split) : 0
        let spoken = day.total == nil ? "기록 없음"
            : "\(TodayDashboardData.tokens(day.total)) 토큰, Claude \(TodayDashboardData.tokens(day.claude)), Codex \(TodayDashboardData.tokens(day.codex))"
        return VStack(spacing: 3) {
            Text(TodayDashboardData.tokens(day.total))
                .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.7)
            VStack(spacing: claude > 0 && claude < height ? 1 : 0) {
                if height - claude > 0 { Rectangle().fill(Brand.codex).frame(height: height - claude) }
                if claude > 0 { Rectangle().fill(Brand.claude).frame(height: claude) }
            }
            .frame(maxWidth: 30)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .scaleEffect(y: grown || reduced ? 1 : 0.04, anchor: .bottom)
            .animation(PanelMotion.growth(reduced: reduced, index: index), value: grown)
            .animation(PanelMotion.meter(reduced: reduced), value: height)
            Text(label).font(.caption2).foregroundStyle(isToday ? Color.primary : .secondary)
        }
        .frame(maxWidth: .infinity)
        .help("\(label) · \(spoken)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(spoken)
    }
}

private struct TodayShareRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var filled = false
    var rank: Int? = nil
    let name: String
    let value: String
    let parts: [(Int64, Color)]
    /// Share of the whole, 0...1: the length of the filled bar.
    let fraction: Double
    let spoken: String

    var body: some View {
        HStack(spacing: 10) {
            if let rank {
                Text("\(rank)").font(.system(size: 12, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .background(Brand.soft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            bars
        }
        .help(spoken)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue("\(value), \(spoken)")
    }

    private var bars: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Text(value).font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    SplitBar(parts: parts.map { (value: Int($0.0), color: $0.1) })
                        .frame(width: geometry.size.width * CGFloat(filled || reduced ? min(1, max(0, fraction)) : 0))
                        .clipped()
                        .animation(PanelMotion.meter(reduced: reduced), value: fraction)
                        .animation(PanelMotion.meter(reduced: reduced), value: filled)
                }
            }
            .frame(height: 5)
            .onAppear { filled = true }
        }
    }
}
