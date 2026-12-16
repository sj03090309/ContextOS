import Foundation

public enum CollectionState: String, Codable, Sendable {
    case ready, noRecords, unavailable, partial, unsupported, paused
    public var label: String {
        switch self {
        case .ready: "수집됨"
        case .noRecords: "기록 없음"
        case .unavailable: "연결 끊김 · 수집 불가"
        case .partial: "일부 기록만 수집"
        case .unsupported: "수집 미지원"
        case .paused: "로그 집계 꺼짐"
        }
    }
}

public enum WorkState: String, Codable, Sendable {
    case working, waiting, idle, interrupted, unknown
    public var label: String {
        switch self {
        case .working: "작업 중"
        case .waiting: "응답 대기"
        case .idle: "유휴 · 턴 종료"
        case .interrupted: "작업 중단"
        case .unknown: "상태 확인 불가"
        }
    }
}

public struct UsageRank: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    public var tokens: Int64
    public var id: String { name }
    public init(_ name: String, _ tokens: Int64) { self.name = name; self.tokens = tokens }
}

public struct UsageDay: Codable, Sendable, Equatable, Identifiable {
    public var date: Date
    /// nil means no accounting event for this day, never a fabricated zero.
    public var tokens: Int64?
    public var id: Date { date }
    public init(date: Date, tokens: Int64?) { self.date = date; self.tokens = tokens }
}

public struct UsageProvider: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    public var state: CollectionState
    public var latestEvent: Date?
    /// Optional additions keep older shared snapshots readable.
    public var isCollecting: Bool?
    public var issues: [CollectionIssue]?
    public var hasCollectionFailure: Bool {
        state == .unavailable || (state == .partial && (
            issues?.contains(where: \.isFailure) == true
                || (isCollecting != true && issues?.isEmpty != false)))
    }
    public var id: String { name }
    public init(name: String, state: CollectionState, latestEvent: Date? = nil,
                isCollecting: Bool? = nil, issues: [CollectionIssue]? = nil) {
        self.name = name; self.state = state; self.latestEvent = latestEvent
        self.isCollecting = isCollecting; self.issues = issues
    }
    public var statusLabel: String {
        let details = (issues ?? []).map(\.label)
        let status = isCollecting == true ? "기록 집계 중" : state.label
        return details.isEmpty ? status : status + " · " + details.joined(separator: " · ")
    }
}

public enum CollectionIssue: String, Codable, Sendable, CaseIterable {
    case fileLimit, scanLimit, unreadable, invalidRecord, oversizedRecord, recordLimit, inheritedHistory, ambiguousCounters
    // Both released version-1 vocabularies remain decodable. Do not rename
    // raw values: existing app-group snapshots may contain either set.
    case entryLimit, eventLimit, readBudget, malformedRecord, excludedSubagent, unreportedUsage, unsupportedAccounting
    public var label: String {
        switch self {
        case .fileLimit: "최근 기록 파일 한도 초과"
        case .scanLimit: "기록 탐색 한도 초과"
        case .unreadable: "기록 접근 불가"
        case .invalidRecord: "사용량 기록 형식 확인 필요"
        case .oversizedRecord: "큰 사용량 기록 누락"
        case .recordLimit: "사용량 이벤트 한도 초과"
        case .inheritedHistory: "구형 상속 기록 제외"
        case .ambiguousCounters: "누적 사용량 순서 확인 필요"
        case .entryLimit: "탐색 항목 상한 · 일부 경로 제외"
        case .eventLimit: "집계 이벤트 상한 · 일부 기록 제외"
        case .readBudget: "로컬 기록 읽는 중 · 다음 갱신에서 계속"
        case .malformedRecord: "해석할 수 없는 기록 있음"
        case .excludedSubagent: "중복 방지를 위해 분기·하위 작업 제외"
        case .unreportedUsage: "실제 토큰 미제공 기록 제외"
        case .unsupportedAccounting: "미지원 사용량 형식 제외"
        }
    }
    public var isFailure: Bool {
        switch self {
        case .unreadable, .invalidRecord, .malformedRecord, .ambiguousCounters: true
        default: false
        }
    }
}

/// The complete shared-container contract. No session IDs, paths, prompts,
/// message bodies, tool arguments, credentials, or provider configuration.
public struct WidgetUsageSnapshot: Codable, Sendable, Equatable {
    public var version = 1
    public var generatedAt: Date
    public var timeZoneID: String
    public var days: [UsageDay]
    public var models: [UsageRank]
    public var agents: [UsageRank]
    public var projects: [UsageRank]
    public var providers: [UsageProvider]
    public var isSample: Bool
    public var timing: WidgetTimeSnapshot?
    public var smallMetric: SmallWidgetMetric?
    public var showMascot: Bool?

