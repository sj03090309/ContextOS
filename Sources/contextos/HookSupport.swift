import ArgumentParser
import ContextOSCore
import Foundation

/// The prompt hook's index build, run apart from the hook so a first prompt in
/// a large project is not held up (`IndexWarmup`). Not listed in help or the
/// runtime contract: only the hook starts it.
struct IndexBuild: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "index-build",
        abstract: "Build a project's index in the background for the prompt hook.",
        shouldDisplay: false
    )
    @Option(help: "Project root.") var path: String

    func run() throws {
        #if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
        let root = URL(fileURLWithPath: path).standardizedFileURL
        guard ContextService.looksLikeProjectRoot(root) else { throw ExitCode(2) }
        // Another build already holds the lock: the hook watches that one.
        guard IndexWarmup.state(projectRoot: root) != .building else { throw ExitCode(3) }
        try ContextService().ensureIndexed(projectRoot: root)
        #else
        try RuntimeSupport.require(.projectFiles)
        #endif
    }
}

#if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
extension Hook {
    /// The indexed project a hook event's `cwd` is in, and how that project's
    /// paths are written for an agent standing in `cwd`. The hooks used `cwd`
    /// as the project, so after `cd backend`, or in a session started in a
    /// subfolder, the prompt hints, the outline and the search follow-up
    /// said nothing. Found as the session's model record finds it
    /// (`SessionModel.projectRoot`: never the home folder or `/`), and not
    /// through another checkout's `.git`.
    static func project(containing cwd: String) -> (root: URL, paths: AgentPaths)? {
        let folder = URL(fileURLWithPath: cwd).standardizedFileURL
        guard let root = SessionModel.projectRoot(containing: folder, stoppingAtRepository: true) else { return nil }
        return (root, AgentPaths(projectRoot: root, workingDirectory: folder))
    }

    /// Whether this prompt's file hints and search may query the index now.
    /// With no index yet, a build starts in its own process and is waited
    /// for at most `IndexWarmup.waitSeconds`, and only when the prompt names
    /// something the index could answer.
    static func indexReady(root: URL, prompt: String) -> Bool {
        IndexWarmup.ensureForPrompt(projectRoot: root, executable: Bundle.main.executableURL,
                                    wantsIndex: ContextService.promptMayUseIndex(query: prompt, projectRoot: root))
    }

    /// A prompt the user began with `기억해:`, `기억:` or `remember:` is saved
    /// as `remember` would save it; the returned line tells the agent the
    /// outcome so it can tell the user. Nil for any other prompt.
    static func rememberTypedNote(_ prompt: String, root: URL) -> (text: String, savedID: String?)? {
        guard ProjectMemory.promptNote(prompt) != nil, ContextService.looksLikeProjectRoot(root),
              let result = ProjectMemory.rememberFromPrompt(prompt, projectRoot: root) else { return nil }
        return (result.text, result.reply.savedID)
    }

    /// Counted as a `remember` call, as the MCP server counts one: after the
    /// answer, whether stored, already there or refused.
    static func recordTypedNote(root: URL) {
        UsageStore.recordToolCall(ToolCallCount(tool: "remember", project: root.path), maxWaitMilliseconds: 100)
    }

    /// Writes `text` as the prompt's additional context, with `notice` for
    /// the user beside it. False when nothing was written.
    @discardableResult
    static func emit(_ text: String, event: String = "UserPromptSubmit", notice: String? = nil) -> Bool {
        var payload: [String: Any] = [
            "hookSpecificOutput": [
                "hookEventName": event,
                "additionalContext": text
            ]
        ]
        // Claude Code shows `systemMessage` to the user and leaves it out of
        // the model's context.
        if let notice { payload["systemMessage"] = notice }
        guard let out = try? JSONSerialization.data(withJSONObject: payload) else { return false }
        FileHandle.standardOutput.write(out)
        return true
    }

    /// Writes only the user's notice, on a prompt that gets no context.
    static func emit(notice: String?) {
        guard let notice, let out = try? JSONSerialization.data(withJSONObject: ["systemMessage": notice]) else { return }
        FileHandle.standardOutput.write(out)
    }
}
#endif
