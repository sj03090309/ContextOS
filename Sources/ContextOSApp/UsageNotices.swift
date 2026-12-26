import SwiftUI
import ContextOSUsage

/// One extra line under a usage figure: a changed log format (caution) or
/// Codex's plan limits (plain). Nothing at all in the ordinary case.
struct UsageNotice: Equatable, Identifiable {
    var text: String
    var caution: Bool
    var id: String { text }
}

/// Wording for the lines under the usage figures, decided without a view so
/// it can be tested.
enum UsageNotices {
    /// Limits observed longer ago than this say how old they are.
    static let staleAfter: TimeInterval = 10 * 60

    /// The lines to show under a usage figure, caution first.
    static func lines(warningAgents: [String], rateLimits: AgentRateLimits?, now: Date = Date()) -> [UsageNotice] {
        [formatWarning(agents: warningAgents).map { UsageNotice(text: $0, caution: true) },
         rateLimitLine(rateLimits, now: now).map { UsageNotice(text: $0, caution: false) }]
            .compactMap { $0 }
    }

    /// "Codex 기록 형식이 바뀐 것 같아요 · 사용량이 실제보다 적게 보일 수 있어요",
    /// nil when every agent's records read normally.
    static func formatWarning(agents: [String]) -> String? {
        let names = Array(Set(agents)).sorted()
        guard !names.isEmpty else { return nil }
        return names.joined(separator: "·") + " 기록 형식이 바뀐 것 같아요 · 사용량이 실제보다 적게 보일 수 있어요"
    }

    /// "Codex 한도 · 5시간 42% · 2시간 10분 뒤 초기화", only from windows
    /// `current(at:)` still vouches for; nil when none is left.
    static func rateLimitLine(_ limits: AgentRateLimits?, now: Date = Date()) -> String? {
        guard let limits else { return nil }
        let windows = limits.current(at: now)
            .sorted { ($0.windowMinutes ?? .max, $0.name) < ($1.windowMinutes ?? .max, $1.name) }
        guard !windows.isEmpty else { return nil }
        let parts: [String] = windows.map { window in
            let share = percent(window.usedPercent)
            let label = window.windowMinutes.map { windowLength(minutes: $0) + " " + share } ?? share
            let reset = window.resetsAt.map { resetText(in: $0.timeIntervalSince(now)) } ?? ""
            // One window reads as a sentence; several keep each reset beside its share.
            return windows.count == 1 ? label + " · " + reset : label + "(" + reset + ")"
        }
        var line = limits.agent + " 한도 · " + parts.joined(separator: " · ")
        let age = now.timeIntervalSince(limits.observedAt)
        if age >= staleAfter { line += " (" + ago(age) + " 기준)" }
        return line
    }

    /// 300 → "5시간", 10080 → "7일", 90 → "90분".
    static func windowLength(minutes: Int) -> String {
        guard minutes > 0 else { return "\(minutes)분" }
        if minutes % 1_440 == 0 { return "\(minutes / 1_440)일" }
        if minutes % 60 == 0 { return "\(minutes / 60)시간" }
        return "\(minutes)분"
    }

    /// "2시간 10분 뒤 초기화", "3일 뒤 초기화", "곧 초기화".
    static func resetText(in interval: TimeInterval) -> String {
        // A year at most: past that the figure is damaged, and `Int` traps.
        guard interval.isFinite else { return "곧 초기화" }
        let minutes = Int((min(interval, 366 * 86_400) / 60).rounded(.up))
        guard minutes > 1 else { return "곧 초기화" }
        return duration(minutes: minutes) + " 뒤 초기화"
    }

    static func percent(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        return "\(Int(max(0, value).rounded()))%"
    }

    private static func ago(_ age: TimeInterval) -> String {
        duration(minutes: max(1, Int(min(age, 366 * 86_400) / 60))) + " 전"
    }

    /// Two units at most: "2시간 10분", "3일 4시간", "45분".
    private static func duration(minutes: Int) -> String {
        let days = minutes / 1_440, hours = minutes % 1_440 / 60, mins = minutes % 60
        if days > 0 { return hours > 0 ? "\(days)일 \(hours)시간" : "\(days)일" }
        if hours > 0 { return mins > 0 ? "\(hours)시간 \(mins)분" : "\(hours)시간" }
        return "\(mins)분"
    }
}

/// The notice lines themselves; draws nothing when there are none.
struct UsageNoticeLines: View {
    let notices: [UsageNotice]
    var size: CGFloat = DashboardFont.footnote

    var body: some View {
        if !notices.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(notices) { notice in
                    Label {
                        Text(notice.text).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: notice.caution ? "exclamationmark.triangle" : "speedometer")
                    }
                    .font(.system(size: size))
                    .foregroundStyle(notice.caution ? Brand.caution : Color.secondary)
                    .help(notice.caution
                          ? "이 Mac의 기록에서 사용량 줄을 읽지 못한 비율이 높아요. 도구가 업데이트되며 기록 형식이 바뀌었을 수 있어요."
                          : "Codex가 마지막으로 기록한 요금제 사용 비율이에요. 초기화 시각이 지나면 표시하지 않아요.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
