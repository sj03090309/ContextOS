import Foundation

/// How well one agent's local usage records were understood, so a changed log
/// format shows up as a warning instead of a quiet zero.
///
/// Both usage readers fill it with the same rule (`UsageRecordRules`): a
/// *recognized* line is a usage record that was interpreted (counted or not,
/// e.g. a duplicate); a *failed* line looked like one but could not be read.
public struct UsageFormatHealth: Codable, Sendable, Equatable {
    /// Usage records interpreted.
    public var recognizedLines: Int
    /// Lines that looked like usage records but could not be interpreted.
    public var failedLines: Int
    /// Transcript bytes these counts cover.
    public var bytesRead: Int

    public init(recognizedLines: Int = 0, failedLines: Int = 0, bytesRead: Int = 0) {
        self.recognizedLines = recognizedLines
        self.failedLines = failedLines
        self.bytesRead = bytesRead
    }

    /// With nothing recognized, this much transcript is not a session that
    /// simply has not answered yet.
    public static let silentBytes = 256 * 1024
    /// Failures needed before a share of them means anything.
    public static let minimumFailures = 3
    /// Share of usage-like lines that failed above which the format is suspect.
    public static let failureShare = 0.2

    /// "The log format seems to have changed": the transcripts are there but
    /// no usage could be read from them, or many usage lines failed to parse.
    public var formatWarning: Bool {
        if recognizedLines == 0 { return failedLines > 0 || bytesRead >= Self.silentBytes }
        return failedLines >= Self.minimumFailures
            && Double(failedLines) >= Double(recognizedLines + failedLines) * Self.failureShare
    }

    public mutating func add(_ other: UsageFormatHealth) {
        recognizedLines = Self.sum(recognizedLines, other.recognizedLines)
        failedLines = Self.sum(failedLines, other.failedLines)
        bytesRead = Self.sum(bytesRead, other.bytesRead)
    }

    private static func sum(_ a: Int, _ b: Int) -> Int {
        let (value, overflow) = max(0, a).addingReportingOverflow(max(0, b))
        return overflow ? .max : value
    }

    private enum CodingKeys: String, CodingKey {
        case recognizedLines = "r", failedLines = "f", bytesRead = "b"
    }
}

/// One plan usage window as the agent last reported it.
public struct RateLimitWindow: Codable, Sendable, Equatable {
    /// "primary" or "secondary", as the agent names them.
    public var name: String
    /// Window length, e.g. 300 (five hours) or 10080 (a week).
    public var windowMinutes: Int?
    /// Share of the window already used, 0...100 (may exceed 100 when over).
    public var usedPercent: Double
    /// When the window resets. Without it the value cannot be judged current.
    public var resetsAt: Date?

    public init(name: String, windowMinutes: Int?, usedPercent: Double, resetsAt: Date?) {
        self.name = name; self.windowMinutes = windowMinutes
        self.usedPercent = usedPercent; self.resetsAt = resetsAt
    }
}

/// The most recent plan limits an agent wrote to its local log. Only Codex
/// records these (`token_count` events' `rate_limits`); Claude Code's local
/// transcripts carry no usage share, only a reset time once a limit is hit.
public struct AgentRateLimits: Codable, Sendable, Equatable {
    public var agent: String
    /// Timestamp of the event that reported these values.
    public var observedAt: Date
    public var windows: [RateLimitWindow]

    public init(agent: String, observedAt: Date, windows: [RateLimitWindow]) {
        self.agent = agent; self.observedAt = observedAt; self.windows = windows
    }

    /// Windows still worth showing at `now`: the window has not reset since it
    /// was observed, and the observation is not from the future. After a
    /// reset the real share is unknown (it restarted from zero and may have
    /// grown since), so an old value is never shown in its place.
    public func current(at now: Date) -> [RateLimitWindow] {
        guard observedAt <= now.addingTimeInterval(300) else { return [] }
        return windows.filter { window in
            guard let resetsAt = window.resetsAt else { return false }
            return resetsAt > now && resetsAt > observedAt
        }
    }
}
