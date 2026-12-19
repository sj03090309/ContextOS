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
        // Its own record wins even when it is the oldest, while its hooks keep it fresh.
        try setModified("mine", now.addingTimeInterval(-90 * 60))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "mine", now: now)?.model, "claude-sonnet-5-5")
        // An unknown or missing session ID falls back to the most recent record.
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "unknown", now: now)?.model, "claude-haiku-5-5")
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: nil, now: now)?.model, "claude-haiku-5-5")
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "", now: now)?.model, "claude-haiku-5-5")
        try setModified("older", now.addingTimeInterval(-10))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: nil, now: now)?.model, "claude-opus-5-5")
    }

    func testItsOwnRecordLeftUnrenewedIsOnlyOneOfTheRecentOnes() throws {
        // After `/clear` the server keeps the ID it started with, but hooks
        // write the new session's file: the old one stops being renewed.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        SessionModel.record(model: "claude-sonnet-5-5", contextWindow: nil, at: url("before-clear"))
        SessionModel.record(model: "claude-opus-5-5", contextWindow: nil, at: url("after-clear"))
        try setModified("after-clear", now.addingTimeInterval(-60))
        try setModified("before-clear", now.addingTimeInterval(-(2 * SessionModel.refreshAfter - 60)))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "before-clear", now: now)?.model, "claude-sonnet-5-5")
        try setModified("before-clear", now.addingTimeInterval(-(2 * SessionModel.refreshAfter + 60)))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "before-clear", now: now)?.model, "claude-opus-5-5")
        // With no newer record it is still the most recent one, up to twelve hours.
        try FileManager.default.removeItem(at: url("after-clear"))
        XCTAssertEqual(SessionModel.read(projectRoot: root, sessionID: "before-clear", now: now)?.model, "claude-sonnet-5-5")
        try setModified("before-clear", now.addingTimeInterval(-(SessionModel.maximumAge + 60)))
        XCTAssertNil(SessionModel.read(projectRoot: root, sessionID: "before-clear", now: now))
    }

    // MARK: - Hook events

    private func makeProject(under parent: URL, indexed: Bool = true) throws -> URL {
        let project = parent.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project.appendingPathComponent("backend/app/api"), withIntermediateDirectories: true)
        try Data().write(to: project.appendingPathComponent("pyproject.toml"))
        if indexed { try FileManager.default.createDirectory(at: project.appendingPathComponent(".contextos"), withIntermediateDirectories: true) }
        return project
    }

    private func recorded(_ project: URL, _ sessionID: String) -> String? {
        SessionModel.read(projectRoot: project, sessionID: sessionID)?.model
    }

    func testHookEventFromASubfolderIsRecordedInTheProjectAboveIt() throws {
        let project = try makeProject(under: root)
        let home = root.appendingPathComponent("no-such-home")
        // As after `cd backend/app/api`: the event's cwd is not the project root.
        for (session, cwd) in [("root", ""), ("sub", "backend"), ("deep", "backend/app/api")] {
            let event: [String: Any] = ["hook_event_name": "Stop", "session_id": session, "model": "claude-opus-5-5",
                                        "cwd": project.appendingPathComponent(cwd).path,
                                        "context_window": ["context_window_size": 1_000_000]]
            XCTAssertTrue(SessionModel.record(hookInput: event, home: home), cwd)
            XCTAssertEqual(SessionModel.read(projectRoot: project, sessionID: session),
                           SessionModel(model: "claude-opus-5-5", contextWindow: 1_000_000), cwd)
        }
        // Nothing was created on the way up, and an event without a model writes nothing.
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("backend/.contextos").path))
        XCTAssertFalse(SessionModel.record(hookInput: ["session_id": "none", "cwd": project.path], home: home))
        // The nearest indexed project wins over one further up.
        let inner = project.appendingPathComponent("backend")
        try Data().write(to: inner.appendingPathComponent("package.json"))
        try FileManager.default.createDirectory(at: inner.appendingPathComponent(".contextos"), withIntermediateDirectories: true)
        XCTAssertEqual(SessionModel.projectRoot(containing: inner.appendingPathComponent("app/api"), home: home)?.path,
                       inner.standardizedFileURL.path)
        XCTAssertEqual(SessionModel.projectRoot(containing: project, home: home)?.path, project.standardizedFileURL.path)
    }

    func testHookEventFindsNoProjectInHomeAboveItOrThroughALink() throws {
        let event: [String: Any] = ["session_id": "s", "model": "claude-opus-5-5"]
        func record(cwd: URL, home: URL) -> Bool {
            SessionModel.record(hookInput: event.merging(["cwd": cwd.path] as [String: Any]) { $1 }, home: home)
        }
        // A project that was never indexed gets no folder made for it. (Outside
        // `root`, which has a `.contextos` of its own above everything else here.)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("session-model-bare-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        let bare = try makeProject(under: outside, indexed: false)
        XCTAssertFalse(record(cwd: bare.appendingPathComponent("backend"), home: root.appendingPathComponent("no-such-home")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bare.appendingPathComponent(".contextos").path))

        // The home folder is never the project, even indexed and with a marker,
        // and the search does not go above it.
        let home = try makeProject(under: root.appendingPathComponent("users"))
        XCTAssertFalse(record(cwd: home, home: home))
        XCTAssertFalse(record(cwd: home.appendingPathComponent("backend/app"), home: home))
        XCTAssertNil(recorded(home, "s"))
        XCTAssertNil(SessionModel.projectRoot(containing: URL(fileURLWithPath: "/"), home: home))

        // Only so many folders up.
        let project = try makeProject(under: root.appendingPathComponent("deep"))
        var folder = project
        for level in 0..<(SessionModel.maximumAncestors + 1) { folder.appendPathComponent("d\(level)") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertNil(SessionModel.projectRoot(containing: folder, home: root.appendingPathComponent("no-such-home")))
        XCTAssertEqual(SessionModel.projectRoot(containing: folder.deletingLastPathComponent(),
                                                home: root.appendingPathComponent("no-such-home"))?.path,
                       project.standardizedFileURL.path)

        // A linked `.contextos` is not a project's own: the search passes it by.
        let outer = try makeProject(under: root.appendingPathComponent("linked"))
        let inner = outer.appendingPathComponent("backend")
        try Data().write(to: inner.appendingPathComponent("package.json"))
        try FileManager.default.createSymbolicLink(at: inner.appendingPathComponent(".contextos"), withDestinationURL: state)
        XCTAssertTrue(record(cwd: inner.appendingPathComponent("app"), home: root.appendingPathComponent("no-such-home")))
        XCTAssertEqual(recorded(outer, "s"), "claude-opus-5-5")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), [])
    }

    func testAnotherCheckoutInsideAnIndexedProjectIsNotThatProject() throws {
        // What the hooks that answer with paths and code ask: the index above a
        // worktree, a submodule or a clone lists the outer checkout's files.
        let home = root.appendingPathComponent("no-such-home")
        func project(_ folder: URL) -> String? {
            SessionModel.projectRoot(containing: folder, home: home, stoppingAtRepository: true)?.path
        }
        let outer = try makeProject(under: root.appendingPathComponent("outer"))
        XCTAssertEqual(project(outer), outer.standardizedFileURL.path)
        XCTAssertEqual(project(outer.appendingPathComponent("backend/app/api")), outer.standardizedFileURL.path)

        // A linked worktree (`.git` is a file), as Claude Code makes them.
        let worktree = outer.appendingPathComponent(".claude/worktrees/feature")
        try FileManager.default.createDirectory(at: worktree.appendingPathComponent("backend/app"), withIntermediateDirectories: true)
        try "gitdir: /nowhere/.git/worktrees/feature\n".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        XCTAssertNil(project(worktree))
        XCTAssertNil(project(worktree.appendingPathComponent("backend/app")))
        // A clone (`.git` is a folder).
        let clone = outer.appendingPathComponent("vendor/library")
        try FileManager.default.createDirectory(at: clone.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: clone.appendingPathComponent("src"), withIntermediateDirectories: true)
        XCTAssertNil(project(clone.appendingPathComponent("src")))
        // A plain folder beside them still belongs to the outer project.
        XCTAssertEqual(project(outer.appendingPathComponent("vendor")), outer.standardizedFileURL.path)

        // Indexed itself, the inner checkout is its own project, from below too.
        try FileManager.default.createDirectory(at: worktree.appendingPathComponent(".contextos"), withIntermediateDirectories: true)
        XCTAssertEqual(project(worktree), worktree.standardizedFileURL.path)
        XCTAssertEqual(project(worktree.appendingPathComponent("backend/app")), worktree.standardizedFileURL.path)
        // A repository root that is indexed is found before its `.git` is looked at.
        try FileManager.default.createDirectory(at: outer.appendingPathComponent(".git"), withIntermediateDirectories: true)
        XCTAssertEqual(project(outer.appendingPathComponent("backend")), outer.standardizedFileURL.path)

        // The model record keeps its own rule: the nearest indexed folder.
        XCTAssertEqual(SessionModel.projectRoot(containing: clone.appendingPathComponent("src"), home: home)?.path,
                       outer.standardizedFileURL.path)
    }

    func testSubagentEventsAreNotRecorded() throws {
        let project = try makeProject(under: root)
        let home = root.appendingPathComponent("no-such-home")
        var event: [String: Any] = ["hook_event_name": "PreToolUse", "session_id": "s", "model": "claude-opus-5-5", "cwd": project.path]
        XCTAssertTrue(SessionModel.record(hookInput: event, home: home))
        // A subagent on another model must not replace the session's record.
        event["model"] = "claude-haiku-5-5"
        event["agent_id"] = "agent-7f3a"
        XCTAssertFalse(SessionModel.record(hookInput: event, home: home))
        XCTAssertEqual(recorded(project, "s"), "claude-opus-5-5")
        // An empty or null `agent_id` is the main session.
        event["agent_id"] = ""
        XCTAssertTrue(SessionModel.record(hookInput: event, home: home))
        event["model"] = "claude-sonnet-5-5"
        event["agent_id"] = NSNull()
        XCTAssertTrue(SessionModel.record(hookInput: event, home: home))
        XCTAssertEqual(recorded(project, "s"), "claude-sonnet-5-5")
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
