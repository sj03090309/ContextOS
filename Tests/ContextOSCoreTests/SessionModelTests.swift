import Foundation
import XCTest
@testable import ContextOSCore

#if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
final class SessionModelTests: XCTestCase {
    private var root: URL!
    private var state: URL { root.appendingPathComponent(".contextos") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("session-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func url(_ sessionID: String?) -> URL {
        state.appendingPathComponent(SessionModel.fileName(sessionID: sessionID))
    }

    private func setModified(_ sessionID: String?, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url(sessionID).path)
    }

    private func modified(_ sessionID: String?) throws -> Date {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url(sessionID).path)[.modificationDate] as? Date)
    }

    // MARK: - Writing

    func testRecordWritesTheModelAndWindowForItsSession() throws {
        XCTAssertTrue(SessionModel.record(model: "claude-sonnet-5-5", contextWindow: 1_000_000, at: url("abc-123")))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url("abc-123"))) as? [String: Any])
        XCTAssertEqual(object["model"] as? String, "claude-sonnet-5-5")
        XCTAssertEqual(object["context_window"] as? Int, 1_000_000)
        XCTAssertEqual(object.count, 2)
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "abc-123"),
                       SessionModel(model: "claude-sonnet-5-5", contextWindow: 1_000_000))
        // No window in the event: the key is left out.
        XCTAssertTrue(SessionModel.record(model: "claude-opus-5-5", contextWindow: nil, at: url("other")))
        XCTAssertEqual(try String(contentsOf: url("other"), encoding: .utf8), #"{"model":"claude-opus-5-5"}"#)
        // Nothing but the two records was left behind.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path).sorted(),
                       [".hook-abc-123.model.json", ".hook-other.model.json"])
    }

    func testSessionFileNameIsCleanedLikeTheHooksOtherStateFiles() {
        XCTAssertEqual(SessionModel.fileName(sessionID: "9f0c-1A"), ".hook-9f0c-1A.model.json")
        XCTAssertEqual(SessionModel.fileName(sessionID: "../a.b/c"), ".hook-abc.model.json")
        XCTAssertEqual(SessionModel.fileName(sessionID: nil), ".hook-default.model.json")
        XCTAssertEqual(SessionModel.fileName(sessionID: "./"), ".hook-default.model.json")
        XCTAssertEqual(SessionModel.fileName(sessionID: String(repeating: "a", count: 90)),
                       ".hook-\(String(repeating: "a", count: 64)).model.json")
    }

    func testAnUnchangedRecordIsNotRewrittenButStaysRecent() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(SessionModel.record(model: "claude-sonnet-5-5", contextWindow: 200_000, at: url("s"), now: start))
        try setModified("s", start)
        // Same content a little later: not written, time untouched.
        XCTAssertFalse(SessionModel.record(model: "claude-sonnet-5-5", contextWindow: 200_000, at: url("s"),
                                           now: start.addingTimeInterval(600)))
        XCTAssertEqual(try modified("s"), start)
        // Same content after more than an hour: still not written, time renewed.
        let later = start.addingTimeInterval(2 * 60 * 60)
        XCTAssertFalse(SessionModel.record(model: "claude-sonnet-5-5", contextWindow: 200_000, at: url("s"), now: later))
        XCTAssertEqual(try modified("s"), later)
        // A model or window change is written.
        XCTAssertTrue(SessionModel.record(model: "claude-opus-5-5", contextWindow: 200_000, at: url("s")))
        XCTAssertTrue(SessionModel.record(model: "claude-opus-5-5", contextWindow: 1_000_000, at: url("s")))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "s"),
                       SessionModel(model: "claude-opus-5-5", contextWindow: 1_000_000))
    }

    func testRecordNeverCreatesOrFollowsTheStateFolder() throws {
        let bare = FileManager.default.temporaryDirectory.appendingPathComponent("session-model-bare-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bare) }
        let target = bare.appendingPathComponent(".contextos/" + SessionModel.fileName(sessionID: "s"))
        XCTAssertFalse(SessionModel.record(model: "claude-sonnet-5-5", contextWindow: nil, at: target))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bare.appendingPathComponent(".contextos").path))
        XCTAssertNil(SessionModel.read(projectRoot: bare, sessionID: "s"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bare.appendingPathComponent(".contextos").path))

        // A linked `.contextos` is neither written through nor read through.
        try FileManager.default.createSymbolicLink(at: bare.appendingPathComponent(".contextos"), withDestinationURL: state)
        XCTAssertFalse(SessionModel.record(model: "claude-sonnet-5-5", contextWindow: nil, at: target))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), [])
        XCTAssertTrue(SessionModel.record(model: "claude-sonnet-5-5", contextWindow: nil, at: url("s")))
        XCTAssertNil(SessionModel.read(projectRoot: bare, sessionID: "s"))
        XCTAssertNil(SessionModel.read(projectRoot: bare, sessionID: nil))
    }

    func testRecordReplacesALinkedFileInsteadOfWritingThroughIt() throws {
        let outside = root.appendingPathComponent("outside.json")
        try Data("untouched".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: url("s"), withDestinationURL: outside)
        XCTAssertTrue(SessionModel.record(model: "claude-sonnet-5-5", contextWindow: nil, at: url("s")))
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "untouched")
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "s")?.model, "claude-sonnet-5-5")
    }

    func testModelsThatDoNotLookLikeAnIDAreNotRecorded() throws {
        for bad in ["", "   ", "claude sonnet", "claude\nsonnet", "모델", "a\u{0}b", "<script>", String(repeating: "a", count: 129)] {
            XCTAssertFalse(SessionModel.record(model: bad, contextWindow: nil, at: url("s")), bad)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url("s").path))
        for good in ["claude-sonnet-5-5[1m]", "us.anthropic.claude-sonnet-4-5-20250929-v1:0", "anthropic/claude-opus-5-5", "claude-opus-4-1@20250805"] {
            XCTAssertTrue(SessionModel.record(model: good, contextWindow: nil, at: url("s")), good)
            XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "s")?.model, good)
        }
        // A window that is not a positive whole number is dropped, the model kept.
        XCTAssertTrue(SessionModel.record(model: "claude-opus-5-5", contextWindow: -1, at: url("w")))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "w"), SessionModel(model: "claude-opus-5-5", contextWindow: nil))
    }

    // MARK: - Reading

    func testReadPrefersItsOwnSessionThenTheMostRecentOne() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(SessionModel.read(projectRoot: root, sessionID: "mine", now: now))
        SessionModel.record(model: "claude-opus-5-5", contextWindow: nil, at: url("older"))
        SessionModel.record(model: "claude-haiku-5-5", contextWindow: nil, at: url("newer"))
        SessionModel.record(model: "claude-sonnet-5-5", contextWindow: nil, at: url("mine"))
        try setModified("older", now.addingTimeInterval(-3 * 60 * 60))
        try setModified("newer", now.addingTimeInterval(-60))
        // Its own record wins even when it is the oldest, with no age limit.
        try setModified("mine", now.addingTimeInterval(-40 * 60 * 60))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "mine", now: now)?.model, "claude-sonnet-5-5")
        // An unknown or missing session ID falls back to the most recent record.
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "unknown", now: now)?.model, "claude-haiku-5-5")
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: nil, now: now)?.model, "claude-haiku-5-5")
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "", now: now)?.model, "claude-haiku-5-5")
        try setModified("older", now.addingTimeInterval(-10))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: nil, now: now)?.model, "claude-opus-5-5")
    }

    func testAnotherSessionsRecordOlderThanTwelveHoursIsIgnored() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        SessionModel.record(model: "claude-opus-5-5", contextWindow: nil, at: url("old"))
        try setModified("old", now.addingTimeInterval(-(SessionModel.maximumAge + 60)))
        XCTAssertNil(SessionModel.read(projectRoot: root, sessionID: nil, now: now))
        XCTAssertNil(SessionModel.read(projectRoot: root, sessionID: "someone-else", now: now))
        try setModified("old", now.addingTimeInterval(-(SessionModel.maximumAge - 60)))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: nil, now: now)?.model, "claude-opus-5-5")
        // A record dated well after "now" is not trusted as recent either.
        try setModified("old", now.addingTimeInterval(24 * 60 * 60))
        XCTAssertNil(SessionModel.read(projectRoot: root, sessionID: nil, now: now))
    }

    func testBrokenOversizedAndLinkedRecordsAreSkipped() throws {
        let now = Date()
        // Broken JSON, a non-object, a missing or invalid model.
        for (index, text) in ["{not json", "[\"claude-opus-5-5\"]", "{\"context_window\":1000}",
                              "{\"model\":7}", "{\"model\":\"two words\"}"].enumerated() {
            try Data(text.utf8).write(to: url("broken\(index)"))
            XCTAssertNil(SessionModel.read(projectRoot: root, sessionID: "broken\(index)", now: now), text)
        }
        // Valid JSON, but larger than a record can be.
        let padded = "{\"model\":\"claude-opus-5-5\",\"pad\":\"\(String(repeating: "x", count: SessionModel.maximumBytes))\"}"
        try Data(padded.utf8).write(to: url("big"))
        XCTAssertNil(SessionModel.read(projectRoot: root, sessionID: "big", now: now))
        // A link to a valid record elsewhere.
        let outside = root.appendingPathComponent("outside.json")
        try Data(#"{"model":"claude-opus-5-5"}"#.utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: url("linked"), withDestinationURL: outside)
        XCTAssertNil(SessionModel.read(projectRoot: root, sessionID: "linked", now: now))
        // None of them is the "most recent" either.
        XCTAssertNil(SessionModel.read(projectRoot: root, sessionID: nil, now: now))
        // An older valid record is found behind the newer unusable ones.
        SessionModel.record(model: "claude-sonnet-5-5", contextWindow: nil, at: url("valid"))
        try setModified("valid", now.addingTimeInterval(-60 * 60))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: nil, now: now)?.model, "claude-sonnet-5-5")
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "big", now: now)?.model, "claude-sonnet-5-5")
        // A boolean window is not a size.
        try Data(#"{"model":"claude-opus-5-5","context_window":true}"#.utf8).write(to: url("flag"))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "flag", now: now),
                       SessionModel(model: "claude-opus-5-5", contextWindow: nil))
    }

    func testOtherHookStateFilesAreNotReadAsModels() throws {
        // The hook's path lists share the prefix; only `.model.json` is a record.
        try Data(#"{"model":"claude-opus-5-5"}"#.utf8).write(to: state.appendingPathComponent(".hook-s.json"))
        try Data(#"{"model":"claude-opus-5-5"}"#.utf8).write(to: state.appendingPathComponent(".hook-s.notes.json"))
        try Data(#"{"model":"claude-opus-5-5"}"#.utf8).write(to: state.appendingPathComponent("model.json"))
        XCTAssertNil(SessionModel.read(projectRoot: root, sessionID: nil))
        XCTAssertNil(SessionModel.read(projectRoot: root, sessionID: "s"))
    }

    // MARK: - Which model a call counts for

    func testArgumentThenEnvironmentThenSessionThenDefault() {
        var lookups = 0
        func session(_ value: String?) -> String? { lookups += 1; return value }

        var chosen = SessionModel.choose(argument: "gpt-4o", environment: "claude-opus-5-5", session: session("claude-sonnet-5-5"))
        XCTAssertEqual(chosen.model, "gpt-4o"); XCTAssertEqual(chosen.source, .argument)
        chosen = SessionModel.choose(argument: nil, environment: "claude-opus-5-5", session: session("claude-sonnet-5-5"))
        XCTAssertEqual(chosen.model, "claude-opus-5-5"); XCTAssertEqual(chosen.source, .environment)
        // The session record is not even read while something before it names a model.
        XCTAssertEqual(lookups, 0)
        chosen = SessionModel.choose(argument: nil, environment: nil, session: session("claude-sonnet-5-5"))
        XCTAssertEqual(chosen.model, "claude-sonnet-5-5"); XCTAssertEqual(chosen.source, .session)
        chosen = SessionModel.choose(argument: nil, environment: nil, session: session(nil))
        XCTAssertNil(chosen.model); XCTAssertEqual(chosen.source, .default)
        XCTAssertEqual(lookups, 2)
        // Blank values are absent, not a model named "".
        chosen = SessionModel.choose(argument: "  ", environment: "", session: session("claude-sonnet-5-5"))
        XCTAssertEqual(chosen.model, "claude-sonnet-5-5"); XCTAssertEqual(chosen.source, .session)
        XCTAssertEqual(SessionModel.Source.allValues, ["argument", "environment", "session", "default"])
    }

    func testARecordedSessionModelChoosesItsProfileAndScale() throws {
        SessionModel.record(model: "claude-sonnet-5-5", contextWindow: 1_000_000, at: url("s"))
        let chosen = SessionModel.choose(argument: nil, environment: nil,
                                         session: SessionModel.read(projectRoot: self.root, sessionID: "s")?.model)
        let profile = TokenCountingProfile.resolve(model: chosen.model)
        XCTAssertEqual(profile, .modernClaude)
        XCTAssertEqual(profile.measuredToolTextScale, 1.4)
        XCTAssertEqual(TokenCountingProfile.resolve(model: nil).measuredToolTextScale, 1)
    }

    // MARK: - Claude IDs newer than the list

    func testUnlistedClaudeGenerationsFromFiveCountAsTheCurrentProfile() {
        let current = TokenCountingProfile.resolve(model: "claude-opus-5-5")
        XCTAssertEqual(current, .modernClaude)
        for id in ["claude-opus-6", "claude-sonnet-5-7", "claude-haiku-6-1", "claude-fable-5-3", "claude-mythos-12",
                   "claude-opus-6-20270301", "anthropic/claude-sonnet-5-7[1m]", "us.anthropic.claude-opus-6-v1:0", "Claude-Opus-6"] {
            XCTAssertEqual(TokenCountingProfile.resolve(model: id), current, id)
        }
        // Generation 4 and earlier, other shapes and other vendors are as before.
        for id in ["claude-opus-3-9", "claude-opus-4-9", "claude-sonnet-4-7", "claude-9", "claude-opus", "claude-opus-6-preview",
                   "claude-opus-6-1-2", "claude-nova-6", "claude-opus-0", "claude-opus-05", "claude-opus-6-123",
                   "gpt-9", "openai/claude-opus-6", "xclaude-opus-6"] {
            XCTAssertEqual(TokenCountingProfile.resolve(model: id), .multilingual, id)
        }
        // Listed IDs keep their own answers.
        XCTAssertEqual(TokenCountingProfile.resolve(model: "claude-opus-4-6"), .earlyClaude)
        XCTAssertEqual(TokenCountingProfile.resolve(model: "claude-opus-4-7"), .modernClaude)
        XCTAssertEqual(TokenCountingProfile.resolve(model: "claude-haiku-4-5"), .earlyClaude)
    }

    // MARK: - Receipts across a learned model

    func testAReceiptSurvivesAModelNameWithTheSameProfile() {
        let lanes = DeliveryLanes()
        let first = lanes.resolve(receipt: nil, model: "claude-sonnet-5-5")
        first.memory.markServed(project: "p", path: "a.swift", bodyHash: "h")
        // The same model written another way, and another model counted the same way.
        for model in ["claude-sonnet-5-5[1m]", "claude-opus-5-5", "claude-opus-6"] {
            let next = lanes.resolve(receipt: first.receipt, model: model)
            XCTAssertEqual(next.receipt, first.receipt, model)
            XCTAssertTrue(next.continued, model)
            XCTAssertTrue(next.memory.isUnchanged(project: "p", path: "a.swift", bodyHash: "h"), model)
        }
        // A model counted differently starts over, as does losing the model.
        for model in ["claude-sonnet-4-6", "gpt-4o", nil] {
            let next = lanes.resolve(receipt: first.receipt, model: model)
            XCTAssertNotEqual(next.receipt, first.receipt)
            XCTAssertFalse(next.continued)
            XCTAssertFalse(next.memory.isUnchanged(project: "p", path: "a.swift", bodyHash: "h"))
        }
    }

    func testLearningTheModelMidConversationKeepsTheReceiptOnlyWhenCountingIsUnchanged() {
        let lanes = DeliveryLanes()
        // No model, then an ID this build does not recognize: both count as multilingual.
        let unnamed = lanes.resolve(receipt: nil, model: nil)
        let named = lanes.resolve(receipt: unnamed.receipt, model: "some-new-model")
        XCTAssertEqual(named.receipt, unnamed.receipt)
        XCTAssertTrue(named.continued)
        // From then on the history belongs to that named model.
        XCTAssertFalse(lanes.resolve(receipt: unnamed.receipt, model: "another-new-model").continued)
        XCTAssertTrue(lanes.resolve(receipt: unnamed.receipt, model: "some-new-model").continued)
        XCTAssertTrue(lanes.resolve(receipt: unnamed.receipt, model: nil).continued)
        // No model, then a recognized one: the budget is counted differently, so a new history.
        let before = lanes.resolve(receipt: nil, model: nil)
        let after = lanes.resolve(receipt: before.receipt, model: "claude-sonnet-5-5")
        XCTAssertNotEqual(after.receipt, before.receipt)
        XCTAssertFalse(after.continued)
    }
}

private extension SessionModel.Source {
    static var allValues: [String] { [argument, environment, session, `default`].map(\.rawValue) }
}
#endif
