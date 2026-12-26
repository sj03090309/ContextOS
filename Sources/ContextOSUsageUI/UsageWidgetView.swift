import SwiftUI
#if canImport(ContextOSUsage)
import ContextOSUsage
#endif

/// Token counts in Korean 만/억 units, the way the app shows them. This file is
/// also compiled into the widget extension, which cannot import the app's
/// modules, so the rule lives here; a test keeps `korean` identical to the
/// app's `TokenEstimator.korean`.
public enum KoreanTokenText {
    /// "8,500", "3.4만", "3917.2만", "1.2억" — one decimal, dropped when it is zero.
    public static func korean(_ tokens: Int64) -> String {
        func unit(_ v: Double, _ suffix: String) -> String {
            let r = (v * 10).rounded() / 10
            let s = r.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "%.0f", r) : String(format: "%.1f", r)
            return s + suffix
        }
        let n = Double(tokens)
        if n >= 100_000_000 { return unit(n / 100_000_000, "억") }
        if n >= 10_000 { return unit(n / 10_000, "만") }
        return tokens.formatted(.number.grouping(.automatic))
    }

    /// For narrow places (chart bars, widget figures, table cells): at most
    /// four digits before the unit, so "3917.2만" becomes "3917만" and
    /// "123.4억" becomes "123억". nil is "—" (no record), never 0.
    public static func short(_ tokens: Int64?) -> String {
        guard let tokens else { return "—" }
        if tokens >= 10_000_000 && tokens < 100_000_000 {
            let man = (tokens + 5_000) / 10_000
            return man >= 10_000 ? "1억" : "\(man)만"
        }
        if tokens >= 10_000_000_000 {
            let eok = tokens / 100_000_000 + (tokens % 100_000_000 >= 50_000_000 ? 1 : 0)
            return "\(eok)억"
        }
        return korean(tokens)
    }
}

/// Today against the whole of yesterday, in one widget line. The snapshot
/// carries daily totals only, so this is never a same-hour comparison; the
/// wording says "전체" as the app's sentence does, and a test keeps the two
/// rules (thresholds and direction) the same.
public struct WidgetDayComparison: Equatable, Sendable {
    public let text: String
    public let spoken: String
    /// nil when there is nothing honest to show: no record for either day, or
    /// a yesterday of zero.
    public init?(today: Int64?, yesterday: Int64?) {
        guard let today, let yesterday, yesterday > 0 else { return nil }
        let percent = (Double(today) / Double(yesterday) - 1) * 100
        if percent > 999 {
            text = "▲ 어제 전체보다 훨씬 많음"; spoken = "어제 전체보다 훨씬 많아요"
            return
        }
        let rounded = Int(percent.rounded())
        if rounded == 0 {
            text = "어제 전체와 비슷"; spoken = "어제 전체와 비슷해요"
        } else {
            // The sign keeps "보다 105%" from reading as "105% of yesterday".
            text = "\(rounded > 0 ? "▲" : "▼") 어제 전체보다 \(rounded > 0 ? "+" : "−")\(abs(rounded))%"
            spoken = "어제 전체보다 \(abs(rounded))% \(rounded > 0 ? "많아요" : "적어요")"
        }
    }
    /// "Claude Code · claude-x" is too long for half a widget; the model id
    /// alone still tells the provider. A label without a model part is kept whole.
    public static func modelOnly(_ label: String) -> String {
        guard let separator = label.range(of: " · ", options: .backwards) else { return label }
        let model = String(label[separator.upperBound...])
        return model.isEmpty || model == "모델 미상" ? label : model
    }
    /// Project labels are "basename · short id". The id only matters when two
    /// of the shown projects share a basename; otherwise the name gets the room.
    public static func projectNames(_ labels: [String]) -> [String] {
        let bases = labels.map { label -> String in
            guard let separator = label.range(of: " · ", options: .backwards) else { return label }
            let base = String(label[..<separator.lowerBound])
            return base.isEmpty ? label : base
        }
        return zip(labels, bases).map { label, base in bases.filter { $0 == base }.count > 1 ? label : base }
    }
}

public struct UsageWidgetBackground: View {
    @Environment(\.colorScheme) private var scheme
    public init() {}
    public var body: some View { scheme == .dark ? Color(white: 0.11) : Color.white }
}

