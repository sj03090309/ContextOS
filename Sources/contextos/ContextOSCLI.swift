import ArgumentParser
import ContextOSCore
import Foundation
import Darwin

@main
struct ContextOS: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "contextos",
        abstract: "Local context manager for Claude Code and Codex.",
        version: ContextOSVersion.current,
        subcommands: [Connect.self, Disconnect.self, RestoreSettings.self, SlimCommand.self, Context.self, Watch.self, Hook.self, Usage.self, Doctor.self, Contract.self,
                      IndexBuild.self],
        defaultSubcommand: Connect.self
    )
}

/// The file this process runs from. `CommandLine.arguments[0]` is only what
/// the caller typed: run through `PATH` it is a bare `contextos`, which as a
/// path means a file of that name in the current folder — and `connect` then
/// offered to register whatever a cloned project had put there.
func runningExecutable() throws -> URL {
    if let url = Bundle.main.executableURL { return url }
    let typed = CommandLine.arguments[0]
    guard typed.contains("/") || typed.contains("\\") else {
        throw ValidationError("실행 중인 ContextOS 파일의 위치를 알 수 없습니다. 전체 경로로 실행해 주세요.")
    }
    return URL(fileURLWithPath: typed)
}

/// Does not register MCP, read agent settings or index a project.
struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check this installation and shared CLI/MCP versions without changing settings.")
    @Flag(help: "Print a machine-readable installation report.") var json = false

    func run() throws {
        let report = RuntimeDoctor.inspect(executable: try runningExecutable())
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(report))
            FileHandle.standardOutput.write(Data([0x0A]))
        } else {
            print("ContextOS \(report.version) · \(report.platform.rawValue)")
            for check in report.checks { print("\(check.passed ? "✓" : "✗") \(check.detail)") }
            print("AI 도구에서 ContextOS 목록과 실제 호출을 확인해야 연결 확인이 완료됩니다.")
        }
        if !report.readyToConnect { throw ExitCode.failure }
    }
}

struct Contract: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Print the shared version, CLI commands and MCP tool contract as JSON.")
    func run() throws {
        FileHandle.standardOutput.write(try RuntimeContract.jsonData())
        FileHandle.standardOutput.write(Data([0x0A]))
    }
}

// MARK: - contextos connect

/// Preview first; only --apply changes the selected tool's settings.
struct Connect: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Preview safe Claude Code / Codex connection settings.")
    @Option(help: "Claude Code or Codex. Omit to preview detected tools.") var agent: String?
    @Flag(help: "Apply the reviewed settings, with a private local backup.") var apply = false

    func run() throws {
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        // A hook registered as `contextos` + `args: ["hook"]` reaches here as a bare
        // `contextos` when Claude Code ignores or drops `args`. Serve the hook
        // instead of failing the turn or printing a preview into the conversation.
        if agent == nil, !apply, let input = Hook.pipedHookInput() {
            Hook.handle(input)
            return
        }
        let manager = try Self.manager()
        let names = agent.map { [$0] } ?? AgentDetector.detect(home: manager.home).map(\.name)
        let agents = names.compactMap(ManagedAgent.init(rawValue:))
        guard !agents.isEmpty else { throw ValidationError("Claude Code 또는 Codex를 지정하거나 먼저 설치해 주세요.") }
        // What the settings will run, so a wrong copy is seen before --apply.
        print("등록할 실행 파일: \(manager.cliBinaryPath)")
        for selected in agents {
            try Self.present(manager.previewConnect(selected), manager: manager, apply: apply)
        }
        #else
        try RuntimeSupport.require(.settingsChanges)
        #endif
    }

    #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
    static func manager() throws -> ConnectionManager {
        guard let binaries = RuntimeBinaries.resolve(executable: try runningExecutable()) else {
            throw ValidationError("ContextOS 실행 파일을 찾지 못했습니다. 앱 또는 Release 빌드 폴더에서 실행해 주세요.")
        }
        return ConnectionManager(mcpBinaryPath: binaries.mcp.path, cliBinaryPath: binaries.cli.path)
    }

    static func present(_ preview: ConnectionPreview, manager: ConnectionManager, apply: Bool) throws {
        print("── \(preview.agent.rawValue) · \(preview.action) 미리보기 ──")
        for file in preview.files { print("  \(file): ContextOS 항목 변경") }
        for warning in preview.warnings { print("  \(warning)") }
        guard preview.hasChanges else { print("변경할 설정이 없습니다."); return }
        if apply {
            _ = try manager.apply(preview)
            guard !preview.files.isEmpty else { print("✓ 설정 파일은 그대로 두고 관리 기록만 정리했습니다."); return }
            print("✓ 적용 완료" + (preview.summary.map { ": \($0)" } ?? "") + " · 변경 전 백업은 이 컴퓨터의 ~/.contextos-backups에만 보관됩니다.")
            print("도구를 다시 시작하면 설정이 적용됩니다.")
        } else {
            print("설정은 변경하지 않았습니다. 적용하려면 같은 명령에 --apply를 추가하세요.")
        }
    }

    #endif
}

