import XCTest
import Foundation
@testable import ContextOSCore

/// The marked blocks earlier releases wrote into `~/.claude/CLAUDE.md` and
/// `~/.codex/AGENTS.md`, byte for byte, and a home left the way those
/// releases left it. Nothing in the product writes these any more.
enum RetiredInstruction {
    /// Until 2026-07-10.
    static let block449 = """
    <!-- ContextOS:begin -->
    ## ContextOS — 컨텍스트 최적화 (자동)

    이 환경에는 `contextos` MCP 서버가 연결되어 있습니다. 코드베이스에서 어떤
    작업을 이해하거나 수정하기 위해 **여러 파일을 읽어야 할 때, 파일을 직접
    탐색하기 전에 먼저 ContextOS를 사용하세요.**

    - 관련 파일만 빠르게 찾으려면 `get_relevant_context`(경로+이유) 또는
      `read_optimized`(관련 함수만 잘라낸 내용)를 호출하세요.
    - 프로젝트 전체를 넓게 grep/read 하지 말고, ContextOS가 고른 파일부터 보세요.
      토큰을 크게 아낄 수 있습니다.
    - 프로젝트 규칙은 `get_project_rules`, 새 세션 시작 시 현재 상태 파악은
      `restore_session`을 사용하세요.
    <!-- ContextOS:end -->
    """
    /// 2026-07-10 to 2026-12-07; still in homes connected before receipts existed.
    static let block616 = """
    <!-- ContextOS:begin -->
    ## ContextOS — 컨텍스트 최적화 (필수)

    이 환경에는 `contextos` MCP 서버가 연결되어 있습니다. **이 지시는 선택이
    아니라 필수입니다. 아래 규칙을 반드시 따르세요.**

    - 코드베이스를 이해하거나 수정하기 위해 파일을 봐야 할 때는, 직접
      탐색하기 **전에 반드시 먼저** ContextOS를 호출해야 합니다. 관련 파일을
      찾으려면 `get_relevant_context`(경로+이유), 관련 함수만 잘라낸 내용이
      필요하면 `read_optimized`를 사용하세요.
    - ContextOS를 거치지 않고 프로젝트 전체를 넓게 `grep`/`read`/`glob`로
      탐색하는 것은 **금지**입니다. 항상 ContextOS가 고른 파일부터 보세요.
      이렇게 해야 토큰을 크게 아낄 수 있습니다.
    - 예외: ContextOS가 결과를 주지 못하거나 인덱싱되지 않은 경로일 때만 직접
      탐색으로 넘어가되, 그 사실을 짧게 밝히세요.
    - 프로젝트 규칙은 `get_project_rules`, 새 세션 시작 시 현재 상태 파악은
      `restore_session`을 사용하세요.
    <!-- ContextOS:end -->
    """
    /// 2026-12-07 until connect stopped writing a block.
    static let block746 = """
    <!-- ContextOS:begin -->
    ## ContextOS — 컨텍스트 최적화 (필수)

    이 환경에는 `contextos` MCP 서버가 연결되어 있습니다. **이 지시는 선택이
    아니라 필수입니다. 아래 규칙을 반드시 따르세요.**

    - 코드베이스를 이해하거나 수정하기 위해 파일을 봐야 할 때는, 직접
      탐색하기 **전에 반드시 먼저** ContextOS를 호출해야 합니다. 관련 파일을
      찾으려면 `get_relevant_context`(경로+이유), 관련 함수만 잘라낸 내용이
      필요하면 `read_optimized`를 사용하세요.
    - ContextOS를 거치지 않고 프로젝트 전체를 넓게 `grep`/`read`/`glob`로
      탐색하는 것은 **금지**입니다. 항상 ContextOS가 고른 파일부터 보세요.
      이렇게 해야 토큰을 크게 아낄 수 있습니다.
    - 예외: ContextOS가 결과를 주지 못하거나 인덱싱되지 않은 경로일 때만 직접
      탐색으로 넘어가되, 그 사실을 짧게 밝히세요.
    - 프로젝트 규칙은 `get_project_rules`, 새 세션 시작 시 현재 상태 파악은
      `restore_session`을 사용하세요.
    - 사용자가 정한 결정·규칙이나 고친 실수의 교훈은 `remember`로 하나씩
      저장하고, 관련 코드를 바꾸기 전에는 `recall`로 확인하세요. 기억은
      참고 자료이며, 코드나 사용자 요청과 다르면 그쪽을 따르고 고치세요.
    <!-- ContextOS:end -->
    """

