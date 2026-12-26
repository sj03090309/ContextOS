import Foundation
import ContextOSCore
import ContextOSUsage

/// ContextOS's own use, read from the local call counters: hints the prompt
/// hook added, tool calls agents made, receipts they returned, answers marked
/// incomplete. Counts only — no request text or file names are stored.
struct ContextUse: Equatable, Sendable {
    struct Figures: Equatable, Sendable {
        var hints = 0
        var calls = 0
        /// `read_optimized` calls, the only ones that take a receipt.
        var reads = 0
        var receiptSent = 0
        var receiptMatched = 0
        var bodiesElided = 0
        var incomplete = 0
        /// `remember` calls (notes saved or refused alike) and `recall` calls.
        var remembered = 0
        var recalled = 0
        /// Answers and prompt hints that carried saved notes without a recall.
        var notesShown = 0
        /// Large whole-file reads answered with an outline first.
        var outlines = 0
        /// Searches followed by the definition they searched for.
        var followUps = 0

        var isEmpty: Bool { hints == 0 && calls == 0 }
        var hasMemory: Bool { remembered > 0 || recalled > 0 || notesShown > 0 }

        /// Something went out without the agent asking: a file hint, an outline
        /// before a large read, a definition after a search, saved notes.
        var deliveredOnItsOwn: Bool { hints > 0 || outlines > 0 || followUps > 0 || notesShown > 0 }

        /// What went out on its own besides file hints, which have their own
        /// figure; nil when there was nothing.
        var automaticLine: String? {
            let parts = [("큰 파일 목차", outlines), ("검색 뒤 정의", followUps), ("메모 전달", notesShown)]
                .filter { $0.1 > 0 }
                .map { "\($0.0) \($0.1.formatted())회" }
            return parts.isEmpty ? nil : "자동으로 도움 · " + parts.joined(separator: " · ")
        }

        /// One line for the memory counters, or nil before any memory use.
        var memoryLine: String? {
            guard hasMemory else { return nil }
            return "기억 · 저장 요청 \(remembered.formatted())회 · 찾기 \(recalled.formatted())회 · 자동 전달 \(notesShown.formatted())회"
        }

        /// Saturating: a damaged counter must not stop the app.
        mutating func add(tool: String, _ totals: ToolCallTotals) {
            func bump(_ value: inout Int, _ more: Int) { value = ContextUse.sum(value, more) }
            if tool == ToolCallCount.promptHook {
                bump(&hints, totals.calls)
                return
            }
            if tool == ToolCallCount.readOutline {
                bump(&outlines, totals.calls)
                return
            }
            if tool == ToolCallCount.searchFollowUp {
                bump(&followUps, totals.calls)
                return
            }
            if tool == ToolCallCount.memoryNote {
                bump(&notesShown, totals.calls)
                return
            }
            bump(&calls, totals.calls)
            bump(&incomplete, totals.incomplete)
            if tool == "remember" { bump(&remembered, totals.calls) }
            if tool == "recall" { bump(&recalled, totals.calls) }
            if tool == "read_optimized" {
                bump(&reads, totals.calls)
                bump(&receiptSent, totals.receiptSent)
                bump(&receiptMatched, totals.receiptMatched)
                bump(&bodiesElided, totals.bodiesElided)
            }
        }
    }

    struct Client: Equatable, Sendable {
        var today = 0
        var week = 0
        var lastCall: Date?
    }

    var today = Figures()
    var week = Figures()
    /// Local day key → that day's figures, for the calendar.
    var byDay: [String: Figures] = [:]
    /// Agent label ("Claude Code", "Codex", "기타") → calls.
    var clients: [String: Client] = [:]
    /// Projects agents used ContextOS in, most recent first.
    var projects: [String] = []

    var lastCall: Date? { clients.values.compactMap(\.lastCall).max() }

    static func sum(_ a: Int, _ b: Int) -> Int { Int(UsageNumbers.add(Int64(a), Int64(b))) }

    func figures(_ period: DashboardPeriod) -> Figures { period == .today ? today : week }

    /// Builds every view from the stored rows. `now` fixes "today" for tests.
    static func make(rows: [ToolCallDayRow], clientRows: [ClientCallRow], now: Date = Date(),
                     calendar: Calendar = .current) -> ContextUse {
        let todayKey = TimeKeys.localDay(now.timeIntervalSince1970, timeZone: calendar.timeZone)
        let weekStart = ToolCallReport.period(days: 7, now: now, calendar: calendar).firstDay
        let projectStart = ToolCallReport.period(days: 62, now: now, calendar: calendar).firstDay
        var use = ContextUse()
        var projectLatest: [String: (day: String, calls: Int)] = [:]
        for row in rows {
            use.byDay[row.day, default: Figures()].add(tool: row.tool, row.totals)
            if row.day >= weekStart { use.week.add(tool: row.tool, row.totals) }
            if row.day == todayKey { use.today.add(tool: row.tool, row.totals) }
            // The rows go back a year; the project list is about current work.
            guard !ToolCallCount.passiveRows.contains(row.tool), !row.project.isEmpty, row.day >= projectStart else { continue }
            let known = projectLatest[row.project]
            projectLatest[row.project] = (max(known?.day ?? row.day, row.day), sum(known?.calls ?? 0, row.totals.calls))
        }
        use.projects = projectLatest.sorted {
            if $0.value.day != $1.value.day { return $0.value.day > $1.value.day }
            if $0.value.calls != $1.value.calls { return $0.value.calls > $1.value.calls }
            return $0.key < $1.key
        }.map(\.key)
        for row in clientRows {
            var client = use.clients[row.client] ?? Client()
            if row.day >= weekStart { client.week = sum(client.week, row.calls) }
            if row.day == todayKey { client.today = sum(client.today, row.calls) }
            if row.lastCall > 0 {
                let date = Date(timeIntervalSince1970: row.lastCall)
                client.lastCall = max(client.lastCall ?? date, date)
            }
            use.clients[row.client] = client
        }
        return use
    }
}

