import Foundation
import Darwin

/// Keeps the prompt hook from building a whole index inside one prompt.
///
/// A project with no index used to be indexed inside the hook (4.5 s for
/// 4,000 files in a release build, longer on bigger ones, against a 20 s hook
/// timeout). Now the hook starts the build in a separate `contextos
/// index-build` process, waits for it at most `waitSeconds`, and when it is
/// not done answers that prompt without file hints; the build carries on and
/// the next prompt uses it. Only one build runs: the indexer's own
/// cross-process lock (`.contextos/index.lock`) is checked first, and a second
/// builder waits on it inside the indexer.
///
/// An index written by another version of the parser has to be read again as
/// a whole, which takes as long as the first build, so it is handed to the
/// same separate process.
public enum IndexWarmup {
    public enum State: Equatable, Sendable {
        /// A complete index of this version's parser exists. It may be being
        /// refreshed.
        case ready
        /// Another process holds the index lock and no complete index exists yet.
        case building
        /// No complete index, and nobody is building it: there is none, the
        /// build was cut off, or another parser version wrote it.
        case missing
        /// The root or its `.contextos` cannot be used (too broad, a link, …).
        case unusable
    }

    /// How long the hook waits for a build it started or found running.
    public static let waitSeconds: TimeInterval = 2.0

    public static func state(projectRoot: URL) -> State {
        guard let access = try? ProjectFileAccess(root: projectRoot), let database = try? access.indexURL() else {
            return .unusable
        }
        // A complete index is ready even while its lock is held: that is a
        // refresh (app watcher, MCP), and the query waits on the indexer's own
        // lock as before. The file alone says nothing: a first build creates
        // it empty at once.
        let isLocked = isLocked(database.deletingLastPathComponent())
        var info = stat()
        if lstat(database.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG,
           IndexStore.isComplete(path: database.path, revision: HeuristicParser.cacheRevision) ?? !isLocked { return .ready }
        return isLocked ? .building : .missing
    }

    /// Whether a ContextOS process holds the index lock now. Never creates it.
    static func isLocked(_ directory: URL) -> Bool {
        let lock = Darwin.open(directory.appendingPathComponent("index.lock").path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard lock >= 0 else { return false }
        defer { Darwin.close(lock) }
        // Shared: compatible with another reader, refused while a writer holds it.
        if flock(lock, LOCK_SH | LOCK_NB) == 0 {
            flock(lock, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    /// `.contextos` (with its self-ignoring `.gitignore`), created through
    /// descriptors that follow no link, so the hook's once-per-session files
    /// have a place before the build gets that far. False when unusable.
    @discardableResult
    public static func prepareFolder(projectRoot: URL) -> Bool {
        guard let access = try? ProjectFileAccess(root: projectRoot), (try? access.indexURL()) != nil else { return false }
        let root = Darwin.open(access.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return false }
        defer { Darwin.close(root) }
        if Darwin.mkdirat(root, ".contextos", 0o755) != 0, errno != EEXIST { return false }
        let directory = Darwin.openat(root, ".contextos", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { Darwin.close(directory) }
        let ignore = Darwin.openat(directory, ".gitignore", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        if ignore >= 0 {
            _ = "*\n".withCString { Darwin.write(ignore, $0, 2) }
            Darwin.close(ignore)
        }
        return true
    }

    /// Starts `<executable> index-build --path <root>` in its own session with
    /// no terminal and no inherited descriptors, so the hook's caller is not
    /// kept waiting on its output. Nil when it could not be started.
    public static func startBuild(executable: URL, projectRoot: URL) -> pid_t? {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let arguments = [executable.path, "index-build", "--path", projectRoot.path]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid = pid_t()
        guard posix_spawn(&pid, executable.path, &actions, &attributes, &argv, environ) == 0 else { return nil }
        return pid
    }

    /// Waits until the index is ready or `deadline` passes. `child` is a
    /// build this process started: its exit with 0 means done; any other exit
    /// (another build held the lock) leaves the lock and the file to watch.
    public static func waitUntilReady(projectRoot: URL, child: pid_t?, deadline: Date) -> Bool {
        var child = child
        while true {
            if let pid = child {
                var status: Int32 = 0
                let reaped = waitpid(pid, &status, WNOHANG)
                if reaped == pid || (reaped < 0 && errno == ECHILD) {
                    child = nil
                    // WIFEXITED && WEXITSTATUS == 0, spelled out: the macros are not imported.
                    if reaped == pid, status & 0x7f == 0, (status >> 8) & 0xff == 0 { return true }
                }
            }
            if child == nil, state(projectRoot: projectRoot) == .ready { return true }
            if Date() >= deadline { return false }
            usleep(20_000)
        }
    }

    /// The hook's entry: true when the index can be queried now. Starts a
    /// build when there is no complete one, and waits only when `wantsIndex` (the prompt
    /// names something the index could answer).
    public static func ensureForPrompt(projectRoot: URL, executable: URL?, wantsIndex: @autoclosure () -> Bool,
                                       waitSeconds: TimeInterval = waitSeconds) -> Bool {
        let deadline = Date().addingTimeInterval(waitSeconds)
        switch state(projectRoot: projectRoot) {
        case .ready:
            return true
        case .unusable:
            return false
        case .building:
            return wantsIndex() && waitUntilReady(projectRoot: projectRoot, child: nil, deadline: deadline)
        case .missing:
            guard prepareFolder(projectRoot: projectRoot), let executable,
                  let pid = startBuild(executable: executable, projectRoot: projectRoot) else { return false }
            return wantsIndex() && waitUntilReady(projectRoot: projectRoot, child: pid, deadline: deadline)
        }
    }
}
