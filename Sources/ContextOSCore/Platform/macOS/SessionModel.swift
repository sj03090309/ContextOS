import Foundation
import Darwin

/// The model a Claude Code session runs, as its hooks last reported it.
///
/// Claude Code tells tool and stop hooks the model ID but tells an MCP server
/// nothing, so the hook leaves the ID in the project's `.contextos` and the
/// server reads it for a call that names no model. One small file per
/// session. The hook only writes into a `.contextos` that already exists; the
/// server only reads. The record is as old as the session's last hook, so the
/// first call after a model switch can still count for the previous model.
/// A subagent's events are not recorded: they can name another model than
/// the session's.
public struct SessionModel: Equatable, Sendable {
    public let model: String
    public let contextWindow: Int?

    /// Where a call's model came from, as reported in the result metadata.
    public enum Source: String, Sendable { case argument, environment, session, `default` }

    static let maximumBytes = 4096
    static let maximumModelLength = 128
    /// Another session's record is trusted only while that session is recent.
    public static let maximumAge: TimeInterval = 12 * 60 * 60
    /// An unchanged record is not rewritten; its time is renewed this often so
    /// a long session on one model stays recent.
    static let refreshAfter: TimeInterval = 60 * 60
    /// A session's own record comes first only while its hooks keep it this
    /// fresh. After `/clear` the server still holds the ID it was started
    /// with, and no hook writes that file any more.
    static let ownMaximumAge: TimeInterval = 2 * refreshAfter
    static let maximumCandidates = 8
    /// How many folders above a hook's working directory its project is looked for in.
    static let maximumAncestors = 12

