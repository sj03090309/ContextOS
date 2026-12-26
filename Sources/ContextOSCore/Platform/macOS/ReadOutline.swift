import Foundation
import CryptoKit
import Darwin

/// Optional help for Claude Code's `Read`: a very large code file is first
/// answered with its declarations, so the agent can ask for the lines it needs.
/// Off unless the user turns it on, at most once per file and session, and
/// anything unexpected lets the read through.
public enum ReadOutline {
    public static let minimumCharacters = 20_000
    static let maxEntries = 150

    /// Its presence turns the outline on.
    public static func flagURL() -> URL {
        UsageStore.defaultURL().deletingLastPathComponent().appendingPathComponent("outline-first")
    }

    public static func isEnabled(flag: URL = flagURL()) -> Bool {
        FileManager.default.fileExists(atPath: flag.path)
    }

    public static func setEnabled(_ enabled: Bool, flag: URL = flagURL()) throws {
        if enabled {
            try FileManager.default.createDirectory(at: flag.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: flag)
        } else if isEnabled(flag: flag) {
            try FileManager.default.removeItem(at: flag)
        }
    }

    /// Claude Code runs this hook before it applies its own permission rules,
    /// and an outline shows names from the file. With any `Read` deny or ask
    /// rule (or a settings file that cannot be read), stay out of the way.
    public static func hasReadRules(projectRoot: URL,
                                    home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                    configDirectory: String? = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]) -> Bool {
        let user = configDirectory.map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".claude")
        var files = [URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")]
        var folders = [user]
        // A settings file above the working folder can also apply to it.
        var folder = projectRoot.standardizedFileURL
        while folder.path != "/" {
            folders.append(folder.appendingPathComponent(".claude"))
            folder = folder.deletingLastPathComponent()
        }
        for folder in folders {
            files.append(folder.appendingPathComponent("settings.json"))
            files.append(folder.appendingPathComponent("settings.local.json"))
        }
        for file in files where FileManager.default.fileExists(atPath: file.path) {
            guard let data = try? Data(contentsOf: file),
                  let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return true }
            // A shape this version cannot read may hold a rule: count it as one.
            guard let value = settings["permissions"], !(value is NSNull) else { continue }
            guard let permissions = value as? [String: Any] else { return true }
            for key in ["deny", "ask"] {
                guard let value = permissions[key], !(value is NSNull) else { continue }
                guard let rules = value as? [Any] else { return true }
                if rules.contains(where: { ($0 as? String)?.hasPrefix("Read") == true }) { return true }
            }
        }
        return false
    }

    /// True once per session and file. One marker file each, created
    /// exclusively, so parallel reads cannot erase each other's record; any
    /// failure answers false and the read goes through.
    public static func claim(path: String, sessionID: String?, projectRoot: URL) -> Bool {
        let name = markerName(path: path, sessionID: sessionID)
        let directory = Darwin.open(projectRoot.appendingPathComponent(".contextos").path,
                                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { Darwin.close(directory) }
        let marker = Darwin.openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard marker >= 0 else { return false }
        Darwin.close(marker)
        return true
    }

    /// Whether `claim` already answered true for this session and file, so
    /// the hook can let the second read through without parsing the file.
    /// Anything at the marker's name counts: `claim` would fail on it too.
    public static func isClaimed(path: String, sessionID: String?, projectRoot: URL) -> Bool {
        var info = stat()
        return lstat(projectRoot.appendingPathComponent(".contextos/" + markerName(path: path, sessionID: sessionID)).path, &info) == 0
    }

    private static func markerName(path: String, sessionID: String?) -> String {
        let digest = SHA256.hash(data: Data("\(sessionID ?? "default")\u{0}\(path)".utf8))
        return ".outline-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The project-relative path when `input` reads a whole file inside the
    /// project; nil for a ranged or paged read, or a file elsewhere.
    public static func wholeReadPath(input: [String: Any], projectRoot: URL) -> String? {
        guard input["offset"] == nil, input["limit"] == nil, input["pages"] == nil,
              let requested = input["file_path"] as? String, requested.hasPrefix("/"),
              let root = resolved(projectRoot.path), let file = resolved(requested),
              file.hasPrefix(root + "/") else { return nil }
        return String(file.dropFirst(root.count + 1))
    }

    /// The message that replaces a whole read of `path`, or nil to let it
    /// through: a small, non-code, sensitive or unreadable file, or one whose
    /// outline would not be much shorter than the file. The file is named
    /// as `paths` says the agent can open it.
    public static func message(path: String, projectRoot: URL, paths: AgentPaths = .atRoot) -> String? {
        guard !SensitiveFilePolicy.isSensitivePath(path),
              let access = try? ProjectFileAccess(root: projectRoot),
              let data = try? access.read(path, maximumBytes: 2_000_000),
              let source = String(data: data, encoding: .utf8),
              source.count >= minimumCharacters else { return nil }
        let language = Language.detect(fromExtension: (path as NSString).pathExtension, source: source)
        let symbols = HeuristicParser().parse(source: source, language: language).symbols
            .filter { $0.kind != .variable }
            .sorted { $0.line < $1.line }
        guard symbols.count >= 3 else { return nil }
        let lineCount = source.utf8.reduce(into: source.utf8.last == 10 ? 0 : 1) { if $1 == 10 { $0 += 1 } }
        var lines = symbols.prefix(maxEntries).map { "L\($0.line)-\($0.endLine) \($0.name)" }
        if symbols.count > maxEntries { lines.append("… 외 \(symbols.count - maxEntries)개") }
        let text = """
            [ContextOS] 파일 내용은 아직 전달되지 않았습니다. \(paths.shown(path))는 \(lineCount)줄(약 \(source.count)자)이라 선언 목차를 먼저 드립니다.
            필요한 구간은 Read에 offset·limit를 넣어 읽으세요. 전체가 필요하면 같은 Read를 한 번 더 호출하면 그대로 읽힙니다.
            \(lines.joined(separator: "\n"))
            """
        return text.count * 4 <= source.count ? text : nil
    }

    private static func resolved(_ path: String) -> String? {
        guard let pointer = Darwin.realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}