/// Shared by WidgetKit and synthetic review. Figures use the app's 만/억 units.
public struct UsageWidgetView: View {
    public enum Size: String, CaseIterable { case small, medium, large }
    @Environment(\.colorScheme) private var scheme
    public let snapshot: WidgetUsageSnapshot
    public let size: Size
    public let now: Date
    public init(snapshot: WidgetUsageSnapshot, size: Size, now: Date = Date()) {
        self.snapshot = snapshot; self.size = size; self.now = now
    }
    private var ink: Color { scheme == .dark ? Color(white: 0.96) : Color(white: 0.11) }
    private var muted: Color { scheme == .dark ? Color(white: 0.69) : Color(white: 0.40) }
    private var accent: Color {
        scheme == .dark ? Color(red: 0.57, green: 0.72, blue: 1)
                        : Color(red: 0.14, green: 0.36, blue: 0.78)
    }
    private var presentationRanks: [UsageRank] { snapshot.models.isEmpty ? snapshot.agents : snapshot.models }
    private var rankName: String { snapshot.models.isEmpty ? "AI" : "모델" }
    // Keep the stored key for compatibility; the display choice applies to
    // every widget family, including widgets that were already on the desktop.
    private var selectedMetric: SmallWidgetMetric { snapshot.smallMetric ?? .tokens }
    private var showsTime: Bool { selectedMetric != .tokens }
    private var contentSpacing: CGFloat {
        if size == .medium { return 6 }
        return showsTime && size == .large ? 8 : 12
    }
    /// Nothing to compare once the snapshot is old: its "today" may be another
    /// day. Nor while the day is still being read: the app hides it then too,
    /// a total that is not all there yet reads as a quiet day.
    private var dayComparison: WidgetDayComparison? {
        old || reading ? nil
            : WidgetDayComparison(today: snapshot.today, yesterday: snapshot.yesterday)
    }
    private var reading: Bool { snapshot.providers.contains { $0.isCollecting == true } }
    /// Never connected, or collection turned off: there are no figures that
    /// could be old, however long ago that was saved.
    private var paused: Bool { !snapshot.providers.isEmpty && snapshot.providers.allSatisfy { $0.state == .paused } }
    private var old: Bool { !snapshot.providers.isEmpty && !paused && snapshot.stale(at: now) }
    private var status: String {
        let value: String
        if old { value = "오래됨" }
        else if snapshot.providers.isEmpty { value = "연결 필요" }
        else if paused { value = "로그 집계 꺼짐" }
        else if snapshot.providers.allSatisfy({ $0.state == .unsupported }) { value = "지원 안 됨" }
        else if snapshot.providers.contains(where: { $0.state == .unavailable }) {
            value = snapshot.today == nil ? "연결 끊김" : "일부 수집 불가"
        } else if snapshot.providers.contains(where: { $0.state == .partial }) {
            value = reading ? "집계 중" : "일부 기록"
        }
        else { value = snapshot.today == nil ? "기록 없음" : "정상" }
        return snapshot.isSample ? (value == "정상" ? "샘플 · 실제값 아님" : "샘플 · " + value) : value
    }
    /// The app's 만/억 figures, shortened to fit a widget line.
    private func tokenText(_ value: Int64?) -> String { KoreanTokenText.short(value) }
    public var body: some View {
        VStack(alignment: .leading, spacing: contentSpacing) {
            switch size {
            case .small:
                title(showsTime ? metricTitle : old ? "마지막 집계 토큰" : "오늘 토큰", branded: true)
                VStack(alignment: .leading, spacing: 2) {
                    headline(snapshot.today, tokenPoints: 36, timePoints: 30)
                    if !showsTime, let dayComparison { comparisonLine(dayComparison).transition(.identity) }
                }
            case .medium:
                title(showsTime ? metricTitle : old ? "마지막 집계 토큰" : "오늘 토큰", branded: true)
                if showsTime {
                    headline(snapshot.today, tokenPoints: 38, timePoints: 38)
                    HStack(alignment: .firstTextBaseline) {
                        Text(old ? "마지막 집계 토큰" : "오늘 관측 토큰")
                            .font(.system(size: 11)).foregroundStyle(muted)
                            .contentTransition(.identity)
                        Spacer(minLength: 8)
                        number(snapshot.today, points: 16)
                    }
                    .transition(.identity)
                } else {
                    // One focus (today) with the week's shape beside it; the
                    // model ranks live in the large widget.
                    HStack(alignment: .bottom, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            headline(snapshot.today, tokenPoints: 34, timePoints: 34)
                            if let dayComparison { comparisonLine(dayComparison).transition(.identity) }
                        }
                        Spacer(minLength: 8)
                        if snapshot.days.contains(where: { $0.tokens != nil }) { miniChart.transition(.identity) }
                    }
                    .transition(.identity)
                    if let top = presentationRanks.first { topRank(top).transition(.identity) }
                    else { empty.transition(.identity) }
                }
            case .large:
                VStack(alignment: .leading, spacing: 4) {
                    title(showsTime ? metricTitle : "7일 토큰", branded: true)
                    headline(snapshot.weekTotal, tokenPoints: 38, timePoints: 38)
                }
                if showsTime {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            title(old ? "7일 토큰 · 이전 집계" : "7일 관측 토큰")
                            number(snapshot.weekTotal, points: 16).fixedSize()
                        }
                        if snapshot.days.contains(where: { $0.tokens != nil }) { chart.transition(.identity) }
                    }
                    .transition(.identity)
                    breakdown(today: "오늘 \(rankName) 토큰", top: 3, points: 14)
                } else {
                    if snapshot.days.contains(where: { $0.tokens != nil }) { chart.padding(.top, 3).transition(.identity) }
                    breakdown(today: "오늘 \(rankName)", top: 9, points: 15)
                }
            }
            Spacer(minLength: 0)
            footer
        }
        .foregroundStyle(ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Keep headline slots stable and opt their Text out of WidgetKit's
        // default content transition when the display preference changes.
        .transition(.identity)
        .animation(nil, value: selectedMetric)
        .animation(nil, value: snapshot.showMascot != false)
        .privacySensitive().accessibilityElement(children: .contain)
    }
    private func title(_ text: String, branded: Bool = false) -> some View {
        Text((branded && snapshot.isSample ? "테스트 · " : "") + text).font(.system(size: 12, weight: .medium)).foregroundStyle(muted)
            .contentTransition(.identity)
            .lineLimit(1).minimumScaleFactor(0.9)
            .padding(.trailing, branded && snapshot.showMascot != false ? 24 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .trailing) {
                if branded && snapshot.showMascot != false {
                    MungchiWidgetMark().fill(ink.opacity(0.8), style: FillStyle(eoFill: true))
                        .frame(width: 20, height: 20).accessibilityHidden(true)
                        .transition(.identity)
                }
            }
    }
    private func number(_ value: Int64?, points: CGFloat) -> some View {
        Text(tokenText(value)).font(.system(size: points, weight: .semibold))
            .contentTransition(.identity)
            .tracking(-0.8).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
            .accessibilityLabel(value.map { "\($0) 토큰" } ?? "확인 가능한 집계 없음")
    }
    private var selectedNanoseconds: UInt64? {
        switch selectedMetric {
        case .activity: snapshot.timing?.activity?.estimatedNanoseconds
        case .workTimer: snapshot.timing?.manualNanoseconds
        case .editorForeground: snapshot.timing?.foregroundNanoseconds
        case .tokens: nil
        }
    }
    private func headline(_ tokens: Int64?, tokenPoints: CGFloat, timePoints: CGFloat) -> some View {
        let duration = WidgetTimeSnapshot.duration(selectedNanoseconds)
        return Text(showsTime ? duration : tokenText(tokens))
            .font(.system(size: showsTime ? timePoints : tokenPoints, weight: .semibold))
            .tracking(showsTime ? 0 : -0.8).monospacedDigit()
            .lineLimit(1).minimumScaleFactor(showsTime ? 0.7 : 0.65)
            .contentTransition(.identity)
            .transition(.identity)
            .accessibilityLabel(showsTime ? metricTitle : tokens.map { "\($0) 토큰" } ?? "확인 가능한 집계 없음")
            .accessibilityValue(showsTime ? selectedNanoseconds == nil ? "확인 가능한 관측 없음" : duration : "")
    }
    private var empty: some View {
        Text("확인 가능한 집계 없음").font(.system(size: 14)).foregroundStyle(muted)
            .contentTransition(.identity)
    }
    /// `shown` is a shorter label for a narrow column; VoiceOver still reads the full name.
    private func rankRow(_ rank: UsageRank, points: CGFloat, shown: String? = nil) -> some View {
        HStack(spacing: 8) {
            Text(shown ?? rank.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                .contentTransition(.identity)
            Spacer(minLength: 4)
            number(rank.tokens, points: points).fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(rank.name), \(rank.tokens) 토큰")
    }
    private func comparisonLine(_ comparison: WidgetDayComparison) -> some View {
        Text(comparison.text).font(.system(size: 11)).foregroundStyle(muted)
            .lineLimit(1).minimumScaleFactor(0.8)
            .contentTransition(.identity)
            .accessibilityLabel(comparison.spoken)
    }
    /// The medium widget's one rank: today's most used model (or AI).
    private func topRank(_ rank: UsageRank) -> some View {
        HStack(spacing: 8) {
            Text("1위").font(.system(size: 11)).foregroundStyle(muted).contentTransition(.identity)
            rankRow(rank, points: 14)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(old ? "마지막 집계에서" : "오늘") 가장 많이 쓴 \(rankName) \(rank.name), \(rank.tokens) 토큰")
    }
    /// Seven unlabelled bars: the shape of the week beside today's figure.
    private var miniChart: some View {
        let maximum = max(1, snapshot.days.compactMap(\.tokens).max() ?? 1)
        return HStack(alignment: .bottom, spacing: 5) {
            ForEach(snapshot.days) { day in
                if let tokens = day.tokens {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(day.id == snapshot.days.last?.id ? accent : muted.opacity(0.25))
                        .frame(width: 10, height: max(tokens > 0 ? 2 : 1, 44 * Double(tokens) / Double(maximum)))
                } else {
                    // No record that day: a dot, never a zero-height bar.
                    Circle().fill(muted.opacity(0.4)).frame(width: 3, height: 3).frame(width: 10)
                }
            }
        }
        .frame(height: 44, alignment: .bottom)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("최근 7일 토큰")
        .accessibilityValue(snapshot.weekTotal.map { "\($0) 토큰" } ?? "기록 없음")
    }
    /// The large widget's ranks. With project ranks, today's models sit beside
    /// the week's projects; without them the models keep the full width.
    @ViewBuilder private func breakdown(today heading: String, top: CGFloat, points: CGFloat) -> some View {
        if snapshot.projects.isEmpty {
            title(old ? "\(rankName) 토큰 · 이전 집계" : heading).padding(.top, top).transition(.identity)
            if presentationRanks.isEmpty { empty.transition(.identity) }
            ForEach(presentationRanks.prefix(3)) { rank in rankRow(rank, points: points).transition(.identity) }
                .transition(.identity)
        } else {
            HStack(alignment: .top, spacing: 16) {
                rankColumn(old ? "\(rankName) · 이전 집계" : "오늘 \(rankName)", presentationRanks, points: points - 2,
                           shown: snapshot.models.isEmpty ? nil : presentationRanks.map { WidgetDayComparison.modelOnly($0.name) })
                // Project totals cover the same seven days as the bars above.
                rankColumn(old ? "프로젝트 · 이전 집계" : "7일 프로젝트", snapshot.projects, points: points - 2,
                           shown: WidgetDayComparison.projectNames(snapshot.projects.map(\.name)))
            }
            .padding(.top, top).transition(.identity)
        }
    }
    /// `shown` holds one shorter label per rank, in order; nil shows the full names.
    private func rankColumn(_ heading: String, _ ranks: [UsageRank], points: CGFloat, shown: [String]?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            title(heading)
            if ranks.isEmpty { Text("—").font(.system(size: 12)).foregroundStyle(muted).contentTransition(.identity) }
            ForEach(Array(ranks.prefix(3).enumerated()), id: \.element.id) { index, rank in
                rankRow(rank, points: points, shown: shown.flatMap { $0.indices.contains(index) ? $0[index] : nil })
                    .transition(.identity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
    private var chart: some View {
        let maximum = max(1, snapshot.days.compactMap(\.tokens).max() ?? 1)
        return HStack(alignment: .bottom, spacing: 14) {
            ForEach(snapshot.days) { day in
                VStack(spacing: 7) {
                    ZStack(alignment: .bottom) {
                        Color.clear
                        if let tokens = day.tokens {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(day.id == snapshot.days.last?.id ? accent : muted.opacity(0.25))
                                .frame(height: max(tokens > 0 ? 2 : 1, 62 * Double(tokens) / Double(maximum)))
                        } else { Text("·").font(.system(size: 12)).foregroundStyle(muted).contentTransition(.identity).transition(.identity) }
                    }.frame(height: 62)
                    Text(day.date, format: Date.FormatStyle(date: .omitted, time: .omitted,
                        timeZone: TimeZone(identifier: snapshot.timeZoneID) ?? .gmt).day())
                        .font(.system(size: 10)).foregroundStyle(muted)
                        .contentTransition(.identity)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(day.date.formatted(date: .abbreviated, time: .omitted)): \(day.tokens.map { "\($0) 토큰" } ?? "기록 없음")")
            }
        }
    }
    private var footerLabel: String {
        guard showsTime else { return status }
        let timing = snapshot.timing
        if selectedMetric == .activity {
            let activity = timing?.activity
            let label = activity.map { $0.stale(at: now) ? "이전 집계 · 추정" : $0.label } ?? "확장 연결 필요"
            return (timing?.isSample == true ? "합성 · " : "") + label
        }
        let state = selectedMetric == .workTimer ? timing?.manualState : timing?.foregroundState
        let label = timing?.stale(at: now) == true ? "오래됨" : state == .running ? "최근 관측" : state?.label ?? "관측 안 됨"
        return (timing?.isSample == true ? "합성 · " : "") + label
    }
    private var footerStamp: Date {
        if selectedMetric == .activity { return snapshot.timing?.activity?.generatedAt ?? snapshot.generatedAt }
        return showsTime ? snapshot.timing?.generatedAt ?? snapshot.generatedAt : snapshot.generatedAt
    }
    /// The saved figure is from another day than the one the widget shows.
    private var stampIsAnotherDay: Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: snapshot.timeZoneID) ?? .current
        return !calendar.isDate(footerStamp, inSameDayAs: now)
    }
    /// "오늘 활동" only for today's; `label` alone would call any day today.
    private var metricTitle: String {
        selectedMetric == .activity && snapshot.timing?.activity != nil && stampIsAnotherDay ? "마지막 활동 · 추정" : selectedMetric.label
    }
    private var footerStampFormat: Date.FormatStyle {
        !showsTime && old || stampIsAnotherDay ? .dateTime.month().day().hour().minute() : .dateTime.hour().minute()
    }
    private var footerAccessibilityLabel: String {
        if showsTime {
            return "\(metricTitle). \(footerLabel). 표시 기준 \(footerStamp.formatted(date: .abbreviated, time: .shortened))."
        }
        return "\(status). 마지막 집계 \(snapshot.generatedAt.formatted(date: .abbreviated, time: .shortened))."
    }
    private var footer: some View {
        // Widget size is fixed by its family. Metric changes update these same
        // two Text slots instead of replacing an AnyView with a different stack.
        Group {
            if size == .small {
                VStack(alignment: .leading, spacing: 3) {
                    Text(footerLabel).lineLimit(1).minimumScaleFactor(0.8)
                        .contentTransition(.identity)
                    Text(footerStamp, format: footerStampFormat).lineLimit(1).minimumScaleFactor(0.8)
                        .contentTransition(.identity)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(footerLabel).lineLimit(1).minimumScaleFactor(0.8)
                        .contentTransition(.identity)
                    Spacer(minLength: 2)
                    Text(footerStamp, format: footerStampFormat).lineLimit(1).minimumScaleFactor(0.8)
                        .contentTransition(.identity)
                }
            }
        }
        .font(.system(size: 10)).foregroundStyle(muted)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(footerAccessibilityLabel)
    }
}

/// Exact resting silhouette/eye geometry from the app's BlobShape in
/// ContextOSApp.swift. A static brand mark, never an inferred activity state.
private struct MungchiWidgetMark: Shape {
    func path(in rect: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x / 48 * rect.width, y: rect.minY + y / 48 * rect.height)
        }
        var p = Path()
        p.move(to: pt(24, 6))
        p.addCurve(to: pt(40, 26), control1: pt(34, 6), control2: pt(40, 14))
        p.addCurve(to: pt(24, 42), control1: pt(40, 38), control2: pt(33, 42))
        p.addCurve(to: pt(8, 26), control1: pt(15, 42), control2: pt(8, 38))
        p.addCurve(to: pt(24, 6), control1: pt(8, 14), control2: pt(14, 6))
        p.closeSubpath()
        let er: CGFloat = 3.1
        for x: CGFloat in [18, 30] {
            p.addEllipse(in: CGRect(origin: pt(x - er, 24 - er),
                size: CGSize(width: er / 24 * rect.width, height: er / 24 * rect.height)))
        }
        return p
    }
}
