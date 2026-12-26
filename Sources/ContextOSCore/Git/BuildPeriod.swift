import Foundation

/// How far back the build log looks.
///
/// Lives in Core rather than the view so the range arithmetic — which decides
/// what the user sees — is testable; the app target is an executable and gets no
/// test coverage of its own.
public enum BuildPeriod: String, CaseIterable, Sendable {
    case week
    case month
    case quarter

    /// Days included, counting today. Ordered narrowest → widest, which
    /// `covering(day:)` relies on.
    public var days: Int {
        switch self {
        case .week: return 7
        case .month: return 30
        case .quarter: return 90
        }
    }

    public var label: String {
        switch self {
        // A rolling span, not the calendar week or month.
        case .week: return "7일"
        case .month: return "30일"
        case .quarter: return "90일"
        }
    }

    /// Epoch seconds this period starts at, snapped to local midnight so a day
    /// is either wholly in or wholly out.
    public func since(now: Double = Date().timeIntervalSince1970) -> Double {
        since(now: now, timeZone: .current)
    }

    /// Counts calendar days: one is 23 or 25 hours long when clocks change.
    func since(now: Double, timeZone: TimeZone) -> Double {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: Date(timeIntervalSince1970: now))
        let first = calendar.date(byAdding: .day, value: 1 - days, to: today) ?? today
        return calendar.startOfDay(for: first).timeIntervalSince1970
    }

    /// The narrowest period that reaches back far enough to include `day`, or
    /// nil if the day is older than any period offered.
    ///
    /// Used when a day is picked on the calendar: the calendar always shows a
    /// whole month while the timeline shows the selected period, so a tapped day
    /// is routinely outside the loaded range. Widening beats showing nothing.
    public static func covering(day: String, now: Double = Date().timeIntervalSince1970) -> BuildPeriod? {
        let start = BuildLogReader.dayStart(day)
        return allCases.first { start >= $0.since(now: now) }
    }
}
