import Foundation
import XCTest
@testable import ContextOSCore

#if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
final class LongSessionNoticeTests: XCTestCase {
    private var folder: URL!
    private var transcript: URL { folder.appendingPathComponent("session.jsonl") }
    private var state: URL { folder.appendingPathComponent("notices.json") }
    private var flag: URL { folder.appendingPathComponent("off") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("notice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func assistant(read: Int, write: Int = 1_000, sidechain: Bool = false) -> String {
        #"{"type":"assistant","isSidechain":\#(sidechain),"message":{"model":"claude-x","usage":{"input_tokens":2,"cache_creation_input_tokens":\#(write),"cache_read_input_tokens":\#(read),"output_tokens":50}}}"#
    }

    private func write(_ lines: [String]) throws {
        try (lines.joined(separator: "\n") + "\n").write(to: transcript, atomically: true, encoding: .utf8)
    }

    private func input(session: String = "s1") -> [String: Any] {
        ["hook_event_name": "UserPromptSubmit", "session_id": session, "transcript_path": transcript.path,
         "cwd": folder.path, "prompt": "다음 작업"]
    }

    private func notice(session: String = "s1") -> String? {
        LongSessionNotice.lineOnce(hookInput: input(session: session), state: state, flag: flag)
    }

    func testPromptSizeIsTheLastRequestOfTheMainConversation() throws {
        try write([assistant(read: 40_000), #"{"type":"user","message":{"content":"x"}}"#,
                   assistant(read: 230_000), assistant(read: 900_000, sidechain: true),
                   #"{"type":"assistant","message":{"model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0}}}"#,
                   #"{"type":"mode","mode":"auto"}"#, "not json"])
        XCTAssertEqual(LongSessionNotice.lastPromptTokens(transcript: transcript), 231_002)
        XCTAssertNil(LongSessionNotice.lastPromptTokens(transcript: folder.appendingPathComponent("missing.jsonl")))
    }

    func testCompactionAfterTheLastRequestMeansUnknown() throws {
        try write([assistant(read: 450_000), #"{"type":"system","subtype":"compact_boundary","level":"info"}"#,
                   #"{"type":"user","isCompactSummary":true,"message":{"content":"summary"}}"#])
        XCTAssertNil(LongSessionNotice.lastPromptTokens(transcript: transcript))
        XCTAssertNil(notice())
    }

    func testOnlyTheEndOfALargeTranscriptIsRead() throws {
        // The big request sits before the tail; the tail starts inside the filler line.
        let filler = #"{"type":"user","message":{"content":""# + String(repeating: "a", count: LongSessionNotice.tailBytes) + #""}}"#
        try write([assistant(read: 800_000), filler, assistant(read: 50_000)])
        XCTAssertEqual(LongSessionNotice.lastPromptTokens(transcript: transcript), 51_002)
        try write([assistant(read: 800_000), filler])
        XCTAssertNil(LongSessionNotice.lastPromptTokens(transcript: transcript))
    }

    func testSaidOncePerStepAndAgainAfterCompaction() throws {
        try write([assistant(read: 150_000)])
        XCTAssertNil(notice())
        try write([assistant(read: 229_000)])
        let first = try XCTUnwrap(notice())
        XCTAssertTrue(first.contains("약 23만 토큰") && first.contains("/clear") && first.contains("/compact"))
        XCTAssertNil(notice())
        try write([assistant(read: 390_000)])
        XCTAssertNil(notice())
        try write([assistant(read: 410_000)])
        XCTAssertTrue(try XCTUnwrap(notice()).contains("약 41만 토큰"))
        // Compacted: quiet while small, news again at the next crossing.
        try write([assistant(read: 30_000)])
        XCTAssertNil(notice())
        try write([assistant(read: 205_000)])
        XCTAssertNotNil(notice())
        XCTAssertNil(notice())
    }

    func testASizeHoveringAtTheLineIsToldOnce() throws {
        try write([assistant(read: 201_000)])
        XCTAssertNotNil(notice())
        for size in [198_000, 201_000, 197_000, 203_000, 160_000, 202_000] {
            try write([assistant(read: size)])
            XCTAssertNil(notice(), "\(size)")
        }
        // A quarter of a step below the line is a compaction, not a dip.
        try write([assistant(read: 140_000)])
        XCTAssertNil(notice())
        try write([assistant(read: 201_000)])
        XCTAssertNotNil(notice())
        // The same one step up: told at 400K, 390K is a dip, 340K is not.
        try write([assistant(read: 401_000)])
        XCTAssertNotNil(notice())
        try write([assistant(read: 390_000)])
        XCTAssertNil(notice())
        try write([assistant(read: 402_000)])
        XCTAssertNil(notice())
        try write([assistant(read: 340_000)])
        XCTAssertNil(notice())
        try write([assistant(read: 402_000)])
        XCTAssertNotNil(notice())
    }

    func testNothingIsSaidWhenTheStepCannotBeRecorded() throws {
        try write([assistant(read: 250_000)])
        // The state's folder cannot be made: its parent is a file.
        let blocked = transcript.appendingPathComponent("under-a-file").appendingPathComponent("notices.json")
        for _ in 0..<3 {
            XCTAssertNil(LongSessionNotice.lineOnce(hookInput: input(), state: blocked, flag: flag))
        }
        XCTAssertNotNil(notice())
    }

    func testDamagedNumbersAndThingsThatAreNotFilesMeanUnknown() throws {
        let huge = #"{"type":"assistant","message":{"usage":{"input_tokens":9223372036854775807,"cache_read_input_tokens":9223372036854775807}}}"#
        try write([assistant(read: 250_000), huge])
        XCTAssertNil(LongSessionNotice.lastPromptTokens(transcript: transcript))
        XCTAssertNil(notice())
        try write([assistant(read: 250_000), #"{"type":"assistant","message":{"usage":{"input_tokens":-5,"cache_read_input_tokens":300000}}}"#])
        XCTAssertNil(LongSessionNotice.lastPromptTokens(transcript: transcript))
        // A device never ends, a folder is not a transcript; a link to the file is the file.
        XCTAssertNil(LongSessionNotice.lastPromptTokens(transcript: URL(fileURLWithPath: "/dev/zero")))
        XCTAssertNil(LongSessionNotice.lastPromptTokens(transcript: folder))
        try write([assistant(read: 250_000)])
        let link = folder.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: transcript)
        XCTAssertEqual(LongSessionNotice.lastPromptTokens(transcript: link), 251_002)
        // A state file that is not a file, or far too large, is an empty one.
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        XCTAssertNil(notice())   // cannot be recorded over a folder, so nothing is said
        try FileManager.default.removeItem(at: state)
        try Data(count: 65 * 1024 + 1).write(to: state)
        XCTAssertNotNil(notice())
    }

    func testSessionsAreToldSeparatelyAndTheListStaysShort() throws {
        try write([assistant(read: 250_000)])
        XCTAssertNotNil(notice(session: "a"))
        XCTAssertNotNil(notice(session: "b"))
        XCTAssertNil(notice(session: "a"))
        for index in 0..<(LongSessionNotice.maximumSessions + 5) { _ = notice(session: "many-\(index)") }
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [[String: Any]]
        XCTAssertEqual(saved?.count, LongSessionNotice.maximumSessions)
    }

    func testOffSwitchCodexAndMissingFieldsStaySilent() throws {
        try write([assistant(read: 250_000)])
        try LongSessionNotice.setEnabled(false, flag: flag)
        XCTAssertFalse(LongSessionNotice.isEnabled(flag: flag))
        XCTAssertNil(notice())
        try LongSessionNotice.setEnabled(true, flag: flag)
        XCTAssertTrue(LongSessionNotice.isEnabled(flag: flag))

        var codex = input()
        codex["turn_id"] = "t1"
        XCTAssertNil(LongSessionNotice.lineOnce(hookInput: codex, state: state, flag: flag))
        var noSession = input()
        noSession["session_id"] = nil
        XCTAssertNil(LongSessionNotice.lineOnce(hookInput: noSession, state: state, flag: flag))
        var noTranscript = input()
        noTranscript["transcript_path"] = nil
        XCTAssertNil(LongSessionNotice.lineOnce(hookInput: noTranscript, state: state, flag: flag))
        // None of the silent paths used up the notice.
        XCTAssertNotNil(notice())
    }

    private func tokenCount(_ input: Int) -> String {
        #"{"timestamp":"2026-12-21T00:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":9000000},"last_token_usage":{"input_tokens":\#(input),"cached_input_tokens":\#(input - 1000),"output_tokens":300,"total_tokens":\#(input + 300)},"model_context_window":272000},"rate_limits":null}}"#
    }

    /// Codex keeps its conversation in a rollout file; the latest request's
    /// input is the last `token_count` event, cached input included.
    func testCodexRolloutGivesTheLastRequest() throws {
        let rollout = folder.appendingPathComponent("rollout-2026-12-21T00-00-00-abc.jsonl")
        func write(_ lines: [String]) throws { try (lines.joined(separator: "\n") + "\n").write(to: rollout, atomically: true, encoding: .utf8) }
        let codex: [String: Any] = ["hook_event_name": "UserPromptSubmit", "session_id": "codex-1", "turn_id": "t9",
                                    "transcript_path": rollout.path, "cwd": folder.path, "prompt": "다음", "model": "gpt-x"]
        try write([tokenCount(120_000), #"{"type":"response_item","payload":{"type":"message"}}"#, tokenCount(215_000),
                   #"{"type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{}}}"#, "not json"])
        XCTAssertEqual(LongSessionNotice.lastCodexPromptTokens(rollout: rollout), 215_000)
        let line = LongSessionNotice.lineOnce(hookInput: codex, state: state, flag: flag)
        XCTAssertEqual(line, LongSessionNotice.line(tokens: 215_000))
        XCTAssertNil(LongSessionNotice.lineOnce(hookInput: codex, state: state, flag: flag), "said once per step")
        // After a compaction the last size is unknown until the next request.
        try write([tokenCount(380_000), #"{"type":"compacted","payload":{"message":"summary"}}"#])
        XCTAssertNil(LongSessionNotice.lastCodexPromptTokens(rollout: rollout))
        try write([tokenCount(380_000), #"{"type":"event_msg","payload":{"type":"context_compacted"}}"#])
        XCTAssertNil(LongSessionNotice.lastCodexPromptTokens(rollout: rollout))
        // A Claude Code transcript read as Codex's (or the reverse) gives nothing.
        try self.write([assistant(read: 250_000)])
        XCTAssertNil(LongSessionNotice.lastCodexPromptTokens(rollout: transcript))
        try write([tokenCount(250_000)])
        XCTAssertNil(LongSessionNotice.lastPromptTokens(transcript: rollout))
    }
}
#endif