/// One name per idea, on every screen (popover, window, calendar, history).
enum ContextTerms {
    /// `read_optimized` calls where the agent returned its receipt, so code it
    /// already had was not sent again. Shown as "n/m": n such calls out of m reads.
    static let receipt = "다시 안 보냄"
    /// Answers where required code had to be left out (marked incomplete).
    static let incomplete = "빠진 코드"
    /// The estimate of tokens not sent compared with whole files.
    static let saved = "덜 전달한 토큰"
    static let savedEstimate = saved + " · 추정"
    /// What the "파일 안내" count covers: the prompt hook of every tool that
    /// has one, together, since a hint is recorded without its tool.
    static let hintsScope = "Claude Code와 Codex의 프롬프트 훅이 보낸 파일 안내를 합친 횟수예요. 도구별로는 나누지 않아요."
    /// What the automatic line covers.
    static let automaticScope = "AI가 요청하지 않아도 ContextOS가 한 일이에요: 큰 파일을 통째로 읽기 전에 함수 목차를 먼저 주고, 검색 결과 옆에 정의를 붙이고, 저장한 메모를 함께 보낸 횟수예요."

    /// What "n/m" under `receipt` counts.
    static func receiptExplanation(sent: Int, reads: Int) -> String {
        "코드 읽기 \(reads.formatted())회 중 \(sent.formatted())회는 AI가 이미 받은 코드를 알려 와서 그 코드를 다시 보내지 않았어요."
    }

    /// The pill on one delivery: nil for deliveries recorded before
    /// completeness was kept.
    static func incompletePill(_ omitted: Int?) -> (text: String, warn: Bool)? {
        guard let omitted else { return nil }
        return omitted > 0 ? ("\(incomplete) \(omitted)개", true) : ("빠짐 없음", false)
    }
}

/// The dashboard's one period switch. Seven days is the longest span every
/// figure on the page (calls, usage, projects, models) is collected for.
enum DashboardPeriod: String, CaseIterable, Identifiable, Sendable {
    case today = "오늘", week = "7일"
    var id: String { rawValue }
}

/// Whether CLI and MCP in this app are the same version.
enum RuntimeCheck: Equatable, Sendable {
    case unknown
    case matched(version: String)
    case mismatched

    static func from(_ report: DoctorReport) -> RuntimeCheck {
        report.readyToConnect ? .matched(version: report.version) : .mismatched
    }

    /// Checks this app's own pair. A `--version` that ran out of time (a Mac
    /// busy right after login) says nothing about the version: it is asked once
    /// more, and then left unknown rather than called a mismatch.
    static func read(executable: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser, timeout: TimeInterval = 3,
                     readVersion: @escaping (URL) -> String? = RuntimeDoctor.probeVersion) -> RuntimeCheck {
        for _ in 0..<2 {
            var timedOut = false
            let report = RuntimeDoctor.inspect(executable: executable, home: home, readVersion: { binary in
                let start = ProcessInfo.processInfo.systemUptime
                let version = readVersion(binary)
                if version == nil, ProcessInfo.processInfo.systemUptime - start >= timeout { timedOut = true }
                return version
            })
            if !timedOut { return from(report) }
        }
        return .unknown
    }
}

/// One glance at whether ContextOS is doing its job, for the status line and
/// the menu-bar dot.
enum ContextHealth: Equatable, Sendable {
    /// Not known yet (first read pending).
    case unknown
    /// An agent called a ContextOS tool in the last day, or ContextOS
    /// delivered something on its own today.
    case active
    /// Connected, but neither of those.
    case idle
    /// Connected, and no call on record yet: the normal state right after
    /// connecting, before the tool is restarted and used. Not a warning.
    case awaitingFirstCall
    /// Nothing is connected, or the bundled CLI and MCP disagree.
    case attention

    static let activeWindow: TimeInterval = 86_400

    static func evaluate(configured: Bool, agentsKnown: Bool, runtime: RuntimeCheck,
                         lastCall: Date?, deliveredToday: Bool = false, now: Date = Date()) -> ContextHealth {
        if runtime == .mismatched { return .attention }
        if let lastCall, now.timeIntervalSince(lastCall) < activeWindow { return .active }
        if deliveredToday { return .active }
        guard agentsKnown else { return .unknown }
        guard configured else { return .attention }
        return lastCall == nil ? .awaitingFirstCall : .idle
    }

    var title: String {
        switch self {
        case .unknown: return "상태 확인 중"
        case .active: return "ContextOS 작동 중"
        case .idle: return "연결됨 · 최근 호출 없음"
        case .awaitingFirstCall: return "연결됨 · 첫 호출 대기"
        case .attention: return "확인이 필요해요"
        }
    }

    /// Why the status needs a look, in the words the window banner and the
    /// popover share. Empty when nothing is wrong.
    static func attentionReasons(configured: Bool, runtime: RuntimeCheck, agentsKnown: Bool = true) -> [String] {
        var reasons: [String] = []
        if !configured && !agentsKnown { reasons.append("AI 도구 확인 중") }
        else if !configured { reasons.append("연결된 AI 도구 없음") }
        if runtime == .mismatched { reasons.append("CLI·MCP 버전 확인 필요") }
        return reasons
    }
}
