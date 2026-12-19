import Foundation
import Darwin

/// One line telling the agent how this project runs its tests.
///
/// In on/off task runs (docs/AB_ROOT_CAUSE_2026-12-14.md) half of the editing
/// runs spent a turn on `python3 -m pytest` → "No module named pytest" before
/// finding the project's own environment, and no rule file named it. Only
/// pytest in a `.venv` or `venv` is recognised, at the root or in exactly
/// one folder directly under it; no other language or runner is guessed.
public enum TestRunnerHint {
    static let environments = [".venv", "venv"]
    /// Where Claude Code and Codex read a project's own rules.
    static let ruleFiles = ["CLAUDE.md", "AGENTS.md", ".claude/CLAUDE.md", "CLAUDE.local.md"]
    /// The rule files also read in the folder that holds the environment.
    static let folderRuleFiles = ["CLAUDE.md", "AGENTS.md"]
    /// Folders directly under the root looked at for an environment, at most.
    static let maximumFolders = 64
    /// A rule file that already gives the environment's path, or tells of
    /// another way to run tests, is the user's own instruction, and a second
    /// command beside it could contradict it. `tox`, `nox` and `hatch` only
    /// as whole words. Naming pytest alone is not enough: in 72 on/off runs
    /// the rule files said "`pytest -q`" with no path, the line was left out
    /// every time, and 19 runs still began with "No module named pytest".
    private static let ruleWords = try? NSRegularExpression(
        pattern: #"venv/bin/|(?<![A-Za-z0-9_])(?:uv run|poetry run|make test|(?:tox|nox|hatch)(?![A-Za-z0-9_]))"#,
        options: [.caseInsensitive])

    /// `테스트 실행: .venv/bin/python -m pytest -q` for an environment at the
    /// root, or `테스트 실행: cd backend && .venv/bin/python -m pytest -q` for
    /// the one folder under it that has one. Nil when the project has no
    /// pytest of its own, when more than one folder has, or when a rule file
    /// (`ruleFiles`, and the folder's `folderRuleFiles`) already says how to
    /// run tests (`ruleWords`).
    ///
    /// The command is written for where the agent stands (`paths`): in the
    /// environment's folder it needs no `cd`, and from a folder the
    /// environment is not under it enters that folder by its absolute path.
    /// The rule files of the agent's folder, and of those between it and the
    /// root, count as well: the agent has read them.
    public static func line(projectRoot: URL, paths: AgentPaths = .atRoot) -> String? {
        guard let access = try? ProjectFileAccess(root: projectRoot), let ruleWords else { return nil }
        // The folder that holds the environment; empty for the root.
        let folder: String, environment: String
        if let found = environments.first(where: { hasPytest(in: $0, root: access.root) }) {
            folder = ""
            environment = found
        } else if let found = folderEnvironment(root: access.root) {
            folder = found.folder
            environment = found.environment
        } else { return nil }
        var ruleNames = ruleFiles
        for holder in [folder] + paths.foldersBelowRoot where !holder.isEmpty {
            for name in folderRuleFiles.map({ holder + "/" + $0 }) where !ruleNames.contains(name) { ruleNames.append(name) }
        }
        for name in ruleNames {
            guard let data = try? access.read(name, maximumBytes: 512_000),
                  let rules = String(data: data, encoding: .utf8) else { continue }
            if ruleWords.firstMatch(in: rules, range: NSRange(rules.startIndex..., in: rules)) != nil { return nil }
        }
        let enter = paths.entering(folder)
        if let enter, !isPlain(enter) { return nil }
        return "테스트 실행: " + (enter.map { "cd \($0) && " } ?? "") + "\(environment)/bin/python -m pytest -q"
    }

    /// `line`, the first time it is asked for `marker` (a file directly inside
    /// an existing `.contextos`, one per session) and nil afterwards. Runs
    /// inside a hook: any failure answers nil and creates no folder.
    public static func lineOnce(projectRoot: URL, marker: URL, paths: AgentPaths = .atRoot) -> String? {
        var info = stat()
        guard lstat(marker.path, &info) != 0, let line = line(projectRoot: projectRoot, paths: paths) else { return nil }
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

    /// What is at `relative` inside the root, itself: a link is a link.
    private static func kind(_ relative: String, root: URL) -> mode_t? {
        var info = stat()
        return lstat(root.appendingPathComponent(relative).path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    /// `<environment>/bin/pytest` and `/bin/python` exist inside the root.
    /// Nothing is opened or followed: the folders must be real folders, and
    /// the two entries may be files or links (`python` usually is one).
    private static func hasPytest(in environment: String, root: URL) -> Bool {
        func entry(_ relative: String) -> Bool { kind(relative, root: root).map { $0 == S_IFREG || $0 == S_IFLNK } ?? false }
        return kind(environment, root: root) == S_IFDIR && kind(environment + "/bin", root: root) == S_IFDIR
            && entry(environment + "/bin/pytest") && entry(environment + "/bin/python")
    }

    /// The one folder directly under the root with its own pytest
    /// (`backend/.venv`), for a root that has none. Real folders only, in
    /// name order, `maximumFolders` at most; hidden folders, links and
    /// `node_modules` are not looked into. Two such folders are not guessed
    /// between, and a name that is not plain (`[A-Za-z0-9._-]`, no leading
    /// `-`) is not written into a shell command.
    private static func folderEnvironment(root: URL) -> (folder: String, environment: String)? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return nil }
        var found: (folder: String, environment: String)?
        var checked = 0
        for name in names.sorted() where !name.hasPrefix(".") && name != "node_modules" && kind(name, root: root) == S_IFDIR {
            guard checked < maximumFolders else { break }
            checked += 1
            guard let environment = environments.first(where: { hasPytest(in: name + "/" + $0, root: root) }) else { continue }
            if found != nil { return nil }
            found = (name, environment)
        }
        guard let found, !found.folder.hasPrefix("-"), found.folder.unicodeScalars.allSatisfy({ scalar in
            scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "._-".unicodeScalars.contains(scalar))
        }) else { return nil }
        return found
    }

    /// A path that needs no quoting in a shell command: the same plain
    /// characters as a folder name above, with `/` between them. An absolute
    /// path with a space or a non-ASCII letter in it is not written.
    private static func isPlain(_ path: String) -> Bool {
        !path.hasPrefix("-") && path.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "._-/".unicodeScalars.contains(scalar))
        }
    }
}