struct Disconnect: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Preview removal of ContextOS-owned settings.")
    @Option(help: "Claude Code or Codex.") var agent: String
    @Flag(help: "Apply the reviewed removal.") var apply = false
    func run() throws {
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        guard let selected = ManagedAgent(rawValue: agent) else { throw ValidationError("Claude Code 또는 Codex를 지정해 주세요.") }
        let manager = try Connect.manager()
        try Connect.present(manager.previewDisconnect(selected), manager: manager, apply: apply)
        #else
        try RuntimeSupport.require(.settingsChanges)
        #endif
    }
}

struct RestoreSettings: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "restore-settings", abstract: "Preview restoration of the latest connection-settings backup.")
    @Option(help: "Claude Code or Codex.") var agent: String
    @Flag(help: "Apply the reviewed restoration.") var apply = false
    func run() throws {
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        guard let selected = ManagedAgent(rawValue: agent) else { throw ValidationError("Claude Code 또는 Codex를 지정해 주세요.") }
        let manager = try Connect.manager()
        try Connect.present(manager.previewRestore(selected), manager: manager, apply: apply)
        #else
        try RuntimeSupport.require(.settingsChanges)
        #endif
    }
}

/// "claude.ai 커넥터·안 쓴 스킬 설명 빼기" for Claude Code (with unused synced
/// claude.ai plugins and the desktop app's plugin-suggestion tools), managed
/// apart from the connection. Preview first, like connect; only --apply writes, with a
/// private backup. Transcripts are read for skill names and counts only.
struct SlimCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "slim",
        abstract: "Preview turning off claude.ai connectors, unused skill descriptions, unused synced plugins and plugin-suggestion tools in Claude Code; off unless applied.")
    // Literals: the portable build has no settings code to read them from.
    @Option(help: "Claude Code (the only tool with this setting).") var agent: String = "Claude Code"
    @Flag(help: "Remove what ContextOS wrote.") var off = false
    @Option(help: "Days of Claude Code transcripts to read for skill, plugin and tool use, 1-365. Default 30.") var days: Int = 30
    @Flag(help: "Apply the reviewed change, with a private local backup.") var apply = false

    func run() throws {
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        guard ManagedAgent(rawValue: agent) == .claudeCode else { throw ValidationError("이 설정은 Claude Code에만 있어요.") }
        guard Slim.dayRange.contains(days) else { throw ValidationError(SlimError.days.localizedDescription) }
        // Writes only settings.json and its own record: no binary path needed.
        let manager = ConnectionManager(mcpBinaryPath: "", cliBinaryPath: "")
        let state = try manager.slimState()
        if state.isOn {
            var parts: [String] = []
            if state.connectorsOff { parts.append("커넥터 끔") }
            if !state.skills.isEmpty { parts.append("스킬 \(state.skills.count)개 이름만") }
            if !state.plugins.isEmpty { parts.append("동기화 플러그인 \(state.plugins.count)개 끔") }
            if !state.tools.isEmpty { parts.append("추천 도구 \(state.tools.count)개 뺌") }
            print("현재: 켜짐 · " + parts.joined(separator: ", "))
        } else {
            print("현재: 꺼짐")
        }
        try Connect.present(manager.previewSlim(on: !off, days: days), manager: manager, apply: apply)
        #else
        try RuntimeSupport.require(.settingsChanges)
        #endif
    }
}

