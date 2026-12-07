import Foundation

/// Backing logic for the `get_project_rules` and `restore_session` MCP tools.
///
/// Both are read-only "orientation" helpers: rules tell the agent *how* to work
/// in this project, the snapshot tells it *where things stand* right now.
public extension ContextService {

    /// Rule files consulted by `get_project_rules`, in reporting order.
    /// `.contextos/rules.md` is ContextOS's own slot; the rest are the de-facto
    /// conventions other tools already write.
    static let ruleFileCandidates = [
        ".contextos/rules.md",
        "CLAUDE.md",
        ".claude/CLAUDE.md",
        "AGENTS.md",
        "GEMINI.md",
        ".github/copilot-instructions.md",
        ".cursorrules",
        ".windsurfrules"
    ]
    /// Cursor's per-rule files; listed by name, then read through the same
    /// no-follow boundary as every other rule.
    static let ruleDirectories = [(path: ".cursor/rules", extensions: ["mdc", "md"])]
    static let ruleFileLimit = 256 * 1024
    static let ruleDirectoryFileLimit = 16

    /// Concatenate every rule file present in the project, each under a header
    /// naming its source. Returns nil when no rule file exists.
    func projectRules(projectRoot: URL) -> String? {
        guard let access = try? ProjectFileAccess(root: projectRoot) else { return nil }
        var candidates = Self.ruleFileCandidates
        for directory in Self.ruleDirectories {
            let names = (try? FileManager.default.contentsOfDirectory(
                atPath: access.root.appendingPathComponent(directory.path).path)) ?? []
            candidates += names.filter { directory.extensions.contains(($0 as NSString).pathExtension.lowercased()) }
                .sorted().prefix(Self.ruleDirectoryFileLimit).map { directory.path + "/" + $0 }
        }
        var sections: [String] = []
        for candidate in candidates {
            guard let data = try? access.read(candidate, maximumBytes: Self.ruleFileLimit),
                  let content = String(data: data, encoding: .utf8),
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            // Rule files are prose, but a pasted key in one must not reach the agent.
            sections.append("===== \(candidate) =====\n\(SecretMasker.masked(content.trimmingCharacters(in: .whitespacesAndNewlines)))")
        }
        return sections.isEmpty ? nil : sections.joined(separator: "\n\n")
    }

    /// A compact "state of the project" summary for the start of a session:
    /// git branch, uncommitted changes, recent commits, recent ContextOS
    /// optimizations in this project, the newest saved notes, and index size.
    /// `memory` takes notes the caller already read; nil reads them here.
    func sessionSnapshot(projectRoot: URL, memory: [String]? = nil) -> String {
        guard (try? ProjectFileAccess(root: projectRoot)) != nil else { return "Project is unavailable or protected." }
        var out = ["Session snapshot: \(projectRoot.path)"]

        if git.isRepository(projectRoot) {
            if let branch = git.currentBranch(projectRoot) {
                out.append("Branch: \(branch)")
            }

            let changed = git.changedFiles(projectRoot).filter { !SensitiveFilePolicy.isSensitivePath($0) }.sorted()
            if changed.isEmpty {
                out.append("Working tree: clean")
            } else {
                out.append("Uncommitted changes (\(changed.count)) — likely what's being worked on:")
                for path in changed.prefix(15) { out.append("  M \(path)") }
                if changed.count > 15 { out.append("  … and \(changed.count - 15) more") }
            }

            let commits = git.recentCommits(projectRoot, limit: 5)
            if !commits.isEmpty {
                out.append("Recent commits:")
                for c in commits { out.append("  \(c.shortHash) \(SensitiveFilePolicy.redactingReferences(in: SecretMasker.masked(c.subject)))  (\(c.relativeDate))") }
            }
        } else {
            out.append("Not a git repository.")
        }

        // Recent ContextOS activity in this project (what was asked for lately).
        if let store = try? UsageStore(path: UsageStore.defaultURL().path) {
            let mine = store.recentEvents(limit: 50)
                .filter { $0.project == projectRoot.path }
                .prefix(5)
            if !mine.isEmpty {
                out.append("Recent ContextOS queries here:")
                for e in mine {
                    let query = e.query.isEmpty ? "(proactive)" : SensitiveFilePolicy.redactingReferences(in: SecretMasker.masked(e.query))
                    out.append("  • \(query)  — \(e.fileCount) files")
                }
            }
        }

        out += memory ?? ProjectMemory.summaryLines(projectRoot: projectRoot)

        if let s = try? summary(projectRoot: projectRoot) {
            out.append("Index: \(s.files) files, \(s.symbols) symbols, \(TokenEstimator.humanReadable(s.estimatedTotalTokens)) if sent whole")
        }

        return out.joined(separator: "\n")
    }
}