    public init(generatedAt: Date = Date(), timeZoneID: String = TimeZone.current.identifier,
                days: [UsageDay] = [], models: [UsageRank] = [], agents: [UsageRank] = [],
                projects: [UsageRank] = [], providers: [UsageProvider] = [],
                isSample: Bool = false) {
        self.generatedAt = generatedAt; self.timeZoneID = timeZoneID; self.days = days
        self.models = models; self.agents = agents; self.projects = projects; self.providers = providers
        self.isSample = isSample
    }
    public var today: Int64? { days.last?.tokens }
    public var yesterday: Int64? { days.dropLast().last?.tokens }
    public var weekTotal: Int64? {
        let values = days.compactMap(\.tokens)
        return values.isEmpty ? nil : values.reduce(0, UsageNumbers.add)
    }
    public var comparison: String {
        guard let today, let yesterday else { return "전일 비교 기록 없음" }
        guard yesterday > 0 else { return today == 0 ? "전일과 동일" : "전일 0 · 오늘 기록 있음" }
        let pct = (Double(today) / Double(yesterday) - 1) * 100
        if pct > 999 { return "전일 전체 대비 +999% 초과" }
        return String(format: "전일 전체 대비 %+.0f%%", pct)
    }
    public func stale(at date: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneID) ?? .gmt
        return date.timeIntervalSince(generatedAt) > 30 * 60
            || generatedAt > date.addingTimeInterval(300)
            || !calendar.isDate(generatedAt, inSameDayAs: date)
            || timeZoneID != TimeZone.current.identifier
    }
    public var health: String {
        if isSample { return "미리보기 · 예시 데이터" }
        let supported = providers.filter { $0.state != .unsupported }
        if supported.isEmpty { return "앱 연결 필요" }
        if supported.allSatisfy({ $0.state == .paused }) { return "로그 집계 꺼짐" }
        if supported.contains(where: { $0.hasCollectionFailure && ($0.state != .partial || $0.issues?.isEmpty == false) }) {
            return "일부 수집 불가"
        }
        // Older snapshots without reason metadata still carry their original
        // warning. They must not be presented as a healthy bounded exclusion.
        if supported.contains(where: \.hasCollectionFailure) { return "일부 기록만 수집" }
        let limited = supported.filter { $0.state == .partial || $0.issues?.isEmpty == false }
        if !limited.isEmpty {
            return limited.allSatisfy {
                ($0.isCollecting == true || $0.issues?.contains(.readBudget) == true)
                    && ($0.issues ?? []).allSatisfy { $0 == .readBudget }
            } ? "기록 집계 중" : "집계 범위 제한"
        }
        return supported.contains(where: { $0.state == .ready }) ? "로컬 기록 집계" : "기록 없음"
    }
}

public struct ObservedSession: Sendable, Equatable, Identifiable {
    public enum Origin: String, Sendable {
        case cli, desktop, editor, sdk, subagent, unknown
        public var label: String {
            switch self {
            case .cli: "CLI"
            case .desktop: "Codex 앱"
            case .editor: "에디터 연결"
            case .sdk: "SDK / exec"
            case .subagent: "하위 작업"
            case .unknown: "실행 원천 미상"
            }
        }
    }
    public var id: String
    public var agent: String
    public var project: String
    public var model: String
    public var state: WorkState
    public var lastEvent: Date?
    public var todayTokens: Int64?
    public var totalTokens: Int64?
    public var origin: Origin
    public init(id: String, agent: String, project: String, model: String, state: WorkState,
                lastEvent: Date?, todayTokens: Int64?, totalTokens: Int64?, origin: Origin = .unknown) {
        self.id = id; self.agent = agent; self.project = project; self.model = model
        self.state = state; self.lastEvent = lastEvent; self.todayTokens = todayTokens; self.totalTokens = totalTokens
        self.origin = origin
    }
}

/// App-only seven-day totals, filled by the same pass as the widget's daily
/// totals so a chart and its headline figure can never disagree.
public struct WeekUsage: Sendable, Equatable {
    /// local day start → provider → tokens
    public var agentDays: [Date: [String: Int64]]
    /// project folder name → provider → tokens
    public var projects: [String: [String: Int64]]
    /// provider and model → tokens over the same seven days
    public var models: [UsageModelKey: Int64]
    public init(agentDays: [Date: [String: Int64]] = [:], projects: [String: [String: Int64]] = [:],
                models: [UsageModelKey: Int64] = [:]) {
        self.agentDays = agentDays; self.projects = projects; self.models = models
    }
}

public struct ConcurrentUsageSnapshot: Sendable, Equatable {
    public var widget: WidgetUsageSnapshot
    public var sessions: [ObservedSession]
    public var aiExecution: AIExecutionSummary
    /// Complete app-only model totals. Widget rankings remain a top-three view.
    public var todayModels: [TodayModelUsage]
    public var week: WeekUsage
    /// agent → how well its recent usage records were understood. Show a
    /// "log format may have changed" notice when `formatWarning` is set.
    public var formatHealth: [String: UsageFormatHealth]
    /// The latest plan limits Codex logged. Show only `current(at:)`.
    public var codexRateLimits: AgentRateLimits?
    public init(widget: WidgetUsageSnapshot = .init(), sessions: [ObservedSession] = [], aiExecution: AIExecutionSummary = .init(), todayModels: [TodayModelUsage] = [], week: WeekUsage = .init(),
                formatHealth: [String: UsageFormatHealth] = [:], codexRateLimits: AgentRateLimits? = nil) {
        self.widget = widget; self.sessions = sessions; self.aiExecution = aiExecution; self.todayModels = todayModels
        self.week = week; self.formatHealth = formatHealth; self.codexRateLimits = codexRateLimits
    }
    /// Agents whose recent records look like a changed log format.
    public var formatWarningAgents: [String] {
        formatHealth.filter(\.value.formatWarning).keys.sorted()
    }
}

public enum UsageNumbers {
    /// Saturating arithmetic prevents malformed counters from crashing the app.
    public static func add(_ a: Int64, _ b: Int64) -> Int64 {
        let (value, overflow) = max(0, a).addingReportingOverflow(max(0, b))
        return overflow ? Int64.max : value
    }
    public static func compact(_ value: Int64?) -> String {
        guard let value else { return "—" }
        let n = Double(value)
        if n >= 1_000_000_000_000_000 { return String(format: "%.1e", n).replacingOccurrences(of: "e+", with: "e") }
        if n >= 1_000_000_000_000 { return String(format: "%.1fT", n / 1_000_000_000_000) }
        if n >= 1_000_000_000 { return String(format: "%.1fB", n / 1_000_000_000) }
        if n >= 1_000_000 { return String(format: "%.1fM", n / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", n / 1_000) }
        return String(value)
    }
}
