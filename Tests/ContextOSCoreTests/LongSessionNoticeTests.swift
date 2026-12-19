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
}
#endif
