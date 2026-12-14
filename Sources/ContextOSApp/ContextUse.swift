import Foundation
import ContextOSCore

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

        var isEmpty: Bool { hints == 0 && calls == 0 }
        var hasMemory: Bool { remembered > 0 || recalled > 0 || notesShown > 0 }

        /// One line for the memory counters, or nil before any memory use.
        var memoryLine: String? {
            guard hasMemory else { return nil }
            return "기억 · 저장 요청 \(remembered.formatted())회 · 찾기 \(recalled.formatted())회 · 자동 전달 \(notesShown.formatted())회"
        }

        /// Tool calls per hint, as a whole percent. Counters are per call, not
        /// per turn, so this can pass 100%.
        var callsPerHint: Int? {
            hints > 0 ? Int((Double(calls) / Double(hints) * 100).rounded()) : nil
        }

        mutating func add(tool: String, _ totals: ToolCallTotals) {
            if tool == ToolCallCount.promptHook {
                hints += totals.calls
                return
            }
            if tool == ToolCallCount.readOutline {
                outlines += totals.calls
                return
            }
            if tool == ToolCallCount.memoryNote {
                notesShown += totals.calls
                return
            }
            calls += totals.calls
            incomplete += totals.incomplete
            if tool == "remember" { remembered += totals.calls }
            if tool == "recall" { recalled += totals.calls }
            if tool == "read_optimized" {
                reads += totals.calls
                receiptSent += totals.receiptSent
                receiptMatched += totals.receiptMatched
                bodiesElided += totals.bodiesElided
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

    func figures(_ period: DashboardPeriod) -> Figures { period == .today ? today : week }

    /// Builds every view from the stored rows. `now` fixes "today" for tests.
    static func make(rows: [ToolCallDayRow], clientRows: [ClientCallRow], now: Date = Date(),
                     calendar: Calendar = .current) -> ContextUse {
        let todayKey = TimeKeys.localDay(now.timeIntervalSince1970, timeZone: calendar.timeZone)
        let weekStart = ToolCallReport.period(days: 7, now: now, calendar: calendar).firstDay
        var use = ContextUse()
        var projectLatest: [String: (day: String, calls: Int)] = [:]
        for row in rows {
            use.byDay[row.day, default: Figures()].add(tool: row.tool, row.totals)
            if row.day >= weekStart { use.week.add(tool: row.tool, row.totals) }
            if row.day == todayKey { use.today.add(tool: row.tool, row.totals) }
            guard !ToolCallCount.passiveRows.contains(row.tool), !row.project.isEmpty else { continue }
            let known = projectLatest[row.project]
            projectLatest[row.project] = (max(known?.day ?? row.day, row.day), (known?.calls ?? 0) + row.totals.calls)
        }
        use.projects = projectLatest.sorted {
            if $0.value.day != $1.value.day { return $0.value.day > $1.value.day }
            if $0.value.calls != $1.value.calls { return $0.value.calls > $1.value.calls }
            return $0.key < $1.key
        }.map(\.key)
        for row in clientRows {
            var client = use.clients[row.client] ?? Client()
            if row.day >= weekStart { client.week += row.calls }
            if row.day == todayKey { client.today += row.calls }
            if row.lastCall > 0 {
                let date = Date(timeIntervalSince1970: row.lastCall)
                client.lastCall = max(client.lastCall ?? date, date)
            }
            use.clients[row.client] = client
        }
        return use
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
}

/// One glance at whether ContextOS is doing its job, for the status line and
/// the menu-bar dot.
enum ContextHealth: Equatable, Sendable {
    /// Not known yet (first read pending).
    case unknown
    /// An agent called a ContextOS tool in the last day.
    case active
    /// Connected, but no tool call in the last day.
    case idle
    /// Nothing is connected, or the bundled CLI and MCP disagree.
    case attention

    static let activeWindow: TimeInterval = 86_400

    static func evaluate(configured: Bool, agentsKnown: Bool, runtime: RuntimeCheck,
                         lastCall: Date?, now: Date = Date()) -> ContextHealth {
        if runtime == .mismatched { return .attention }
        if let lastCall, now.timeIntervalSince(lastCall) < activeWindow { return .active }
        guard agentsKnown else { return .unknown }
        return configured ? .idle : .attention
    }

    var title: String {
        switch self {
        case .unknown: return "상태 확인 중"
        case .active: return "ContextOS 작동 중"
        case .idle: return "연결됨 · 최근 호출 없음"
        case .attention: return "확인이 필요해요"
        }
    }
}
