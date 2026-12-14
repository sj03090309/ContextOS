import Foundation
import Darwin

/// One line telling the agent how this project runs its tests.
///
/// In on/off task runs (docs/AB_ROOT_CAUSE_2026-12-14.md) half of the editing
/// runs spent a turn on `python3 -m pytest` → "No module named pytest" before
/// finding the project's own environment, and no rule file named it. Only
/// pytest in a root `.venv` or `venv` is recognised; no other language or
/// runner is guessed.
public enum TestRunnerHint {
    static let environments = [".venv", "venv"]
    /// Where Claude Code and Codex read a project's own rules.
    static let ruleFiles = ["CLAUDE.md", "AGENTS.md", ".claude/CLAUDE.md", "CLAUDE.local.md"]
    /// A rule file that speaks of pytest or of another way to run tests is
    /// the user's own instruction, and a second command beside it could
    /// contradict it. `tox`, `nox` and `hatch` only as whole words.
    private static let ruleWords = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])(?:pytest|uv run|poetry run|make test|(?:tox|nox|hatch)(?![A-Za-z0-9_]))"#,
        options: [.caseInsensitive])

    /// `테스트 실행: .venv/bin/python -m pytest -q`, or nil when the project
    /// has no pytest of its own or one of the project's rule files
    /// (`ruleFiles`) already speaks of running tests (`ruleWords`).
    public static func line(projectRoot: URL) -> String? {
        guard let access = try? ProjectFileAccess(root: projectRoot), let ruleWords,
              let environment = environments.first(where: { hasPytest(in: $0, root: access.root) }) else { return nil }
        for name in ruleFiles {
            guard let data = try? access.read(name, maximumBytes: 512_000),
                  let rules = String(data: data, encoding: .utf8) else { continue }
            if ruleWords.firstMatch(in: rules, range: NSRange(rules.startIndex..., in: rules)) != nil { return nil }
        }
        return "테스트 실행: \(environment)/bin/python -m pytest -q"
    }

    /// `line`, the first time it is asked for `marker` (a file directly inside
    /// an existing `.contextos`, one per session) and nil afterwards. Runs
    /// inside a hook: any failure answers nil and creates no folder.
    public static func lineOnce(projectRoot: URL, marker: URL) -> String? {
        var info = stat()
        guard lstat(marker.path, &info) != 0, let line = line(projectRoot: projectRoot) else { return nil }
        let directory = Darwin.open(marker.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { Darwin.close(directory) }
        // Created exclusively, so two prompts at once cannot both claim it.
        let descriptor = Darwin.openat(directory, marker.lastPathComponent,
                                       O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { return nil }
        let record = Array("[\"pytest\"]".utf8)
        _ = Darwin.write(descriptor, record, record.count)
        Darwin.close(descriptor)
        HookStateFiles.removeStale(in: marker.deletingLastPathComponent())
        return line
    }

    /// `<environment>/bin/pytest` and `/bin/python` exist inside the root.
    /// Nothing is opened or followed: the folders must be real folders, and
    /// the two entries may be files or links (`python` usually is one).
    private static func hasPytest(in environment: String, root: URL) -> Bool {
        func kind(_ relative: String) -> mode_t? {
            var info = stat()
            return lstat(root.appendingPathComponent(relative).path, &info) == 0 ? info.st_mode & S_IFMT : nil
        }
        func entry(_ relative: String) -> Bool { kind(relative).map { $0 == S_IFREG || $0 == S_IFLNK } ?? false }
        return kind(environment) == S_IFDIR && kind(environment + "/bin") == S_IFDIR
            && entry(environment + "/bin/pytest") && entry(environment + "/bin/python")
    }
}
