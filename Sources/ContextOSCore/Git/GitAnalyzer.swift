import Foundation
import Darwin

/// A commit summary from `git log`.
public struct GitCommit: Sendable, Equatable {
    public var shortHash: String
    public var subject: String
    public var author: String
    public var relativeDate: String
}

/// Runs the system `git`.
///
/// No libgit2 dependency: `git` is already on every dev machine, and this keeps
/// ContextOS's promise of no heavyweight third-party code.
public enum GitRunner {

    /// Standard git location, resolved once. Prefer the absolute path over a
    /// PATH lookup so a malicious `git` earlier in PATH can't be invoked.
    static let executable: URL = {
        for candidate in ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
        where FileManager.default.isExecutableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
        return URL(fileURLWithPath: "/usr/bin/git")
    }()

    /// Run `git <args>` in `root`, returning stdout, or nil on failure, or when
    /// the repository's own configuration could make git run a program.
    public static func run(_ args: [String], in root: URL) -> String? {
        run(args, in: root, timeout: 10)
    }

    /// Repository metadata is optional; a stalled filesystem/config read must
    /// not hold a context request or dashboard refresh indefinitely.
    static func run(_ args: [String], in root: URL, timeout: TimeInterval) -> String? {
        guard repositoryConfigurationIsSafe(root, timeout: timeout) else { return nil }
        // Lossy: one name or message in another encoding must not hide the rest.
        return execute(args, in: root, timeout: timeout).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: - Repository-controlled configuration

    /// Settings that make git start another program when it reads status, a
    /// diff, blame or a log: clean/smudge/process filters, textconv and
    /// external diff drivers, merge drivers, signature programs, hooks named in
    /// the configuration (`core.hooksPath` does not turn those off), git-lfs
    /// extensions, pager and transport commands. A repository that arrives from elsewhere (a clone,
    /// an archive, an agent's scratch checkout) can set any of them in its own
    /// `.git/config`, and ContextOS runs git outside the agent's sandbox.
    /// Only repository and worktree scopes are checked: the user's own global
    /// configuration may legitimately name such programs.
    static func unsafeConfigKeys(in listing: String) -> [String] {
        // `config --list --show-scope -z` writes "<scope>\0<key>\n<value>\0":
        // the scope is its own NUL-terminated field, the value follows the key
        // after a newline (a bare flag has no newline).
        let fields = listing.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var found: [String] = []
        var index = 0
        while index + 1 < fields.count {
            let scope = fields[index], entry = fields[index + 1]
            index += 2
            guard ["local", "worktree", "command"].contains(scope) else { continue }
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0]).lowercased()
            let value = parts.count > 1 ? String(parts[1]) : ""
            guard runsProgram(key: key), !isStandardLFS(key: key, value: value) else { continue }
            found.append(key)
        }
        return found
    }

    private static func runsProgram(key: String) -> Bool {
        let parts = key.split(separator: ".").map(String.init)
        guard let section = parts.first, let name = parts.last else { return false }
        switch section {
        case "filter": return ["clean", "smudge", "process"].contains(name)
        case "diff": return key == "diff.external" || ["textconv", "command"].contains(name)
        case "merge": return name == "driver"
        case "gpg": return name == "program" || name == "defaultkeycommand"
        case "core": return ["pager", "sshcommand", "gitproxy", "editor", "askpass"].contains(name)
        case "remote": return ["vcs", "uploadpack", "receivepack", "proxy"].contains(name)
        case "credential": return name == "helper"
        case "hook": return name == "command"
        // Programs git-lfs itself starts, even behind its standard filter.
        case "lfs": return (key.hasPrefix("lfs.extension.") && ["clean", "smudge"].contains(name))
            || (key.hasPrefix("lfs.customtransfer.") && ["path", "args"].contains(name))
        case "alias", "pager": return true
        default: return false
        }
    }

    /// `git lfs install --local` writes plain git-lfs commands; anything with
    /// extra shell syntax is not that.
    private static func isStandardLFS(key: String, value: String) -> Bool {
        guard key.hasPrefix("filter.lfs.") else { return false }
        return value.range(of: #"^git-lfs (clean|smudge|filter-process)( --skip)?( -- %f)?$"#, options: .regularExpression) != nil
    }

    /// What the check found for one folder.
    enum ConfigurationVerdict: Sendable, Equatable {
        case safe
        /// The repository names a program to run, or its git directory or work
        /// tree is somewhere this folder does not own.
        case refused
        /// The configuration could not be read (timeout, git error), so nothing
        /// is known about it. Treated like `refused`: git is not run.
        case unreadable
    }

    private static let configCache = NSLock()
    nonisolated(unsafe) private static var configVerdicts: [String: (verdict: ConfigurationVerdict, at: Date)] = [:]

    /// True when `root` has no repository-controlled program setting (or is not a
    /// repository at all: the real command then fails by itself). A
    /// configuration that cannot be read is not safe.
    static func repositoryConfigurationIsSafe(_ root: URL, timeout: TimeInterval = 5, cached: Bool = true) -> Bool {
        configurationVerdict(root, timeout: timeout, cached: cached) == .safe
    }

    /// One cheap `git config` per repository every few seconds.
    static func configurationVerdict(_ root: URL, timeout: TimeInterval = 5, cached: Bool = true) -> ConfigurationVerdict {
        let key = root.standardizedFileURL.path
        configCache.lock()
        if cached, let known = configVerdicts[key], Date().timeIntervalSince(known.at) < 5 {
            configCache.unlock()
            return known.verdict
        }
        configCache.unlock()
        // `--includes` follows include.path so an included file cannot hide a key.
        // Outside a repository this still succeeds, listing the user's own settings.
        let verdict: ConfigurationVerdict
        if let data = execute(["config", "--list", "--show-scope", "--includes", "-z"], in: root, timeout: min(timeout, 5)) {
            // Lossy on purpose: a stray byte must not hide the keys around it.
            let listing = String(decoding: data, as: UTF8.self)
            verdict = unsafeConfigKeys(in: listing).isEmpty && ownsRepository(root, listing: listing) ? .safe : .refused
        } else {
            verdict = .unreadable
        }
        configCache.lock()
        configVerdicts[key] = (verdict, Date())
        configCache.unlock()
        return verdict
    }

    // MARK: - Where the repository is

    /// The nearest folder at or above `root` that holds a `.git` entry, with
    /// links resolved; nil outside a repository.
    static func workTree(containing root: URL) -> String? {
        guard let start = real(root.path) else { return nil }
        return gitEntryFolder(atOrAbovePath: start)
    }

    /// Walks plain path strings: what a URL reports as the parent of `/`
    /// differs between Foundation versions (`/` or `/..`), and the older
    /// answer never reaches a fixed point.
    static func gitEntryFolder(atOrAbovePath start: String) -> String? {
        var path = start
        // A path has at most one component per two bytes; the bound only
        // guarantees termination whatever `deletingLastPathComponent` returns.
        for _ in 0...(start.utf8.count / 2 + 1) {
            let candidate = path.hasSuffix("/") ? path + ".git" : path + "/.git"
            if FileManager.default.fileExists(atPath: candidate) { return path }
            let parent = (path as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == path { return nil }
            path = parent
        }
        return nil
    }

    /// Whether the repository git would use belongs to the folder holding the
    /// `.git` entry. A `.git` file, a link or `core.worktree` can point at any
    /// other place on disk, whose file names and commit subjects would then be
    /// reported as this project's. A linked worktree (its git directory names
    /// it back) and a submodule (`core.worktree` names it back) pass.
    private static func ownsRepository(_ root: URL, listing: String) -> Bool {
        guard let top = workTree(containing: root) else { return true }
        let entry = top + "/.git"
        var info = stat()
        guard lstat(entry, &info) == 0 else { return false }
        var gitDirectory = entry, elsewhere = false
        if (info.st_mode & S_IFMT) != S_IFDIR {
            var target = entry // a link: `real` below follows it
            if (info.st_mode & S_IFMT) == S_IFREG {
                guard let text = BoundedFile.text(atPath: entry, maximumBytes: 8_192), text.hasPrefix("gitdir:") else { return false }
                let value = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                target = value.hasPrefix("/") ? value : top + "/" + value
            }
            guard let resolved = real(target) else { return false }
            gitDirectory = resolved
            elsewhere = !ProjectRootPolicy.isInside(resolved, top)
        }
        func pointer(_ name: String) -> String? {
            BoundedFile.text(atPath: gitDirectory + "/" + name, maximumBytes: 8_192)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func place(_ value: String) -> String? { real(value.hasPrefix("/") ? value : gitDirectory + "/" + value) }

        var namedBack = false
        if let common = pointer("commondir") {
            // Linked worktree: `<common>/worktrees/<name>`, naming this folder back.
            let worktrees = (gitDirectory as NSString).deletingLastPathComponent
            guard (worktrees as NSString).lastPathComponent == "worktrees",
                  place(common) == (worktrees as NSString).deletingLastPathComponent,
                  let back = pointer("gitdir"), (back as NSString).lastPathComponent == ".git",
                  place((back as NSString).deletingLastPathComponent) == top else { return false }
            namedBack = true
            // Git ignores the shared `core.worktree` here (a submodule's own
            // worktree has one) unless per-worktree settings are turned on.
            if repositoryValue(of: "extensions.worktreeconfig", in: listing) == nil { return true }
        }
        if let declared = repositoryValue(of: "core.worktree", in: listing) {
            guard place(declared) == top else { return false }
            namedBack = true
        }
        return namedBack || !elsewhere
    }

    /// The last value the repository itself gives `key`.
    private static func repositoryValue(of key: String, in listing: String) -> String? {
        let fields = listing.split(separator: "\0", omittingEmptySubsequences: false)
        var found: String?
        for index in stride(from: 0, to: fields.count - 1, by: 2) where fields[index] == "local" || fields[index] == "worktree" {
            let parts = fields[index + 1].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            if parts[0].lowercased() == key { found = parts.count > 1 ? String(parts[1]) : "" }
        }
        return found
    }

    private static func real(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The raw git invocation, with no repository check of its own.
    private static func execute(_ args: [String], in root: URL, timeout: TimeInterval) -> Data? {
        let process = Process()
        process.executableURL = executable
        // Metadata reads must not execute a repository's fsmonitor hook or
        // fetch promisor objects through a configured remote helper. Disable
        // optional index refreshes so a background status read stays read-only.
        process.arguments = ["--no-optional-locks", "-c", "core.fsmonitor=false",
                             "-c", "core.hooksPath=/dev/null", "-c", "protocol.allow=never",
                             // A signed commit would otherwise run `gpg.program` to verify it.
                             "-c", "log.showSignature=false",
                             // `diff` otherwise locks and rewrites the index, which
                             // `--no-optional-locks` does not cover, and quotes
                             // every non-ASCII path.
                             "-c", "diff.autoRefreshIndex=false", "-c", "core.quotePath=false"] + args
        process.currentDirectoryURL = root
        // Git-specific launcher state can redirect even an explicit cwd to a
        // different repository/index, or send diagnostics to an arbitrary file.
        // Keep ordinary environment (HOME, locale, etc.), not a parent Git job's
        // private repository selection, trace, or command configuration.
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_NO_LAZY_FETCH"] = "1"
        process.environment = environment

        let stdout = Pipe()
        process.standardOutput = stdout
        // Discard diagnostics directly: an undrained second pipe can fill
        // before stdout reaches EOF and deadlock this reader.
        process.standardError = FileHandle.nullDevice

        // `waitUntilExit` spins the calling thread's run loop, and on a thread
        // with no other run-loop activity (the MCP server, the prompt hook) it
        // returned about 70 ms after the child was already gone — per call,
        // three calls per query. The handler fires as soon as the child is reaped.
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        do {
            try process.run()
        } catch {
            return nil
        }
        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        watchdog.schedule(deadline: .now() + max(0, timeout))
        watchdog.setEventHandler {
            // Kill only the child we launched. Git metadata is read-only and
            // has no transaction to preserve; SIGKILL also handles blocked I/O
            // or a process that ignores SIGTERM. The reader still drains EOF
            // and the termination handler reports the reaped child below.
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
        watchdog.resume()
        defer { watchdog.cancel() }
        // Read before waiting: a commit-heavy `git log` can fill the pipe buffer,
        // and git would block on write while we block on exit.
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        finished.wait()
        guard process.terminationStatus == 0 else { return nil }
        return data
    }
}

/// Whether Git can answer for a folder, so a caller does not present "not
/// asked" or "failed" as "not a repository" or "no changes".
public enum GitRepositoryAccess: Sendable, Equatable {
    case repository
    case notRepository
    /// The repository's own configuration could run a program, or points
    /// outside the project, so git is not run there.
    case refused
    /// There is a repository, but git failed or timed out.
    case unavailable
}

/// Reads Git state by shelling out to the system `git`.
///
/// All calls degrade gracefully (return nil/empty) outside a repository.
public struct GitAnalyzer: Sendable {

    /// Field separator unlikely to appear in commit text.
    private static let unit = "\u{1f}"

    public init() {}

    public func isRepository(_ root: URL) -> Bool {
        run(["rev-parse", "--is-inside-work-tree"], in: root)?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    /// Why `isRepository` answers as it does.
    public func access(_ root: URL) -> GitRepositoryAccess {
        guard GitRunner.workTree(containing: root) != nil else { return .notRepository }
        switch GitRunner.configurationVerdict(root) {
        case .refused: return .refused
        case .unreadable: return .unavailable
        case .safe: break
        }
        guard let answer = run(["rev-parse", "--is-inside-work-tree"], in: root) else { return .unavailable }
        return answer.trimmingCharacters(in: .whitespacesAndNewlines) == "true" ? .repository : .notRepository
    }

    public func currentBranch(_ root: URL) -> String? {
        guard let out = run(["rev-parse", "--abbrev-ref", "HEAD"], in: root) else { return nil }
        let branch = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return branch.isEmpty ? nil : branch
    }

    public func recentCommits(_ root: URL, limit: Int = 5) -> [GitCommit] {
        let format = ["%h", "%s", "%an", "%ar"].joined(separator: Self.unit)
        guard let out = run(["log", "-n", "\(limit)", "--pretty=format:\(format)"], in: root) else { return [] }
        return out.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: Self.unit)
            guard parts.count == 4 else { return nil }
            return GitCommit(shortHash: parts[0], subject: parts[1], author: parts[2], relativeDate: parts[3])
        }
    }

    /// What every `status` call adds. A submodule or nested repository has its
    /// own configuration, which the check above never saw; git must not look
    /// inside one. New files are listed one by one so they match indexed paths,
    /// and only this project's part of the repository is asked for.
    private static let statusScope = ["--ignore-submodules=all", "--untracked-files=all", "--", "."]

    /// Files with uncommitted changes (staged or unstaged), project-relative.
    public func changedFiles(_ root: URL) -> Set<String> {
        changedFilesIfKnown(root) ?? []
    }

    /// `changedFiles`, but nil when git was refused or failed, so a caller does
    /// not report an unread working tree as clean.
    public func changedFilesIfKnown(_ root: URL) -> Set<String>? {
        guard let out = run(["status", "--porcelain=v1", "-z"] + Self.statusScope, in: root) else { return nil }
        var paths: Set<String> = []
        var entries = out.split(separator: "\0").makeIterator()
        while let entry = entries.next() {
            guard entry.count >= 3 else { continue }
            let status = entry.prefix(2)
            let path = String(entry.dropFirst(3))
            // NUL porcelain reports destination first, then source separately.
            if status.contains("R") || status.contains("C") { _ = entries.next() }
            paths.insert(path)
        }
        return Self.projectPaths(paths, root: root)
    }

    /// Git reports paths from the top of the repository. When the project is a
    /// folder inside it, drop that folder's prefix and anything outside it.
    private static func projectPaths(_ paths: Set<String>, root: URL) -> Set<String> {
        var prefix = ""
        if let top = GitRunner.workTree(containing: root), let resolved = Darwin.realpath(root.path, nil) {
            defer { free(resolved) }
            let folder = String(cString: resolved)
            if folder != top { prefix = String(folder.dropFirst(top == "/" ? 1 : top.count + 1)) + "/" }
        }
        return Set(paths.compactMap { path in
            guard path.hasPrefix(prefix) else { return nil }
            let relative = String(path.dropFirst(prefix.count))
            return relative.isEmpty || isInternal(relative) ? nil : relative
        })
    }

    /// ContextOS's own artifacts shouldn't appear as project changes.
    private static func isInternal(_ path: String) -> Bool {
        path.hasPrefix(".contextos/")
    }

    /// Files touched by the most recent commits, project-relative.
    public func recentlyModifiedFiles(_ root: URL, commitLimit: Int = 10) -> Set<String> {
        recentlyModified(root, commitLimit: commitLimit) ?? []
    }

    /// Gather the ranking signals in one call (empty outside a repo).
    ///
    /// Every query asks for these, so the common case is one `git` process:
    /// `status` reports the uncommitted paths and HEAD together, and fails
    /// outside a work tree just as `isRepository` would. The paths of the last
    /// commits depend only on HEAD, so a long-lived process (the MCP server)
    /// asks `git log` again only after HEAD moves.
    public func signals(_ root: URL, commitLimit: Int = 10) -> GitSignals {
        // Git finds a repository by walking up to a `.git` entry (the `GIT_*`
        // overrides are stripped in `GitRunner`), so without one there is
        // nothing to ask and a non-Git project spawns no process at all.
        guard Self.hasGitEntry(atOrAbove: root) else { return .empty }
        // `--no-ahead-behind`: only HEAD's commit is needed, not a walk to count
        // how far the branch has diverged from its upstream.
        guard let out = run(["status", "--porcelain=v2", "--branch", "--no-ahead-behind", "-z"] + Self.statusScope, in: root) else {
            // `status` alone failed (not a work tree, or it timed out on a huge
            // one). Keep the earlier answer: recent commits still rank in a repo.
            guard isRepository(root) else { return .empty }
            return GitSignals(changedPaths: [], recentPaths: recentlyModifiedFiles(root, commitLimit: commitLimit))
        }
        var state = Self.parseStatusV2(out)
        state.changed = Self.projectPaths(state.changed, root: root)
        guard let head = state.head else {
            // No commit yet, or an unexpected header: nothing to key a cache on.
            return GitSignals(changedPaths: state.changed, recentPaths: recentlyModifiedFiles(root, commitLimit: commitLimit))
        }
        let key = root.standardizedFileURL.path + "\u{0}\(commitLimit)"
        if let cached = Self.recentPathCache.value(for: key, head: head) {
            return GitSignals(changedPaths: state.changed, recentPaths: cached)
        }
        guard let recent = recentlyModified(root, commitLimit: commitLimit) else {
            return GitSignals(changedPaths: state.changed, recentPaths: [])
        }
        Self.recentPathCache.store(recent, for: key, head: head)
        return GitSignals(changedPaths: state.changed, recentPaths: recent)
    }

    private static func hasGitEntry(atOrAbove root: URL) -> Bool {
        // Git starts from the physical working directory, so follow links the
        // same way before walking up; an unresolvable root is left to Git.
        guard let resolved = Darwin.realpath(root.path, nil) else { return true }
        defer { free(resolved) }
        return hasGitEntry(atOrAbovePath: String(cString: resolved))
    }

    static func hasGitEntry(atOrAbovePath start: String) -> Bool {
        GitRunner.gitEntryFolder(atOrAbovePath: start) != nil
    }

    /// Parse `status --porcelain=v2 --branch -z` into HEAD's commit and the
    /// same path set `changedFiles` reads from the v1 format.
    static func parseStatusV2(_ out: String) -> (head: String?, changed: Set<String>) {
        var head: String?
        var paths: Set<String> = []
        var entries = out.split(separator: "\0").makeIterator()
        while let entry = entries.next() {
            let path: Substring?
            switch entry.first {
            case "#":
                let prefix = "# branch.oid "
                if entry.hasPrefix(prefix) {
                    let oid = entry.dropFirst(prefix.count)
                    head = oid.allSatisfy(\.isHexDigit) && !oid.isEmpty ? String(oid) : nil // "(initial)" before the first commit
                }
                continue
            case "1": path = Self.remainder(of: entry, afterFields: 8)   // ordinary change
            case "2":                                                     // rename/copy: the source follows as its own entry
                path = Self.remainder(of: entry, afterFields: 9)
                _ = entries.next()
            case "u": path = Self.remainder(of: entry, afterFields: 10)  // unmerged
            case "?": path = entry.dropFirst(2)                           // untracked
            default: continue
            }
            if let path, !path.isEmpty, !Self.isInternal(String(path)) { paths.insert(String(path)) }
        }
        return (head, paths)
    }

    /// What follows `count` space-separated fields; the path itself may contain spaces.
    private static func remainder(of entry: Substring, afterFields count: Int) -> Substring? {
        var index = entry.startIndex
        for _ in 0..<count {
            guard let space = entry[index...].firstIndex(of: " ") else { return nil }
            index = entry.index(after: space)
        }
        return entry[index...]
    }

    /// `recentlyModifiedFiles`, but nil when `git log` itself failed so a
    /// failure is never remembered as "no recent files".
    private func recentlyModified(_ root: URL, commitLimit: Int) -> Set<String>? {
        guard let out = run(["log", "-n", "\(commitLimit)", "--name-only", "--format=", "-z", "--relative"], in: root) else { return nil }
        var paths: Set<String> = []
        for entry in out.split(separator: "\0") {
            let path = String(entry)
            if !Self.isInternal(path) { paths.insert(path) }
        }
        return paths
    }

    /// Recent-commit paths per project, valid for one HEAD commit. A handful of
    /// short path lists; bounded so a server visiting many projects stays small.
    private static let recentPathCache = RecentPathCache()

    private final class RecentPathCache: @unchecked Sendable {
        private var entries: [String: (head: String, paths: Set<String>)] = [:]
        private let lock = NSLock()
        private let limit = 16

        func value(for key: String, head: String) -> Set<String>? {
            lock.lock(); defer { lock.unlock() }
            guard let entry = entries[key], entry.head == head else { return nil }
            return entry.paths
        }

        func store(_ paths: Set<String>, for key: String, head: String) {
            lock.lock(); defer { lock.unlock() }
            if entries[key] == nil, entries.count >= limit { entries.removeAll() }
            entries[key] = (head, paths)
        }
    }

    // MARK: - Process runner

    private func run(_ args: [String], in root: URL) -> String? {
        GitRunner.run(args, in: root)
    }
}
