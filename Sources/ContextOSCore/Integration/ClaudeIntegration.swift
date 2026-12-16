import Foundation

/// Wires ContextOS into Claude Code so it's used **automatically** — the user
/// never opens the app. The mechanism: a marked instruction block in Claude
/// Code's memory file (`~/.claude/CLAUDE.md` globally, or a project `CLAUDE.md`)
/// that tells Claude Code to call ContextOS's tools before exploring files.
public enum ClaudeIntegration {

    static let beginMarker = "<!-- ContextOS:begin -->"
    static let endMarker = "<!-- ContextOS:end -->"

    public static func globalMemoryURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/CLAUDE.md")
    }

    public static func settingsURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json")
    }

    /// Install (idempotently) the ContextOS hooks that run `<contextos> hook`:
    /// `UserPromptSubmit` (inject context + start the mascot eating), `Stop`
    /// (stop the mascot) and the tool events in `RuntimeContract.claudeHookEvents`. Existing settings and other hooks are preserved;
    /// re-running replaces ContextOS's own entries rather than duplicating them.
    @discardableResult
    public static func installPromptHook(at url: URL, contextosBinaryPath: String) throws -> Bool {
        let transaction = SettingsTransaction(home: url.deletingLastPathComponent())
        var snapshot = SettingsSnapshot(transaction: transaction)
        let name = url.lastPathComponent
        var editor = try JSONSettingsEditor(snapshot.read(name), file: name)
        let hook = try ConnectionManager.hookEntry(binary: contextosBinaryPath)
        let hadPrior = editor.data.range(of: Data("contextos".utf8)) != nil
        for registration in RuntimeContract.claudeHookEvents {
            try ConnectionManager.updateHooks(&editor, event: registration.event, insert: hook, expected: nil,
                                              matcher: registration.matcher)
        }
        try transaction.apply([snapshot.change(name, after: editor.data)], agent: "Claude Code", action: "connect")
        return hadPrior
    }

    public static func projectMemoryURL(projectRoot: URL) -> URL {
        projectRoot.appendingPathComponent("CLAUDE.md")
    }

    /// Whether the global auto-use instruction is installed (i.e. Claude Code is
    /// wired to use ContextOS automatically).
    public static func isGloballyInstalled() -> Bool {
        guard let content = try? String(contentsOf: globalMemoryURL(), encoding: .utf8) else { return false }
        return content.contains(beginMarker)
    }

    /// The instruction Claude Code follows. Kept concise and directive so the
    /// model reliably prefers ContextOS over broad file exploration.
    public static func instructionBody() -> String {
        """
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
        """
    }

    private static func markedBlock() -> String {
        "\(beginMarker)\n\(instructionBody())\n\(endMarker)"
    }

    /// Install (or update) the instruction block in `url`, idempotently. Existing
    /// content outside the markers is preserved. Returns whether an existing
    /// block was updated (true) vs. freshly added (false).
    @discardableResult
    public static func installInstruction(at url: URL) throws -> Bool {
        let transaction = SettingsTransaction(home: url.deletingLastPathComponent())
        var snapshot = SettingsSnapshot(transaction: transaction)
        let name = url.lastPathComponent
        let original = try SettingsTransaction.text(snapshot.read(name), file: name)
        let updated = try ConnectionManager.instructionRange(original) != nil
        let changed = try ConnectionManager.settingInstruction(original, to: markedBlock())
        try transaction.apply([snapshot.change(name, after: Data(changed.utf8))], agent: "Instructions", action: "connect")
        return updated
    }

    /// Remove the ContextOS block from `url` (leaving other content intact).
    public static func removeInstruction(at url: URL) throws {
        let transaction = SettingsTransaction(home: url.deletingLastPathComponent())
        var snapshot = SettingsSnapshot(transaction: transaction)
        let name = url.lastPathComponent
        guard let original = try snapshot.read(name) else { return }
        let content = try SettingsTransaction.text(original, file: name)
        let changed = try ConnectionManager.settingInstruction(content, to: nil)
        try transaction.apply([snapshot.change(name, after: Data(changed.utf8))], agent: "Instructions", action: "disconnect")
    }

    /// The command to register the MCP server for **all** projects (user scope).
    public static func mcpAddCommand(mcpBinaryPath: String) -> String {
        "claude mcp add --scope user contextos -- \"\(mcpBinaryPath)\""
    }

    /// Apply the same backed-up settings transaction as the explicit CLI apply.
    /// UI clients use ConnectionManager previews to expose errors and cancellation.
    public static func connect(mcpBinaryPath: String, cliBinaryPath: String) -> Bool {
        let manager = ConnectionManager(mcpBinaryPath: mcpBinaryPath, cliBinaryPath: cliBinaryPath)
        do { try manager.apply(manager.previewConnect(.claudeCode)); return true }
        catch { return false }
    }

    /// Write a project-local `.mcp.json` pointing at the MCP server.
    public static func writeProjectMCPConfig(projectRoot: URL, mcpBinaryPath: String) throws {
        try AgentIntegration.mergeMCPJSON(at: projectRoot.appendingPathComponent(".mcp.json"), mcpBinaryPath: mcpBinaryPath)
    }
}