// MARK: - contextos hook

/// Claude Code hook. On `UserPromptSubmit` it (a) signals the menu-bar mascot to
/// start eating this instant and (b) injects the files the prompt named, the
/// project's test command (once) and saved notes; on `Stop` it signals the
/// mascot to stop; on `PreToolUse` (Read) it may answer with an outline; on
/// `PostToolUse` (Bash, Grep) it may add the definition a search looked for.
/// Any other event passes through. Always exits 0 (never blocks the turn).
struct Hook: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Claude Code hook (reads stdin JSON; injects context + drives the mascot in real time)."
    )

    func run() throws {
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        guard let data = try? FileHandle.standardInput.readToEnd(),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        Self.handle(obj)
        #else
        try RuntimeSupport.require(.projectFiles)
        #endif
    }

    #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
    /// Claude Code's hook JSON on a non-terminal stdin, or nil. Waits at most a
    /// second for input so a script whose stdin stays open still gets `connect`.
    static func pipedHookInput() -> [String: Any]? {
        guard isatty(STDIN_FILENO) == 0 else { return nil }
        var ready = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 1000) > 0,
              let data = try? FileHandle.standardInput.readToEnd(),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["hook_event_name"] is String else { return nil }
        return obj
    }

    static func handle(_ obj: [String: Any]) {
        // An event this version does not answer passes through: no output,
        // no mascot, no record.
        guard let event = HookEvent(hookInput: obj) else { return }

        // Tool and stop events name the session's model; the MCP server, which
        // is told nothing, reads it from here. Before the returns below.
        // Codex sends the same fields (and reads the same answer), but its
        // model must not become a Claude Code session's in this project.
        if HookClient(hookInput: obj).recordsSessionModel { SessionModel.record(hookInput: obj) }

        switch event {
        case .preToolUse:
            // A tool is about to run, not a turn starting: only the outline applies.
            Self.outlineLargeRead(obj)
            return
        case .postToolUse:
            // A tool just ran: a search may be followed by its definition.
            Self.followUpSearch(obj)
            return
        case .stop:
            // Real-time mascot control: the turn just ended → stop eating now.
            Self.post(UsageStore.turnStopNotification)
            return
        case .userPromptSubmit:
            break
        }
        // The turn just started (user hit enter) → start eating now, for *any*
        // prompt, before the injection guards below.
        Self.post(UsageStore.turnStartNotification)

        let typed = (obj["prompt"] as? String) ?? ""
        let cwd = (obj["cwd"] as? String) ?? FileManager.default.currentDirectoryPath
        // A notification or a message from another session starts a turn (the
        // mascot above) but asks for no code: do not rank files on its text.
        guard !ContextService.isHostGeneratedPrompt(typed) else { return }
        // What a host put in front (an artifact on screen, a moved
        // conversation's header) is not read for names; the rest is.
        let prompt = ContextService.userText(of: typed)
        // A very long conversation is said to the user (never the model) on
        // any typed prompt, in any folder: before the project guards below.
        // Said, and recorded as said, only as the answer is written: a prompt
        // that takes too long still gets it, ahead of the host's own limit.
        let answer = PromptAnswer(hookInput: obj)
        // The agent may stand below the project (`cd backend`, or a session
        // started there): the project is the nearest indexed folder above,
        // else this folder itself, which the guard below may index.
        let project = Self.project(containing: cwd)
        let root = project?.root ?? URL(fileURLWithPath: cwd).standardizedFileURL
        let paths = project?.paths ?? .atRoot
        // "기억해: …" typed by the user is saved here, before the length
        // guard, so a note too short to keep still gets its reason.
        let typedNote = Self.rememberTypedNote(prompt, root: root)
        if let typedNote { answer.holds(note: typedNote.text, root: root) }
        // Skip trivial prompts (confirmations, one-word replies) for *injection*
        // (the mascot already started above).
        // Only index real project roots — never a home dir or huge folder the
        // agent happens to run in (this fires on *every* prompt).
        guard prompt.trimmingCharacters(in: .whitespacesAndNewlines).count >= 6,
              ContextService.looksLikeProjectRoot(root) else {
            answer.send(typedNote?.text)
            return
        }

        // Skip files this session was already shown, so a long session doesn't
        // keep re-injecting the same context every turn.
        let sessionID = obj["session_id"] as? String
        let stateURL = Self.stateURL(root: root, sessionID: sessionID)
        let previous = Self.loadPreviousPaths(stateURL)

        let service = ContextService()
        // No index yet: built in its own process, waited for at most two
        // seconds; past that this prompt goes without file hints.
        let indexReady = Self.indexReady(root: root, prompt: prompt)
        let files = indexReady ? try? service.promptContext(query: prompt, projectRoot: root, excluding: previous, paths: paths) : nil
        // The agent's opening grep, run here: where the names and quoted text
        // the prompt wrote appear. Each literal once per session, kept as a hash.
        let termsURL = Self.stateURL(root: root, sessionID: sessionID, kind: "terms")
        let searchedTerms = Self.loadPreviousPaths(termsURL)
        // The body going out below is pointed at by the list, not repeated in it.
        let search = indexReady ? try? service.promptSearch(query: prompt, projectRoot: root, excluding: searchedTerms,
                                                            shown: [files?.snippetLines].compactMap { $0 }, paths: paths) : nil
        // The search already lists the files the name gate found; keep only
        // what it adds (the named function's body), or the list when it
        // names a file the search did not reach.
        var fileText = files?.text
        if let files, let search, Set(files.shownPaths).isSubset(of: search.paths) {
            // Standing alone, the body needs no blank line of its own before it.
            fileText = files.snippet.map { String($0.drop { $0 == "\n" }) }
        }
        // Saved notes the prompt touches, each at most once per session: a
        // note does not change between turns the way relevant files do.
        let notesURL = Self.stateURL(root: root, sessionID: sessionID, kind: "notes")
        // A note just saved from this prompt is not handed back as a match.
        let shownNotes = Self.loadPreviousPaths(notesURL).union([typedNote?.savedID].compactMap { $0 })
        let notes = ProjectMemory.promptHint(prompt: prompt, projectRoot: root, excluding: shownNotes, paths: paths)
        // How this project runs its tests, once per session, whether or not
        // the prompt named a file.
        let runner = TestRunnerHint.lineOnce(
            projectRoot: root, marker: Self.stateURL(root: root, sessionID: sessionID, kind: "runner"), paths: paths)
        guard typedNote != nil || search != nil || fileText != nil || notes != nil || runner != nil else {
            answer.send(nil)
            return
        }
        let text = [typedNote?.text, search?.text, fileText?.trimmingCharacters(in: .newlines).isEmpty == false ? fileText : nil,
                    runner.map { $0 + "\n" }, notes?.text].compactMap { $0 }.joined(separator: "\n")

        if answer.send(text) {
            // Only what was shown: a named file left out by the two-file cap is
            // still new on the next prompt.
            if let files { Self.savePreviousPaths(stateURL, files.sentPaths) }
            if let search, !search.keys.isEmpty { Self.savePreviousPaths(termsURL, Array(searchedTerms) + search.keys) }
            // The named function's body went out: a search for it later in
            // the session is not followed by the same body again.
            if fileText != nil, let name = files?.snippetName {
                let bodiesURL = Self.stateURL(root: root, sessionID: Self.contextKey(obj), kind: "bodies")
                Self.claim([SearchFollowUp.bodyKey(name)], in: bodiesURL)
            }
            // Counted only when a file hint really went out, after it is written,
            // so injected hints can be compared with read_optimized calls: a
            // prompt that got only the test command or a note is not one. One
            // short best-effort write: this runs on every prompt.
            if files != nil || search != nil {
                UsageStore.recordToolCall(ToolCallCount(tool: ToolCallCount.promptHook, project: root.path),
                                          maxWaitMilliseconds: 100)
            }
            if notes != nil || typedNote?.savedID != nil {
                Self.savePreviousPaths(notesURL, Array((Array(shownNotes) + (notes?.ids ?? [])).suffix(Self.notesPerSession)))
            }
            if notes != nil {
                UsageStore.recordToolCall(ToolCallCount(tool: ToolCallCount.memoryNote, project: root.path),
                                          maxWaitMilliseconds: 100)
            }
        }
    }

    /// Deny a whole read of a very large code file once, with its outline as
    /// the reason. Silent (the read proceeds) unless the user turned this on.
    static func outlineLargeRead(_ obj: [String: Any]) {
        guard ReadOutline.isEnabled(), obj["tool_name"] as? String == "Read",
              let input = obj["tool_input"] as? [String: Any], let cwd = obj["cwd"] as? String else { return }
        // Only an already indexed project, whose .contextos ignores itself:
        // the one the agent stands in, at its root or below it.
        guard let (root, paths) = Self.project(containing: cwd),
              let path = ReadOutline.wholeReadPath(input: input, projectRoot: root) else { return }
        let sessionID = obj["session_id"] as? String
        // Already answered with its outline once: through, before any parsing.
        guard !ReadOutline.isClaimed(path: path, sessionID: sessionID, projectRoot: root) else { return }
        // The message first: a file that passes anyway must not be marked.
        // Read rules from the agent's folder up: a settings file between it
        // and the project root applies to the session too.
        guard !ReadOutline.hasReadRules(projectRoot: URL(fileURLWithPath: cwd)),
              let message = ReadOutline.message(path: path, projectRoot: root, paths: paths),
              ReadOutline.claim(path: path, sessionID: sessionID, projectRoot: root) else { return }
        let payload: [String: Any] = ["hookSpecificOutput": [
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": message
        ]]
        guard let out = try? JSONSerialization.data(withJSONObject: payload) else { return }
        FileHandle.standardOutput.write(out)
        UsageStore.recordToolCall(ToolCallCount(tool: ToolCallCount.readOutline, project: root.path),
                                  maxWaitMilliseconds: 100)
    }

    /// After a `grep`/`rg`/`git grep` (or the Grep tool) for a name written
    /// as code, the definition the index holds exactly once, beside the
    /// output; where it is defined when the search found nothing. Silent for
    /// every other tool call, and in a project not yet indexed.
    static func followUpSearch(_ obj: [String: Any]) {
        guard let cwd = obj["cwd"] as? String else { return }
        // The command first: almost every tool call ends here, opening nothing.
        // Its relative paths start at the agent's folder; the project that
        // folder is in comes after, at its root or above it.
        guard let search = SearchFollowUp.search(toolName: obj["tool_name"] as? String,
                                                 toolInput: obj["tool_input"] as? [String: Any],
                                                 toolResponse: obj["tool_response"],
                                                 projectRoot: URL(fileURLWithPath: cwd).standardizedFileURL),
              let (root, paths) = Self.project(containing: cwd) else { return }
        let bodiesURL = Self.stateURL(root: root, sessionID: Self.contextKey(obj), kind: "bodies")
        let shown = Self.loadPreviousPaths(bodiesURL)
        // Recorded before it is said: searches run side by side end in hooks
        // running side by side, and only one of them may answer.
        guard let found = ContextService().searchFollowUp(search, projectRoot: root, excluding: shown, paths: paths),
              Self.claim(found.keys, in: bodiesURL),
              Self.emit(found.text, event: "PostToolUse") else { return }
        UsageStore.recordToolCall(ToolCallCount(tool: ToolCallCount.searchFollowUp, project: root.path),
                                  maxWaitMilliseconds: 100)
    }

    /// The conversation a hook event belongs to: the session, or a subagent
    /// in it (`agent_id`), which starts without what the session was shown.
    static func contextKey(_ obj: [String: Any]) -> String? {
        let session = obj["session_id"] as? String
        guard let agent = obj["agent_id"] as? String, !agent.isEmpty else { return session }
        return (session ?? "default") + "-" + PromptSearch.key(agent)
    }

    /// Keys shown in one conversation, oldest dropped past `keysPerSession`.
    static let keysPerSession = 400

    /// Adds `keys` to a conversation's list, read and written under a lock so
    /// hooks ending together do not drop each other's. False when every key
    /// was already there: another hook has just said it. A list that cannot
    /// be written answers true, as nothing is known then.
    @discardableResult
    private static func claim(_ keys: [String], in url: URL) -> Bool {
        let directory = url.deletingLastPathComponent()
        guard isStateDirectory(directory) else { return true }
        var existing = stat()
        let isNew = lstat(url.path, &existing) != 0
        if !isNew, (existing.st_mode & S_IFMT) != S_IFREG { return true }
        var descriptor: Int32 = -1
        for _ in 0..<5 {
            descriptor = Darwin.open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            // Hooks creating the file at the same instant can see ENOENT on APFS.
            guard descriptor < 0, errno == ENOENT || errno == EINTR else { break }
            usleep(2_000)
        }
        guard descriptor >= 0 else { return true }
        defer { Darwin.close(descriptor) } // closing releases the lock
        var isLocked = false
        for _ in 0..<50 where !isLocked {
            isLocked = flock(descriptor, LOCK_EX | LOCK_NB) == 0
            if !isLocked { usleep(10_000) }
        }
        guard isLocked else { return true }
        let data = (try? FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).readToEnd()) ?? Data()
        let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String] ?? []
        let isFresh = keys.contains { !stored.contains($0) }
        let all = Array((stored.filter { !keys.contains($0) } + keys).suffix(keysPerSession))
        if let out = try? JSONSerialization.data(withJSONObject: all), ftruncate(descriptor, 0) == 0 {
            _ = out.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
        }
        if isNew { HookStateFiles.removeStale(in: directory) }
        return isFresh
    }

    /// `.contextos` as a real folder, made when missing: a link planted by a
    /// cloned repository must not redirect a state file elsewhere.
    private static func isStateDirectory(_ directory: URL) -> Bool {
        var info = stat()
        if lstat(directory.path, &info) == 0 { return (info.st_mode & S_IFMT) == S_IFDIR }
        return (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
    }

    /// Notes remembered as shown in one session; older ids may show again.
    static let notesPerSession = 200

    /// Fire a cross-process notification to the menu-bar app, giving the daemon
    /// a beat to deliver it before this short-lived process exits.
    private static func post(_ name: Notification.Name) {
        DistributedNotificationCenter.default().postNotificationName(
            name, object: nil, userInfo: nil, deliverImmediately: true)
        usleep(40_000)   // 40ms: ensure delivery before exit
    }

    /// Per-(project, session) state file holding the last prompt's injected
    /// paths. Lives under .contextos (self-ignored), so it never dirties git.
    private static func stateURL(root: URL, sessionID: String?, kind: String? = nil) -> URL {
        // Sanitize to a stable filename. NB: String.hashValue is randomly seeded
        // per process, so it must NOT be used here — it'd differ every run.
        let sid = (sessionID ?? "default").filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let key = sid.isEmpty ? "default" : String(sid.prefix(64))
        // The key holds no ".", so a kind suffix cannot meet another session's file.
        // `SessionModel.fileName` builds the "model" kind's name the same way.
        return root.appendingPathComponent(".contextos/.hook-\(key)\(kind.map { ".\($0)" } ?? "").json")
    }

    private static func loadPreviousPaths(_ url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return Set(arr)
    }

    private static func savePreviousPaths(_ url: URL, _ paths: [String]) {
        let directory = url.deletingLastPathComponent()
        // The state file must be a regular file or absent, for the reason
        // `.contextos` must be a real folder (`Data.write` follows links).
        guard isStateDirectory(directory) else { return }
        var existing = stat()
        let isNew = lstat(url.path, &existing) != 0
        if !isNew, (existing.st_mode & S_IFMT) != S_IFREG { return }
        guard let data = try? JSONSerialization.data(withJSONObject: paths) else { return }
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        guard written == data.count else { return }
        // A session's first state file, not every prompt.
        if isNew { HookStateFiles.removeStale(in: directory) }
    }
    #endif
}