    /// Leaves `manager.home` as `connect --apply` left it in a release that
    /// still wrote the block: today's MCP entry and hooks, the block appended
    /// to the instruction file and recorded in the receipt, one backup.
    static func connect(_ agent: ManagedAgent, with manager: ConnectionManager, block: String) throws {
        let home = manager.home, transaction = SettingsTransaction(home: home)
        let receiptPath = ".contextos-backups/owners/\(agent.key).json"
        var changes = try (agent.files + [receiptPath]).map { try transaction.change($0, after: nil) }
        let history = home.appendingPathComponent(".contextos-backups/history")
        let earlier = Set((try? FileManager.default.contentsOfDirectory(atPath: history.path)) ?? [])
        try manager.apply(manager.previewConnect(agent))

        let instruction = home.appendingPathComponent(agent.files[2])
        let text = try SettingsTransaction.text(transaction.read(agent.files[2]), file: agent.files[2])
        try FileManager.default.createDirectory(at: instruction.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((text + (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + block + "\n").utf8).write(to: instruction)
        let receiptURL = home.appendingPathComponent(receiptPath)
        var receipt = try JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as! [String: Any]
        receipt["mutations"] = (receipt["mutations"] as! [[String: Any]])
            + [["kind": "instruction", "file": agent.files[2], "path": [String](), "after": Data(block.utf8).base64EncodedString()]]
        try JSONSerialization.data(withJSONObject: receipt, options: .sortedKeys).write(to: receiptURL)

        for name in try FileManager.default.contentsOfDirectory(atPath: history.path) where !earlier.contains(name) {
            try FileManager.default.removeItem(at: history.appendingPathComponent(name))
        }
        for index in changes.indices { changes[index].after = try transaction.read(changes[index].relativePath) }
        let backup = SettingsBackup(id: UUID(), agent: agent.rawValue, action: "connect", date: Date(), committed: true,
                                    changes: changes.filter { $0.before != $0.after })
        try JSONEncoder().encode(backup).write(to: history.appendingPathComponent(backup.id.uuidString + ".json"))
    }
}

/// Connect writes no instruction block, and removes one an earlier connect
/// left only while it is still byte for byte what ContextOS wrote.
final class SafeConnectionInstructionTests: XCTestCase {
    private var home: URL!
    private var manager: ConnectionManager { ConnectionManager(home: home, mcpBinaryPath: "/audit/contextos-mcp", cliBinaryPath: "/audit/contextos") }
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-instruction-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }
    @discardableResult private func write(_ path: String, _ text: String) throws -> URL {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }
    /// Bytes, not `String`: Swift calls a composed and a decomposed spelling equal.
    private func bytes(_ path: String) throws -> Data { try Data(contentsOf: home.appendingPathComponent(path)) }
    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: home.appendingPathComponent(path).path) }
    private func recordedKinds(_ agent: ManagedAgent) throws -> [String] {
        let receipt = try JSONSerialization.jsonObject(with: bytes(".contextos-backups/owners/\(agent.key).json")) as! [String: Any]
        return (receipt["mutations"] as! [[String: Any]]).compactMap { $0["kind"] as? String }
    }
    private func leftover(_ agent: ManagedAgent) -> Bool { ConnectionManager.hasLeftoverInstruction(agent, home: home) }

    /// The user's own text around the block: decomposed Korean, CRLF, a tab
    /// and trailing spaces, none of which a rewrite may normalize.
    private let userText = "# 내 규칙\n" + "한글 자모".decomposedStringWithCanonicalMapping + "\r\n\tkeep  \n"

    func testFreshConnectWritesNoInstructionFile() throws {
        for agent in ManagedAgent.allCases {
            let preview = try manager.previewConnect(agent)
            XCTAssertFalse(preview.files.contains(agent.files[2]))
            try manager.apply(preview)
            XCTAssertFalse(exists(agent.files[2]), "\(agent.rawValue): the instruction file is not created")
            XCTAssertFalse(try recordedKinds(agent).contains("instruction"))
            XCTAssertFalse(try manager.previewConnect(agent).hasChanges)
            XCTAssertFalse(leftover(agent))
            try manager.apply(manager.previewDisconnect(agent))
            XCTAssertFalse(exists(agent.files[2]))
        }
    }

    func testFreshConnectLeavesTheUsersInstructionFileUntouched() throws {
        for agent in ManagedAgent.allCases {
            try write(agent.files[2], userText)
            let preview = try manager.previewConnect(agent)
            XCTAssertFalse(preview.files.contains(agent.files[2]))
            XCTAssertFalse(preview.warnings.contains { $0.contains("블록") })
            try manager.apply(preview)
            XCTAssertEqual(try bytes(agent.files[2]), Data(userText.utf8))
            try manager.apply(manager.previewDisconnect(agent))
            XCTAssertEqual(try bytes(agent.files[2]), Data(userText.utf8))
        }
    }

    func testReconnectRemovesExactlyTheBlockAnEarlierConnectRecorded() throws {
        for agent in ManagedAgent.allCases {
            let file = agent.files[2], name = (file as NSString).lastPathComponent
            try write(file, userText)
            try RetiredInstruction.connect(agent, with: manager, block: RetiredInstruction.block746)
            // The user kept writing below the block afterwards.
            let after = "## added later\r\n"
            try write(file, String(data: try bytes(file), encoding: .utf8)! + after)
            XCTAssertNotNil(try bytes(file).range(of: Data("ContextOS:begin".utf8)))
            XCTAssertTrue(leftover(agent))
            let connected = try bytes(file)

            let preview = try manager.previewConnect(agent)
            XCTAssertTrue(preview.files.contains(file), "the removal is shown as a change")
            XCTAssertTrue(preview.warnings.contains { $0.contains(name) && $0.contains("지워요") })
            XCTAssertEqual(try bytes(file), connected, "a preview writes nothing")
            try manager.apply(preview)
            XCTAssertEqual(try bytes(file), Data((userText + after).utf8))
            XCTAssertFalse(try recordedKinds(agent).contains("instruction"))
            XCTAssertFalse(leftover(agent))

            let again = try manager.previewConnect(agent)
            XCTAssertFalse(again.hasChanges)
            XCTAssertTrue(again.warnings.filter { $0.contains("블록") }.isEmpty)
            try manager.apply(manager.previewDisconnect(agent))
            XCTAssertEqual(try bytes(file), Data((userText + after).utf8))
        }
    }

    /// This Mac's `~/.codex/AGENTS.md`: the 616-character block appended
    /// after a blank line by a release that kept no receipt.
    func testShippedBlocksAreRemovedWithoutAReceipt() throws {
        for block in [RetiredInstruction.block449, RetiredInstruction.block616, RetiredInstruction.block746] {
            try write(".codex/config.toml", "model = \"fixture\"\n")
            try write(".codex/AGENTS.md", userText + "\n" + block + "\n")
            XCTAssertFalse(exists(".contextos-backups/owners/codex.json"))
            XCTAssertTrue(leftover(.codex))
            let preview = try manager.previewConnect(.codex)
            XCTAssertTrue(preview.files.contains(".codex/AGENTS.md"))
            try manager.apply(preview)
            XCTAssertEqual(try bytes(".codex/AGENTS.md"), Data((userText + "\n").utf8))
            XCTAssertFalse(leftover(.codex))
            XCTAssertFalse(try manager.previewConnect(.codex).hasChanges)
            try manager.apply(manager.previewDisconnect(.codex))
            try FileManager.default.removeItem(at: home.appendingPathComponent(".contextos-backups"))
        }
        // A file that held nothing else is left empty, not deleted.
        try write(".claude/CLAUDE.md", RetiredInstruction.block616 + "\n")
        try manager.apply(manager.previewConnect(.claudeCode))
        XCTAssertEqual(try bytes(".claude/CLAUDE.md"), Data())
    }

    func testOnlyBytesContextOSWroteCountAsItsBlock() throws {
        let blocks = [RetiredInstruction.block449, RetiredInstruction.block616, RetiredInstruction.block746]
        XCTAssertEqual(blocks.map(\.count), [449, 616, 746])
        for block in blocks {
            XCTAssertTrue(ConnectionManager.ownsInstruction(block[...], recorded: nil))
            XCTAssertFalse(ConnectionManager.ownsInstruction(block.replacingOccurrences(of: "MCP 서버", with: "MCP server")[...], recorded: nil))
            XCTAssertFalse(ConnectionManager.ownsInstruction((block + "\n")[...], recorded: nil))
        }
        // A wording no release shipped is owned only through its receipt.
        let other = "<!-- ContextOS:begin -->\nan interim build's wording\n<!-- ContextOS:end -->"
        XCTAssertFalse(ConnectionManager.ownsInstruction(other[...], recorded: nil))
        XCTAssertTrue(ConnectionManager.ownsInstruction(other[...], recorded: Data(other.utf8)))
        XCTAssertEqual(ConnectionManager.instructionLeftover("a\n" + other + "\nb\n", recorded: Data(other.utf8)), .owned(cleaned: "a\nb\n"))
        XCTAssertEqual(ConnectionManager.instructionLeftover("a\n" + other + "\nb\n", recorded: nil), .foreign)
        XCTAssertEqual(ConnectionManager.instructionLeftover("a\nb\n", recorded: Data(other.utf8)), .absent)
        // Only the line break written after the block goes with it.
        XCTAssertEqual(try ConnectionManager.removingInstruction("a\n\n" + other + "\n\nb"), "a\n\n\nb")
        XCTAssertEqual(try ConnectionManager.removingInstruction("a" + other + "\r\nb"), "a\r\nb")
        XCTAssertEqual(try ConnectionManager.removingInstruction(other), "")
    }

    /// An edited block is the user's text: connect neither rewrites it nor
    /// stops over it, and disconnect still refuses to delete it.
    func testEditedBlockIsLeftAloneAndStillBlocksDisconnect() throws {
        try write(".claude/CLAUDE.md", userText)
        try RetiredInstruction.connect(.claudeCode, with: manager, block: RetiredInstruction.block746)
        let edited = String(data: try bytes(".claude/CLAUDE.md"), encoding: .utf8)!
            .replacingOccurrences(of: "**금지**입니다", with: "권장하지 않습니다")
        try write(".claude/CLAUDE.md", edited)
        XCTAssertFalse(leftover(.claudeCode), "applying again would not remove it, so it is not asked for")

        let preview = try manager.previewConnect(.claudeCode)
        XCTAssertFalse(preview.files.contains(".claude/CLAUDE.md"))
        XCTAssertTrue(preview.warnings.contains { $0.contains("CLAUDE.md") && $0.contains("손대지 않았어요") })
        try manager.apply(preview)
        XCTAssertEqual(try bytes(".claude/CLAUDE.md"), Data(edited.utf8))
        XCTAssertTrue(try recordedKinds(.claudeCode).contains("instruction"))
        let again = try manager.previewConnect(.claudeCode)
        XCTAssertFalse(again.hasChanges)
        XCTAssertTrue(again.warnings.contains { $0.contains("손대지 않았어요") })
        XCTAssertThrowsError(try manager.previewDisconnect(.claudeCode)) { error in
            XCTAssertEqual(error as? SettingsSafetyError, .conflict("CLAUDE.md"))
        }
        XCTAssertEqual(try bytes(".claude/CLAUDE.md"), Data(edited.utf8))

        // Once the user deletes it, the record goes and disconnect works.
        try write(".claude/CLAUDE.md", userText)
        try manager.apply(manager.previewConnect(.claudeCode))
        XCTAssertFalse(try recordedKinds(.claudeCode).contains("instruction"))
        try manager.apply(manager.previewDisconnect(.claudeCode))
        XCTAssertEqual(try bytes(".claude/CLAUDE.md"), Data(userText.utf8))
    }

    /// Markers that do not pair up, or a block no release wrote and no
    /// receipt records, are not connect's to touch and no reason to stop.
    func testUnknownOrBrokenMarkersDoNotStopConnect() throws {
        for text in ["notes\n<!-- ContextOS:begin -->\nmine, never closed\n",
                     "<!-- ContextOS:begin -->\nmy own wording\n<!-- ContextOS:end -->\n"] {
            try write(".claude/CLAUDE.md", text)
            let preview = try manager.previewConnect(.claudeCode)
            XCTAssertFalse(preview.files.contains(".claude/CLAUDE.md"))
            XCTAssertTrue(preview.warnings.contains { $0.contains("손대지 않았어요") })
            try manager.apply(preview)
            XCTAssertEqual(try bytes(".claude/CLAUDE.md"), Data(text.utf8))
            XCTAssertFalse(try recordedKinds(.claudeCode).contains("instruction"))
            XCTAssertFalse(leftover(.claudeCode))
            try manager.apply(manager.previewDisconnect(.claudeCode))
            XCTAssertEqual(try bytes(".claude/CLAUDE.md"), Data(text.utf8))
        }
    }

    /// A linked instruction file used to stop connect, which had to write it.
    func testLinkedInstructionFileIsNotReadAndDoesNotStopConnect() throws {
        let target = try write("dotfiles/CLAUDE.md", userText + RetiredInstruction.block746 + "\n")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".claude/CLAUDE.md"), withDestinationURL: target)
        let preview = try manager.previewConnect(.claudeCode)
        XCTAssertFalse(preview.files.contains(".claude/CLAUDE.md"))
        XCTAssertTrue(preview.warnings.isEmpty)
        try manager.apply(preview)
        XCTAssertEqual(try bytes("dotfiles/CLAUDE.md"), Data((userText + RetiredInstruction.block746 + "\n").utf8))
        XCTAssertFalse(leftover(.claudeCode))
        try manager.apply(manager.previewDisconnect(.claudeCode))

        // With a block on record, the preview says it could not look.
        try FileManager.default.removeItem(at: home.appendingPathComponent(".claude/CLAUDE.md"))
        try RetiredInstruction.connect(.claudeCode, with: manager, block: RetiredInstruction.block746)
        try FileManager.default.removeItem(at: home.appendingPathComponent(".claude/CLAUDE.md"))
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".claude/CLAUDE.md"), withDestinationURL: target)
        let recorded = try manager.previewConnect(.claudeCode)
        XCTAssertTrue(recorded.warnings.contains { $0.contains("확인하지 못했어요") })
        try manager.apply(recorded)
        XCTAssertTrue(try recordedKinds(.claudeCode).contains("instruction"))
        XCTAssertThrowsError(try manager.previewDisconnect(.claudeCode))
    }

    func testAByteOrderMarkAtTheStartOfTheFileStays() throws {
        let marked = "\u{FEFF}" + userText
        XCTAssertEqual(Array(Data(marked.utf8).prefix(3)), [0xEF, 0xBB, 0xBF])
        // Connect removing a shipped block.
        try write(".claude/CLAUDE.md", marked + RetiredInstruction.block746 + "\n")
        try manager.apply(manager.previewConnect(.claudeCode))
        XCTAssertEqual(try bytes(".claude/CLAUDE.md"), Data(marked.utf8))
        // Disconnect removing a recorded one.
        try RetiredInstruction.connect(.codex, with: manager, block: RetiredInstruction.block616)
        try write(".codex/AGENTS.md", marked + RetiredInstruction.block616 + "\n")
        try manager.apply(manager.previewDisconnect(.codex))
        XCTAssertEqual(try bytes(".codex/AGENTS.md"), Data(marked.utf8))
        // The project file's own removal.
        let project = try write("project/CLAUDE.md", marked + RetiredInstruction.block449 + "\n")
        try ClaudeIntegration.removeInstruction(at: project)
        XCTAssertEqual(try bytes("project/CLAUDE.md"), Data(marked.utf8))
    }

    func testDisconnectRemovesExactlyARecordedBlockAndNeverCreatesTheFile() throws {
        try write(".codex/AGENTS.md", userText)
        try RetiredInstruction.connect(.codex, with: manager, block: RetiredInstruction.block616)
        try manager.apply(manager.previewDisconnect(.codex))
        XCTAssertEqual(try bytes(".codex/AGENTS.md"), Data(userText.utf8))

        // The user deleted the whole file after an earlier connect.
        try RetiredInstruction.connect(.codex, with: manager, block: RetiredInstruction.block616)
        try FileManager.default.removeItem(at: home.appendingPathComponent(".codex/AGENTS.md"))
        let preview = try manager.previewDisconnect(.codex)
        XCTAssertFalse(preview.files.contains(".codex/AGENTS.md"))
        try manager.apply(preview)
        XCTAssertFalse(exists(".codex/AGENTS.md"))
    }

    /// A backup an earlier release took restores as before, and the removal
    /// is itself backed up: restoring puts the block back byte for byte.
    func testEarlierBackupAndTheRemovalBothRestoreByteExactly() throws {
        let originals = [".claude.json": "{\n  \"user_key\"  : \"keep\"\n}\n", ".claude/settings.json": "{\"other\":true}\n",
                         ".claude/CLAUDE.md": userText]
        for (path, text) in originals { try write(path, text) }
        try RetiredInstruction.connect(.claudeCode, with: manager, block: RetiredInstruction.block746)
        let connected = try Dictionary(uniqueKeysWithValues: (originals.keys + [".contextos-backups/owners/claude.json"]).map { ($0, try bytes($0)) })
        XCTAssertTrue(leftover(.claudeCode))

        let restore = try manager.previewRestore(.claudeCode)
        XCTAssertEqual(Set(restore.files), Set(originals.keys))
        try manager.apply(restore)
        for (path, text) in originals { XCTAssertEqual(try bytes(path), Data(text.utf8), path) }
        XCTAssertFalse(exists(".contextos-backups/owners/claude.json"))

        // Back to the connected state, then let today's connect remove the block.
        for (path, data) in connected { try data.write(to: home.appendingPathComponent(path)) }
        try manager.apply(manager.previewConnect(.claudeCode))
        XCTAssertEqual(try bytes(".claude/CLAUDE.md"), Data(userText.utf8))
        XCTAssertFalse(leftover(.claudeCode))
        let undo = try manager.previewRestore(.claudeCode)
        XCTAssertEqual(undo.files, [".claude/CLAUDE.md"])
        try manager.apply(undo)
        for (path, data) in connected { XCTAssertEqual(try bytes(path), data, path) }
        XCTAssertTrue(leftover(.claudeCode))
    }

    func testDetectorReportsABlockThatApplyingAgainWouldRemove() throws {
        func found(_ name: String) -> Bool? { AgentDetector.detect(home: home).first { $0.name == name }?.leftoverInstruction }
        try write(".claude/CLAUDE.md", userText)
        try write(".codex/AGENTS.md", userText)
        XCTAssertEqual(found("Claude Code"), false)
        XCTAssertEqual(found("Codex"), false)
        try write(".claude/CLAUDE.md", userText + RetiredInstruction.block746 + "\n")
        try write(".codex/AGENTS.md", userText + "\n" + RetiredInstruction.block616 + "\n")
        XCTAssertEqual(found("Claude Code"), true)
        XCTAssertEqual(found("Codex"), true)
        try write(".codex/AGENTS.md", userText + RetiredInstruction.block616.replacingOccurrences(of: "필수", with: "선택") + "\n")
        XCTAssertEqual(found("Codex"), false, "an edited block is not one applying again removes")
        // A record connect itself refuses: applying again would do nothing.
        try write(".contextos-backups/owners/claude.json", "{\"version\":1,\"agent\":\"Claude Code\",\"mutations\":[]}")
        XCTAssertEqual(found("Claude Code"), false)
    }
}
