import SwiftUI
import ContextOSCore
import ContextOSUsage
import ContextOSUsageUI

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

    /// A chart bar is about 30pt wide: from 1000만 the decimal goes, so the
    /// figure is not cut off ("3917.2만" → "3917만"). The widget uses the same rule.
    static func barTokens(_ value: Int64?) -> String {
        KoreanTokenText.short(value)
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

    /// Every model's tokens for the period, largest first.
    static func models(_ snapshot: ConcurrentUsageSnapshot, period: DashboardPeriod) -> [TodayModelUsage] {
        guard period == .week else { return snapshot.todayModels }
        return TodayModelUsage.ordered(snapshot.week.models.map {
            TodayModelUsage(provider: $0.key.provider, model: $0.key.model, tokens: $0.value)
        })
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
    @EnvironmentObject private var model: DashboardModel
    @EnvironmentObject private var ui: DashboardUIState
    @ObservedObject private var settings = AppSettings.shared
    let workTime: WorkTimeController
    @State private var showCollection = false

    private var usage: WidgetUsageSnapshot { model.concurrentUsage.widget }
    private var collecting: Bool { model.agentLogCollectionEnabled }
    private var fresh: Bool { collecting && model.hasFreshConcurrentUsage() && !usage.isSample && !usage.providers.isEmpty }
    /// A cold read after launch fills the totals in over several refreshes.
    private var reading: Bool { usage.providers.contains { $0.isCollecting == true } }
    private var figures: ContextUse.Figures { model.contextUse.figures(ui.period) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if TodayDashboardData.isFirstRun(collection: collecting, fresh: model.hasFreshConcurrentUsage(), snapshot: usage,
                                             savingsKnown: model.savingsDisplayAvailable, optimizations: model.queryCount)
                && model.contextUse.week.isEmpty && !model.contextUse.week.deliveredOnItsOwn {
                firstRun
            } else {
                TodayStatusBanner(period: $ui.period).panelEntrance(0)
                funnel.panelEntrance(1)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 10) {
                        recentCard.frame(minWidth: 420).layoutPriority(1)
                        indexCard.frame(minWidth: 300, maxWidth: 380)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 10) { recentCard; indexCard }
                }
                .panelEntrance(2)
                reference.panelEntrance(3)
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) { content() }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .dashboardCard(radius: 22, padding: 18)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func sectionCaption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
    }

    // MARK: Hints, calls, reuse

    private var funnel: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionCaption("AI를 도운 기록 · " + ui.period.rawValue)
            // Four across when they fit, otherwise two by two; never a gap at the end.
            ViewThatFits(in: .horizontal) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 190), spacing: 10), count: 4),
                          spacing: 10) { funnelTiles }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 2),
                          spacing: 10) { funnelTiles }
            }
            if figures.outlines > 0 {
                Label("큰 파일은 목차 먼저 · \(figures.outlines.formatted())회", systemImage: "list.bullet.indent")
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 4)
                    .help("2만 자가 넘는 코드 파일을 통째로 읽으려 할 때, 함수 목차를 먼저 준 횟수예요.")
            }
            if figures.followUps > 0 {
                Label("검색 뒤 정의 · \(figures.followUps.formatted())회", systemImage: "text.magnifyingglass")
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 4)
                    .help("AI가 검색한 뒤, 찾은 이름의 정의를 함께 보낸 횟수예요.")
            }
            if let memory = figures.memoryLine {
                Label(memory, systemImage: "bookmark")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
                    .help("AI가 메모를 저장하거나(remember) 찾아본(recall) 횟수와, 요청 때 파일 안내·이전 작업 이어 보기(restore_session)·코드 결과에 저장된 메모를 함께 보낸 횟수예요.")
            }
        }
        .help("ContextOS가 이 Mac에 남긴 호출 횟수예요. 요청 문장이나 파일 이름은 기록하지 않아요.")
    }

    // Counts only. A hint goes out just when a request names a file or
    // function, so calls as a share of hints says nothing.
    @ViewBuilder
    private var funnelTiles: some View {
                FunnelTile(title: "① 파일 안내", value: "\(figures.hints.formatted())회",
                           caption: "요청에 파일·함수 이름이 나왔을 때 위치를 알려 준 횟수")
                    .help(ContextTerms.hintsScope)
                FunnelTile(title: "② AI의 요청", value: "\(figures.calls.formatted())회",
                           caption: "AI가 코드·규칙 등을 받아 간 횟수")
                FunnelTile(title: "③ " + ContextTerms.receipt, value: "\(figures.receiptSent.formatted())",
                           suffix: "/ \(figures.reads.formatted())",
                           caption: "코드 읽기 \(figures.reads.formatted())회 중, AI가 이미 받은 코드를 알려 와 다시 보내지 않은 횟수"
                                + (figures.bodiesElided > 0 ? " · 뺀 코드 \(figures.bodiesElided.formatted())개" : ""))
                    .help(ContextTerms.receiptExplanation(sent: figures.receiptSent, reads: figures.reads))
                FunnelTile(title: ContextTerms.incomplete, value: "\(figures.incomplete.formatted())회",
                           caption: "필요한 코드를 일부 못 보낸 횟수",
                           warn: figures.incomplete > 0)
    }

    // MARK: Recent deliveries

    private var recentEvents: [UsageEvent] {
        guard model.savingsDisplayAvailable else { return [] }
        let cutoff = ui.period == .today ? Calendar.current.startOfDay(for: Date())
            : Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: Date())) ?? Date()
        return model.recent.filter { $0.timestamp >= cutoff.timeIntervalSince1970 }
    }

    private var recentCard: some View {
        let events = recentEvents
        return card {
            HStack {
                Text("최근 컨텍스트 전달").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("전체 보기") {
                    ui.tab = .activity
                    ui.windowPage = .history
                }
                .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            }
            // Only reads that sent less than the whole files are kept here, so say
            // that: "AI의 요청 14회" beside "no record" read as a broken count.
            if events.isEmpty { note((ui.period == .today ? "오늘은" : "최근 7일 동안") + " 코드를 줄여서 보낸 기록이 없어요. 파일을 통째로 보낸 요청은 여기에 나오지 않아요.") }
            ForEach(Array(events.prefix(5).enumerated()), id: \.offset) { _, event in
                Divider().opacity(0.6)
                DeliveryRow(event: event, hidden: ui.hidePrivateDetails)
            }
        }
    }

    // MARK: Project index

    private var indexCard: some View {
        card {
            Text("프로젝트 인덱스").font(.headline).accessibilityAddTraits(.isHeader)
            if model.contextUse.projects.isEmpty {
                note("아직 ContextOS를 쓴 프로젝트가 없어요.")
            } else if model.indexStatuses.isEmpty {
                note("인덱스 상태를 확인하고 있어요.")
            }
            ForEach(Array(model.indexStatuses.enumerated()), id: \.element.id) { index, status in
                Divider().opacity(0.6)
                IndexRow(status: status, label: ui.hidePrivateDetails ? "프로젝트 \(index + 1)" : nil,
                         hidePrivateDetails: ui.hidePrivateDetails)
            }
        }
    }

    // MARK: Reference figures

    private var reference: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionCaption("참고 지표 · 이 Mac의 로컬 기록 기준 · " + ui.period.rawValue)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 10, alignment: .top)], spacing: 10) {
                usageCard
                modelsCard
                savingsAndTime
            }
        }
    }

    private var usageCard: some View {
        let total: Int64? = fresh ? (ui.period == .today ? usage.today : usage.weekTotal) : nil
        return card {
            HStack {
                Text("AI 사용량").font(.subheadline.weight(.semibold))
                Spacer()
                Text("한도 아님").font(.caption).foregroundStyle(.secondary)
            }
            if !collecting {
                note("AI 로컬 로그 집계가 꺼져 있어요. 로그에는 대화와 도구 출력이 포함될 수 있어요.")
                Button("집계 켜기") { settings.agentLogsEnabled = true }
            } else if !fresh {
                note(reading ? "기록을 읽고 있어요." : "최신 집계를 확인하고 있어요.")
            } else {
                Text(total.map { TodayDashboardData.tokens($0) + " 토큰" } ?? (reading ? "기록을 읽고 있어요" : "기록 없음"))
                    .font(.system(size: 22, weight: .bold)).monospacedDigit()
                    .help("Codex·Claude Code의 로컬 기록에 남은 토큰이에요. 전체 계정 사용량이나 남은 한도가 아니에요.")
                if ui.period == .today {
                    note(reading ? "집계 중 · 더 늘 수 있어요"
                         : TodayDashboardData.comparisonSentence(today: usage.today, yesterday: usage.yesterday))
                }
                UsageNoticeLines(notices: model.usageNotices(), size: DashboardFont.caption)
                TodayWeekChart(days: TodayDashboardData.week(model.concurrentUsage), reading: reading)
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

    private var modelsCard: some View {
        let preview = ModelUsagePreview(TodayDashboardData.models(model.concurrentUsage, period: ui.period))
        return card {
            Text("모델").font(.subheadline.weight(.semibold))
            if !fresh || preview.visible.isEmpty { note("확인 가능한 모델 기록이 없어요") }
            if fresh {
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
    }

    private var savingsAndTime: some View {
        let known = model.savingsDisplayAvailable && model.queryCount > 0
        let saved = ui.period == .today ? model.todaySaved : model.weekSaved
        return card {
            VStack(alignment: .leading, spacing: 3) {
                Text(ContextTerms.savedEstimate).font(.subheadline).foregroundStyle(.secondary)
                Text(known ? "약 " + TokenEstimator.korean(saved) : "—")
                    .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                note(model.savingsStatus ?? "AI의 요청 \(figures.calls)회에서만 생김 · 전체 파일을 읽었을 거라는 가정 · 청구액 아님")
            }
            .help("ContextOS가 선택한 컨텍스트와 전체 파일 크기를 비교한 추정치예요.")
            Divider().opacity(0.6).padding(.vertical, 4)
            TodayDevelopmentCard(model: workTime, weekSelected: ui.period == .week)
        }
    }

    // MARK: First run

    private var firstRun: some View {
        card {
            Text("세 단계면 기록이 쌓여요").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            step(1, "AI 도구 연결", detail: nil, done: model.connected) {
                Button("연결로 이동") { ui.windowPage = .connections }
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

/// One figure of the hints, calls and reuse row.
private struct FunnelTile: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let title: String
    let value: String
    var suffix: String? = nil
    let caption: String
    var warn = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.body).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value).font(.system(size: 28, weight: .bold)).monospacedDigit()
                    .foregroundStyle(warn ? Brand.caution : Color.primary)
                    .rollingFigure(value, reduced: reduced)
                if let suffix { Text(suffix).font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary) }
            }
            .lineLimit(1).minimumScaleFactor(0.6)
            Text(caption).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardCard(radius: 20, padding: 16)
        .accessibilityElement(children: .combine)
    }
}

/// One `read_optimized` delivery: what it was for, and whether it was complete.
struct DeliveryRow: View {
    let event: UsageEvent
    let hidden: Bool

    var body: some View {
        let date = Date(timeIntervalSince1970: event.timestamp)
        let when = date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
        let project = hidden ? "프로젝트 숨김" : (event.project as NSString).lastPathComponent
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(hidden || event.query.isEmpty ? "컨텍스트 전달" : event.query)
                    .font(.system(size: 13)).lineLimit(1)
                Text("\(project) · 파일 \(event.fileCount)개 · \(when)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(TokenEstimator.korean(event.fullTokens)) → \(TokenEstimator.korean(event.selectedTokens))")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                .help("전체 파일 추정 토큰 → 선택해 전달한 추정 토큰")
            if let pill = Self.pill(event.omitted) {
                Text(pill.text)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(pill.warn ? Brand.caution : Brand.positive)
                    .padding(.horizontal, 8).frame(height: 22)
                    .background((pill.warn ? Brand.caution : Brand.positiveDot).opacity(0.14), in: Capsule())
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Nil for deliveries recorded before completeness was kept.
    static func pill(_ omitted: Int?) -> (text: String, warn: Bool)? {
        ContextTerms.incompletePill(omitted)
    }
}

/// One project's index: a status dot, its state in words, and its build log.
private struct IndexRow: View {
    let status: ProjectIndexStatus
    let label: String?
    /// The build log stays reachable; the log window hides names and paths itself.
    let hidePrivateDetails: Bool

    var body: some View {
        let state = IndexRowText.of(status)
        HStack(spacing: 10) {
            Circle().fill(state.color).frame(width: 8, height: 8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(label ?? (status.root as NSString).lastPathComponent).font(.system(size: 13)).lineLimit(1)
                // A narrow card breaks the detail at its "·" instead of cutting it off.
                ViewThatFits(in: .horizontal) {
                    Text(state.detail).lineLimit(1)
                    Text(state.detail.replacingOccurrences(of: " · ", with: "\n"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption).foregroundStyle(state.warn ? Brand.caution : Color.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("빌드 로그") {
                BuildLogWindow.show(tab: .buildLog, hidePrivateDetails: hidePrivateDetails)
            }
            .buttonStyle(PanelPressStyle())
            .font(.system(size: 11.5, weight: .medium))
            .padding(.horizontal, 9).frame(height: 24)
            .background(Brand.soft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityElement(children: .combine)
    }
}

/// The words and color for an index row, decided without a view.
enum IndexRowText {
    static func of(_ status: ProjectIndexStatus, now: Date = Date())
        -> (detail: String, warn: Bool, color: Color) {
        if let recovered = status.recoveredAt {
            return ("손상 감지 후 다시 만듦 · " + LiveHeader.ago(recovered, now: now), false, Brand.codex)
        }
        switch status.state {
        case .ready(let files):
            let updated = status.updatedAt.map { " · " + LiveHeader.ago($0, now: now) + " 갱신" } ?? ""
            return ("파일 \(files.formatted())개" + updated, false, Brand.positiveDot)
        case .missing:
            return ("인덱스 없음 · AI가 처음 요청할 때 만들어요", false, Color.secondary.opacity(0.55))
        case .unreadable:
            return ("인덱스를 읽지 못했어요 · AI의 다음 요청 때 다시 확인해요", true, Brand.caution)
        }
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

/// 뭉치 and ContextOS's own status, with the period every figure follows.
struct TodayStatusBanner: View {
    @EnvironmentObject private var model: DashboardModel
    @ObservedObject private var settings = AppSettings.shared
    @Binding var period: DashboardPeriod
    @Environment(\.colorScheme) private var colorScheme
    @State private var hidden = false

    var body: some View {
        TimelineView(PanelClockSchedule(paused: hidden)) { context in
            let detail = TodayStatusBanner.detail(model, now: context.date)
            // The period switch sits at the end when the status fits on one
            // line beside it; otherwise it moves below and the status wraps in full.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    status(detail, wraps: false)
                    Spacer(minLength: 12)
                    periodPicker
                }
                VStack(alignment: .leading, spacing: 12) {
                    status(detail, wraps: true)
                    periodPicker.frame(maxWidth: .infinity, alignment: .trailing)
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

    private func status(_ detail: String, wraps: Bool) -> some View {
        HStack(spacing: 14) {
            MungchiFace(palette: MungchiPalette(hex: settings.mascotTint, dark: colorScheme == .dark),
                        gaze: model.health == .active ? 1 : 0)
                .frame(width: 34, height: 30)
                // A pale or white 뭉치 would vanish into the white card.
                .frame(width: 48, height: 44)
                .background(Brand.soft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Circle().fill(LiveHeader.healthColor(model.health))
                        .frame(width: 8, height: 8).accessibilityHidden(true)
                    Text(model.health.title).font(.system(size: 20, weight: .bold))
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                }
                Text(detail)
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .lineLimit(wraps ? nil : 1)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var periodPicker: some View {
        Picker("기간", selection: $period) {
            ForEach(DashboardPeriod.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 140)
    }

    /// "Claude Code · Codex 연결됨 · AI의 마지막 요청 3분 전 · 인덱스 최신 3/4"
    static func detail(_ model: DashboardModel, now: Date) -> String {
        var parts: [String] = []
        let connected = model.agents.filter { $0.connection.isConfigured }.map(\.name)
        // The reasons come from the same list the popover shows under "확인할 것".
        let reasons = ContextHealth.attentionReasons(configured: !connected.isEmpty, runtime: model.runtimeCheck,
                                                     agentsKnown: model.agentsKnown || !model.agents.isEmpty)
        if !connected.isEmpty { parts.append(connected.joined(separator: " · ") + " 연결됨") }
        parts += reasons
        parts.append(model.contextUse.lastCall.map { "AI의 마지막 요청 " + LiveHeader.ago($0, now: now) } ?? "AI의 요청 기록 없음")
        let statuses = model.indexStatuses
        if !statuses.isEmpty {
            let ready = statuses.filter { if case .ready = $0.state { return true } else { return false } }.count
            parts.append("인덱스 정상 \(ready)/\(statuses.count)")
        }
        return parts.joined(separator: " · ")
    }
}

private struct TodayDevelopmentCard: View {
    @ObservedObject var model: WorkTimeController
    let weekSelected: Bool

    var body: some View {
        let activity = model.snapshot.activity
        let time = activity.flatMap { $0.stale(at: Date()) ? nil : $0.estimatedNanoseconds }
        VStack(alignment: .leading, spacing: 3) {
            Text("코딩한 시간 · 오늘 · 추정").font(.subheadline).foregroundStyle(.secondary)
            Text(DashboardDuration.text(time)).font(.system(size: 18, weight: .semibold)).monospacedDigit()
                .foregroundStyle(time != nil ? Color.primary : Color.secondary)
            Text(model.foregroundEnabled
                 ? (weekSelected ? "코딩한 시간은 오늘 기록만 있어요" : model.developmentTimeStatus)
                 : "자동 기록이 꺼져 있어요")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !model.foregroundEnabled {
                Button("기록 켜기") { model.setForegroundEnabled(true) }.controlSize(.small)
            }
        }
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
            Text(TodayDashboardData.barTokens(day.total))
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