// MARK: - contextos usage

/// Prints the local daily counters. Opens no project, agent setting or session
/// log, and creates nothing when no call was ever counted.
struct Usage: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show how often agents called ContextOS tools and returned read_optimized receipts."
    )

    @Option(help: "Days to include, ending today.")
    var days: Int = 7

    func run() throws {
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        guard (1...UsageStore.toolCallRetentionDays).contains(days) else {
            throw ValidationError("--days는 1부터 \(UsageStore.toolCallRetentionDays)까지 지정할 수 있습니다.")
        }
        let period = ToolCallReport.period(days: days)
        var totals: [String: ToolCallTotals] = [:]
        let database = UsageStore.defaultURL().path
        if FileManager.default.fileExists(atPath: database) {
            guard let store = try? UsageStore(path: database),
                  let counted = try? store.toolCallTotals(since: period.firstDay) else {
                throw ValidationError("호출 기록을 읽지 못했습니다. 사용 기록 파일의 접근 권한을 확인해 주세요.")
            }
            totals = counted
        }
        print(ToolCallReport.text(totals: totals, days: days, firstDay: period.firstDay, lastDay: period.lastDay))
        #else
        try RuntimeSupport.require(.projectFiles)
        #endif
    }
}

// MARK: - contextos context

/// Manual path: pick the relevant files for a query (for pasting into any AI).
struct Context: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Find the most relevant files for a task (auto-indexes the project)."
    )

    @Argument(help: "What you want to work on, e.g. \"fix login\".")
    var query: String

    @Option(name: [.short, .long], help: "Token budget for the context.")
    var budget: Int = 8000

    @Option(name: [.long], help: "Project root. Defaults to the current directory.")
    var path: String = "."

    func run() throws {
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        let root = URL(fileURLWithPath: path).standardizedFileURL
        let selection = try ContextService().relevantContext(
            query: query, projectRoot: root, tokenBudget: budget
        )

        guard !selection.isEmpty else {
            print("‘\(query)’ 와 관련된 파일을 찾지 못했어요.")
            return
        }

        print("요청:     \(query)")
        if let r = selection.refinement, r.changed {
            print("이해:     \(r.explanation)")
        }
        print("관련도:   \(selection.contextScore)/100 (휴리스틱)")
        print("고른 파일 (\(selection.included.count)개, \(TokenEstimator.humanReadable(selection.estimatedTokens))):")
        for file in selection.included {
            print("  • \(file.path)  [\(TokenEstimator.humanReadable(file.estimatedTokens))]")
            if let reason = file.reasons.first { print("      \(reason)") }
        }
        #else
        try RuntimeSupport.require(.projectFiles)
        #endif
    }
}

// MARK: - contextos watch

/// Keep a project's index fresh automatically as files change.
struct Watch: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Watch a project and re-index automatically when files change."
    )

    @Argument(help: "Project root to watch. Defaults to the current directory.")
    var path: String = "."

    func run() throws {
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        setvbuf(stdout, nil, _IONBF, 0)
        let root = URL(fileURLWithPath: path).standardizedFileURL
        let service = ContextService()
        _ = try service.ensureIndexed(projectRoot: root)
        print("👀 감시 중: \(root.path)  (Ctrl+C로 종료)")

        let watcher = FileWatcher(paths: [root.path]) {
            if let stats = try? service.indexer.index(projectRoot: root) {
                let ts = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
                print("♻️  [\(ts)] 다시 읽음: 파일 \(stats.filesIndexed)개")
            }
        }
        guard watcher.start() else { throw ValidationError("파일 감시를 시작하지 못했습니다. 프로젝트 경로와 접근 권한을 확인해 주세요.") }
        RunLoop.main.run()
        #else
        try RuntimeSupport.require(.fileWatching)
        #endif
    }
}
