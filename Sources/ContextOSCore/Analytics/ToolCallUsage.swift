import Foundation
import ContextOSUsage

/// What one handled tool call adds to the daily counters: the tool, the project
/// root and the receipt figures. Deliberately no query text and no file names.
public struct ToolCallCount: Sendable, Equatable {
    /// Row for a hint injected by the Claude Code prompt hook. Not an MCP tool;
    /// kept beside them so injected hints can be compared with real calls.
    public static let promptHook = "prompt_hook"
    /// Row for saved notes handed over without a `recall` call: in the prompt
    /// hook, `restore_session`, or after a context result for a file a note
    /// names. Counted once per delivery, not per note; not a tool call either.
    public static let memoryNote = "memory_note"
    /// Row for a large whole-file read answered with an outline; not a tool call.
    public static let readOutline = "read_outline"
    /// Row for a definition the hook appended after a search; not a tool call.
    public static let searchFollowUp = "search_followup"
    /// Rows that count deliveries ContextOS made on its own, not agent calls.
    public static let passiveRows: Set<String> = [promptHook, memoryNote, readOutline, searchFollowUp]

    public var tool: String
    public var project: String
    /// The call passed a `receipt` argument.
    public var receiptSent: Bool
    /// That receipt continued a live delivery history (same model, not expired,
    /// not `fresh`).
    public var receiptMatched: Bool
    /// Bodies elided in this call because that history already held them.
    public var bodiesElided: Int
    /// The answer was marked incomplete: required code was left out for the
    /// budget or a dependency could not be resolved.
    public var incomplete: Bool
    /// Which agent made the call, as `agentLabel(forClient:)` names it. Nil for
    /// the prompt hook, which is not a tool call.
    public var client: String?
    /// Not stored: tells the caller this answer also carried saved notes, so
    /// it adds one `memoryNote` row.
    public var memoryDelivered = false

    public init(tool: String, project: String, receiptSent: Bool = false,
                receiptMatched: Bool = false, bodiesElided: Int = 0,
                incomplete: Bool = false, client: String? = nil) {
        self.tool = tool
        self.project = project
        self.receiptSent = receiptSent
        self.receiptMatched = receiptMatched
        self.bodiesElided = bodiesElided
        self.incomplete = incomplete
        self.client = client
    }

    /// The agent behind an MCP `clientInfo.name`. Unknown or missing names are
    /// grouped as "기타" rather than guessed.
    public static func agentLabel(forClient name: String?) -> String {
        let lowered = (name ?? "").lowercased()
        if lowered.contains("claude") { return "Claude Code" }
        if lowered.contains("codex") { return "Codex" }
        return "기타"
    }
}

/// One stored counter row: a local day, a project and a tool.
public struct ToolCallDayRow: Sendable, Equatable {
    public var day: String
    public var project: String
    public var tool: String
    public var totals: ToolCallTotals

    public init(day: String, project: String, tool: String, totals: ToolCallTotals) {
        self.day = day
        self.project = project
        self.tool = tool
        self.totals = totals
    }
}

/// Real tool calls one agent made on one local day, and the last one's time.
public struct ClientCallRow: Sendable, Equatable {
    public var day: String
    public var client: String
    public var calls: Int
    public var lastCall: Double

    public init(day: String, client: String, calls: Int, lastCall: Double) {
        self.day = day
        self.client = client
        self.calls = calls
        self.lastCall = lastCall
    }
}

/// One tool's counters summed over a period and every project.
public struct ToolCallTotals: Sendable, Equatable {
    public var calls: Int
    public var receiptSent: Int
    public var receiptMatched: Int
    public var bodiesElided: Int
    /// Calls whose answer was marked incomplete.
    public var incomplete: Int

    public init(calls: Int = 0, receiptSent: Int = 0, receiptMatched: Int = 0, bodiesElided: Int = 0,
                incomplete: Int = 0) {
        self.calls = calls
        self.receiptSent = receiptSent
        self.receiptMatched = receiptMatched
        self.bodiesElided = bodiesElided
        self.incomplete = incomplete
    }

    public static func + (left: Self, right: Self) -> Self {
        Self(calls: sum(left.calls, right.calls), receiptSent: sum(left.receiptSent, right.receiptSent),
             receiptMatched: sum(left.receiptMatched, right.receiptMatched),
             bodiesElided: sum(left.bodiesElided, right.bodiesElided), incomplete: sum(left.incomplete, right.incomplete))
    }

    /// Stops at the largest value: a damaged row must not end the process.
    static func sum(_ a: Int, _ b: Int) -> Int { Int(UsageNumbers.add(Int64(a), Int64(b))) }
}

/// The summary `contextos usage` prints.
public enum ToolCallReport {

