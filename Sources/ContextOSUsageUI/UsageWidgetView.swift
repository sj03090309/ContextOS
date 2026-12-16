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
        if showsTime && size == .medium { return 6 }
        if showsTime && size == .large { return 8 }
        return size == .medium && presentationRanks.count >= 3 ? 4 : 12
    }
    private var old: Bool { snapshot.stale(at: now) }
    private var status: String {
        let value: String
        if old { value = "오래됨" }
        else if snapshot.providers.isEmpty { value = "연결 필요" }
        else if snapshot.providers.allSatisfy({ $0.state == .paused }) { value = "로그 집계 꺼짐" }
        else if snapshot.providers.allSatisfy({ $0.state == .unsupported }) { value = "지원 안 됨" }
        else if snapshot.providers.contains(where: { $0.state == .unavailable }) {
            value = snapshot.today == nil ? "연결 끊김" : "일부 수집 불가"
        } else if snapshot.providers.contains(where: { $0.state == .partial }) {
            value = snapshot.health == "기록 집계 중" ? "집계 중" : "일부 기록"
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
                title(showsTime ? selectedMetric.label : old ? "마지막 집계 토큰" : "오늘 토큰", branded: true)
                headline(snapshot.today, tokenPoints: 36, timePoints: 30)
            case .medium:
                title(showsTime ? selectedMetric.label : old ? "\(rankName) 토큰 · 이전 집계" : "오늘 \(rankName) 토큰", branded: true)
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
                    if presentationRanks.isEmpty { empty.transition(.identity) }
                    ForEach(Array(presentationRanks.prefix(3).enumerated()), id: \.element.id) { index, rank in
                        comparison(rank, index: index).transition(.identity)
                    }
                    .transition(.identity)
                }
            case .large:
                VStack(alignment: .leading, spacing: 4) {
                    title(showsTime ? selectedMetric.label : "7일 토큰", branded: true)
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
                    title(old ? "\(rankName) 토큰 · 이전 집계" : "오늘 \(rankName) 토큰").padding(.top, 3).transition(.identity)
                    if presentationRanks.isEmpty { empty.transition(.identity) }
                    ForEach(presentationRanks.prefix(3)) { rank in rankRow(rank, points: 14).transition(.identity) }
                        .transition(.identity)
                } else {
                    if snapshot.days.contains(where: { $0.tokens != nil }) { chart.padding(.top, 3).transition(.identity) }
                    title(old ? "\(rankName) 토큰 · 이전 집계" : "오늘 \(rankName)").padding(.top, 9).transition(.identity)
                    if presentationRanks.isEmpty { empty.transition(.identity) }
                    ForEach(presentationRanks.prefix(3)) { rank in rankRow(rank, points: 15).transition(.identity) }
                        .transition(.identity)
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
            .accessibilityLabel(showsTime ? selectedMetric.label : tokens.map { "\($0) 토큰" } ?? "확인 가능한 집계 없음")
            .accessibilityValue(showsTime ? selectedNanoseconds == nil ? "확인 가능한 관측 없음" : duration : "")
    }
    private var empty: some View {
        Text("확인 가능한 집계 없음").font(.system(size: 14)).foregroundStyle(muted)
            .contentTransition(.identity)
    }
    private func rankRow(_ rank: UsageRank, points: CGFloat) -> some View {
        HStack(spacing: 8) {
            Text(rank.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                .contentTransition(.identity)
            Spacer(minLength: 4)
            number(rank.tokens, points: points).fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(rank.name), \(rank.tokens) 토큰")
    }
    private func comparison(_ rank: UsageRank, index: Int) -> some View {
        let maximum = max(1, presentationRanks.map(\.tokens).max() ?? 1)
        return VStack(alignment: .leading, spacing: 4) {
            rankRow(rank, points: 16)
            GeometryReader { proxy in
                Capsule().fill(muted.opacity(0.12))
                Capsule().fill(index == 0 ? accent : muted.opacity(0.55))
                    .frame(width: proxy.size.width * Double(rank.tokens) / Double(maximum))
            }.frame(height: 4)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(rank.name), \(rank.tokens) 토큰")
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
    private var footerStampFormat: Date.FormatStyle {
        !showsTime && old ? .dateTime.month().day().hour().minute() : .dateTime.hour().minute()
    }
    private var footerAccessibilityLabel: String {
        if showsTime {
            return "\(selectedMetric.label). \(footerLabel). 표시 기준 \(footerStamp.formatted(date: .abbreviated, time: .shortened))."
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