    /// The model for one call: its own argument, then the fixed deployment
    /// setting, then the session record. A blank value counts as absent, and
    /// the record is only looked up when nothing before it named a model.
    public static func choose(argument: String?, environment: String?,
                              session: @autoclosure () -> String?) -> (model: String?, source: Source) {
        func named(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        if let model = named(argument) { return (model, .argument) }
        if let model = named(environment) { return (model, .environment) }
        if let model = named(session()) { return (model, .session) }
        return (nil, .default)
    }

    /// The record of one session. The ID is cleaned exactly as the hook cleans
    /// it for its other per-session files, so both name the same file.
    public static func fileName(sessionID: String?) -> String {
        let cleaned = (sessionID ?? "default").filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return ".hook-\(cleaned.isEmpty ? "default" : String(cleaned.prefix(64))).model.json"
    }

    /// This session's record while it is at most `ownMaximumAge` old, else
    /// the most recently written record of any session in the project (its
    /// own included) that is at most `maximumAge` old. Reads inside the
    /// project without following links and creates nothing; a missing,
    /// oversized, linked or malformed record is skipped.
    public static func read(projectRoot: URL, sessionID: String?, now: Date = Date()) -> SessionModel? {
        guard let access = try? ProjectFileAccess(root: projectRoot) else { return nil }
        let directory = access.root.appendingPathComponent(".contextos").path
        // Seconds since a regular file was written; a clock a little behind
        // the writer's is still "recent".
        func age(_ name: String) -> TimeInterval? {
            var info = stat()
            guard lstat(directory + "/" + name, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            return now.timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec)
        }
        if let sessionID, !sessionID.isEmpty {
            let name = fileName(sessionID: sessionID)
            if let age = age(name), (-60...ownMaximumAge).contains(age), let own = load(name, access: access) { return own }
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return nil }
        var recent: [(name: String, modified: TimeInterval)] = []
        for name in names where name.hasPrefix(".hook-") && name.hasSuffix(".model.json") {
            guard let age = age(name), (-60...maximumAge).contains(age) else { continue }
            recent.append((name, now.timeIntervalSince1970 - age))
        }
        recent.sort { $0.modified != $1.modified ? $0.modified > $1.modified : $0.name < $1.name }
        for candidate in recent.prefix(maximumCandidates) {
            if let found = load(candidate.name, access: access) { return found }
        }
        return nil
    }

    /// The project a hook event belongs to: the nearest folder at or above
    /// `directory` that holds a real `.contextos` folder. That folder is
    /// itself one of `ContextService.looksLikeProjectRoot`'s markers, so no
    /// second check is made. After the agent runs `cd backend` its hooks
    /// report that folder as `cwd`, not the project. Never the home folder
    /// or `/`, at most `maximumAncestors` folders up; a linked `.contextos`
    /// does not count and no link is resolved on the way.
    ///
    /// With `stoppingAtRepository` the search also ends, with no project, at
    /// a folder that has `.git` and no index of its own: a worktree, a
    /// submodule or a clone inside an indexed folder (Claude Code makes its
    /// worktrees in `.claude/worktrees/`) is another checkout, and the index
    /// above it lists the outer checkout's files, not this one's. The hooks
    /// that answer with paths and code ask this way.
    public static func projectRoot(containing directory: URL,
                                   home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                   stoppingAtRepository: Bool = false) -> URL? {
        let homePath = home.standardizedFileURL.path
        var folder = directory.standardizedFileURL
        for _ in 0...maximumAncestors {
            let path = folder.path
            guard path != "/", path != homePath else { return nil }
            var info = stat()
            if lstat(path + "/.contextos", &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR { return folder }
            if stoppingAtRepository, lstat(path + "/.git", &info) == 0 { return nil }
            folder = folder.deletingLastPathComponent()
        }
        return nil
    }

    /// Leaves the model a Claude Code hook event names where the MCP server
    /// looks for it. Nothing for an event without a model, for a subagent's
    /// event (`agent_id`), or outside a project that already has `.contextos`;
    /// nothing here can fail the hook.
    @discardableResult
    public static func record(hookInput: [String: Any],
                              currentDirectory: String = FileManager.default.currentDirectoryPath,
                              home: URL = FileManager.default.homeDirectoryForCurrentUser,
                              now: Date = Date()) -> Bool {
        if let agent = hookInput["agent_id"], !(agent is NSNull), (agent as? String)?.isEmpty != true { return false }
        guard let model = hookInput["model"] as? String,
              let root = projectRoot(containing: URL(fileURLWithPath: (hookInput["cwd"] as? String) ?? currentDirectory),
                                     home: home) else { return false }
        let window = ((hookInput["context_window"] as? [String: Any])?["context_window_size"] as? NSNumber)?.intValue
        return record(model: model, contextWindow: window,
                      at: root.appendingPathComponent(".contextos/" + fileName(sessionID: hookInput["session_id"] as? String)),
                      now: now)
    }

    /// Leaves the model for the server at `url`, a file directly inside an
    /// existing `.contextos`. Runs inside a hook, which must neither fail nor
    /// wait: any problem ends without a write. True when the record changed.
    @discardableResult
    public static func record(model: String, contextWindow: Int?, at url: URL, now: Date = Date()) -> Bool {
        guard let model = validModel(model) else { return false }
        let entry = SessionModel(model: model, contextWindow: validWindow(contextWindow))
        let name = url.lastPathComponent
        // Never creates the folder, and never writes through a linked one.
        let directory = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { Darwin.close(directory) }

        let existing = Darwin.openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if existing >= 0 {
            defer { Darwin.close(existing) }
            var info = stat()
            if Darwin.fstat(existing, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
               info.st_size >= 0, info.st_size <= maximumBytes {
                var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
                let count = Darwin.read(existing, &bytes, bytes.count)
                if count == bytes.count, decode(Data(bytes)) == entry {
                    if now.timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec) > refreshAfter {
                        let stamp = timeval(tv_sec: Int(now.timeIntervalSince1970), tv_usec: 0)
                        _ = Darwin.futimes(existing, [stamp, stamp])
                    }
                    return false
                }
            }
        }

        var object: [String: Any] = ["model": entry.model]
        if let window = entry.contextWindow { object["context_window"] = window }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return false }
        // Written beside the record and renamed over it, so the server never
        // reads half a record and a link left at the name is replaced, not followed.
        let temporary = "\(name).\(getpid()).tmp"
        let descriptor = Darwin.openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { return false }
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        Darwin.close(descriptor)
        guard written == data.count, Darwin.renameat(directory, temporary, directory, name) == 0 else {
            Darwin.unlinkat(directory, temporary, 0)
            return false
        }
        // A session's first record: the moment to clear out long-finished
        // ones. By the real clock, which is what stamped the files.
        if existing < 0 { HookStateFiles.removeStale(in: url.deletingLastPathComponent()) }
        return true
    }

    private static func load(_ name: String, access: ProjectFileAccess) -> SessionModel? {
        guard let data = try? access.read(".contextos/" + name, maximumBytes: maximumBytes) else { return nil }
        return decode(data)
    }

    static func decode(_ data: Data) -> SessionModel? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = validModel(object["model"] as? String) else { return nil }
        let window = (object["context_window"] as? NSNumber).flatMap {
            CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : Int(exactly: $0.doubleValue)
        }
        return SessionModel(model: model, contextWindow: validWindow(window))
    }

    /// A model ID as providers write them: short, ASCII, no spaces or control
    /// characters. Anything else is not passed on as a model.
    static func validModel(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.utf8.count <= maximumModelLength,
              value.unicodeScalars.allSatisfy({ scalar in
                  scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "-._:/[]@".unicodeScalars.contains(scalar))
              }) else { return nil }
        return value
    }

    private static func validWindow(_ value: Int?) -> Int? {
        guard let value, value > 0, value <= 1_000_000_000 else { return nil }
        return value
    }
}