    /// First and last local day keys of a period of `days` days ending today.
    public static func period(days: Int, now: Date = Date(),
                              calendar: Calendar = .current) -> (firstDay: String, lastDay: String) {
        let today = calendar.startOfDay(for: now)
        let first = calendar.date(byAdding: .day, value: -(max(1, days) - 1), to: today) ?? today
        return (TimeKeys.localDay(first.timeIntervalSince1970, timeZone: calendar.timeZone),
                TimeKeys.localDay(now.timeIntervalSince1970, timeZone: calendar.timeZone))
    }

    public static func text(totals: [String: ToolCallTotals], days: Int,
                            firstDay: String, lastDay: String) -> String {
        let tools = MCPToolContract.all.compactMap { $0["name"] as? String }
        let hints = totals[ToolCallCount.promptHook]?.calls ?? 0
        let notes = totals[ToolCallCount.memoryNote]?.calls ?? 0
        let reads = totals["read_optimized"] ?? ToolCallTotals()
        let toolCalls = totals.filter { !ToolCallCount.passiveRows.contains($0.key) }.values.reduce(0) { ToolCallTotals.sum($0, $1.calls) }

        var lines = [days <= 1 ? "ContextOS 도구 호출 기록 · 오늘 (\(lastDay))"
                               : "ContextOS 도구 호출 기록 · 최근 \(days)일 (\(firstDay) ~ \(lastDay))",
                     "", "도구별 호출"]
        for tool in tools { lines.append("  \(tool): \(totals[tool]?.calls ?? 0)회") }
        // Rows written by another version whose tool is not in this catalogue.
        for tool in totals.keys.sorted() where !ToolCallCount.passiveRows.contains(tool) && !tools.contains(tool) {
            lines.append("  \(tool): \(totals[tool]?.calls ?? 0)회")
        }
        lines.append("  프롬프트 힌트 주입(\(ToolCallCount.promptHook)): \(hints)회")
        lines.append("  기억 자동 전달(\(ToolCallCount.memoryNote)): \(notes)회")
        lines.append("  큰 파일 목차 먼저(\(ToolCallCount.readOutline)): \(totals[ToolCallCount.readOutline]?.calls ?? 0)회")
        lines.append("  검색 뒤 정의 안내(\(ToolCallCount.searchFollowUp)): \(totals[ToolCallCount.searchFollowUp]?.calls ?? 0)회")

        if reads.calls > 0 {
            lines += ["", "read_optimized receipt",
                      "  반환율: \(percent(reads.receiptSent, of: reads.calls)) (\(reads.calls)회 중 \(reads.receiptSent)회)"]
            lines.append(reads.receiptSent > 0
                ? "  일치율: \(percent(reads.receiptMatched, of: reads.receiptSent)) (돌려준 \(reads.receiptSent)회 중 \(reads.receiptMatched)회)"
                : "  일치율: 해당 없음 (돌려준 receipt 없음)")
            lines += ["  생략된 본문: \(reads.bodiesElided)개",
                      "  참고: 대화의 첫 호출에는 돌려줄 receipt가 없어서 반환율은 100%가 될 수 없습니다."]
        }

        let meaning: String
        if toolCalls == 0 && hints == 0 {
            meaning = "이 기간에 기록된 호출이 없습니다. 에이전트가 ContextOS 도구를 부르지 않았거나, 호출을 세는 버전으로 바뀐 뒤 아직 호출이 없었습니다."
        } else if reads.calls == 0 {
            meaning = hints > 0
                ? "힌트는 \(hints)번 넣었지만 read_optimized 호출은 없었습니다. 힌트는 파일 위치만 알려 주고 도구 호출을 권하지 않으므로, 에이전트가 기본 도구로 읽었을 수 있습니다."
                : "read_optimized 호출이 없어서 receipt로 생략된 본문도 없습니다."
        } else if reads.receiptSent == 0 {
            meaning = "receipt를 돌려준 호출이 한 번도 없어서 중복 생략 효과가 없었습니다."
        } else if reads.receiptMatched == 0 {
            meaning = "receipt는 \(reads.receiptSent)번 돌아왔지만 살아 있는 전달 기록과 맞은 적이 없어서(만료, 모델 변경, 서버 재시작 등) 중복 생략 효과가 없었습니다."
        } else if reads.bodiesElided == 0 {
            meaning = "receipt는 \(reads.receiptMatched)번 맞았지만 이미 받은 본문을 다시 요청한 적이 없어서 생략된 본문은 없습니다."
        } else {
            meaning = "receipt가 맞은 호출 \(reads.receiptMatched)번에서 이미 보낸 본문 \(reads.bodiesElided)개를 다시 보내지 않았습니다."
        }
        lines += ["", "해석: " + meaning]
        return lines.joined(separator: "\n")
    }

    private static func percent(_ part: Int, of whole: Int) -> String {
        whole > 0 ? "\(Int((Double(part) / Double(whole) * 100).rounded()))%" : "해당 없음"
    }
}
