import Foundation
import Darwin

/// Which folders may be indexed and read as a project.
///
/// Two separate questions:
/// - `isTooBroad`: folders no project index should ever cover (the disk root,
///   the home folder or anything above it, system folders, `~/Library`, agent
///   and credential folders under home). Enforced for every caller through
///   `ProjectFileAccess`, so a prompt hook launched in `~` or a stray
///   `index_project path=/` cannot walk the whole disk.
/// - `check`: an agent-supplied `path` must stay inside the folder the server
///   was started in. Without it, an agent could read any other folder through
///   this tool without the permission prompt its own file tools would show.
public enum ProjectRootPolicy {
    public enum Violation: Error, Equatable, LocalizedError {
        case tooBroad
        case outsideWorkspace

        public var errorDescription: String? {
            switch self {
            case .tooBroad:
                return "이 폴더는 프로젝트로 쓰기에 너무 넓습니다(디스크 루트·홈 폴더·시스템 폴더·~/Library 등). 프로젝트 폴더에서 AI 도구를 시작하거나 path에 프로젝트 폴더를 지정하세요."
            case .outsideWorkspace:
                return "path가 이 서버를 시작한 작업 폴더 밖입니다. 그 프로젝트 폴더에서 AI 도구를 시작하세요. 의도한 것이라면 CONTEXTOS_ALLOWED_ROOTS에 그 폴더를 추가해 서버를 다시 시작하세요(여러 폴더는 :로 구분)."
            }
        }
    }

    /// Environment variable naming extra folders an agent-supplied `path` may use.
    public static let allowedRootsKey = "CONTEXTOS_ALLOWED_ROOTS"

    /// Whole folders refused only as the root itself; their children are projects.
    private static let exactFolders: Set<String> = [
        "/", "/Users", "/Volumes", "/Applications", "/opt", "/tmp", "/var",
        "/private", "/private/var", "/private/tmp"
    ]
    /// Folders refused together with everything under them.
    private static let systemTrees = ["/System", "/Library", "/usr", "/bin", "/sbin", "/etc", "/private/etc", "/dev", "/cores"]
    /// Hidden folders of the home directory that hold agent state, settings or
    /// credentials, refused with everything under them.
    private static let homeTrees = [
        ".claude", ".codex", ".config", ".local", ".cache", ".Trash", ".ssh", ".aws", ".gnupg",
        ".kube", ".docker", ".azure", ".contextos-backups", "Library"
    ]
    /// Under `~/Library` only these hold ordinary project folders.
    private static let libraryProjectFolders = ["Library/Mobile Documents", "Library/CloudStorage"]

    // MARK: - Broad folders

    public static func isTooBroad(_ url: URL) -> Bool {
        isTooBroad(resolved(url), homes: homes())
    }

    static func isTooBroad(_ path: String, homes: [String]) -> Bool {
        if exactFolders.contains(path) { return true }
        if systemTrees.contains(where: { isInside(path, $0) }) { return true }
        for home in homes {
            // The home folder itself and every folder above it.
            if path == home || isInside(home, path) { return true }
            guard isInside(path, home) else { continue }
            let relative = String(path.dropFirst(home.count + 1))
            if libraryProjectFolders.contains(where: { isInside(relative, $0) && relative != $0 }) { continue }
            if homeTrees.contains(where: { isInside(relative, $0) }) { return true }
        }
        return false
    }

    // MARK: - Agent-supplied paths

    /// Throws when `requested` may not be used as a project root.
    /// - Parameters:
    ///   - explicit: the agent passed `path`; without it the root is the working directory.
    ///   - allowedRoots: extra folders an explicit path may be inside of.
    public static func check(requested: URL, workingDirectory: URL, explicit: Bool,
                             allowedRoots: [URL] = allowedRootsFromEnvironment()) throws {
        let homes = homes()
        let root = resolved(requested)
        if isTooBroad(root, homes: homes) { throw Violation.tooBroad }
        guard explicit else { return }

        let cwd = resolved(workingDirectory)
        let allowed = allowedRoots.map(resolved).filter { !isTooBroad($0, homes: homes) }
        if allowed.contains(where: { isInside(root, $0) }) { return }
        if isTooBroad(cwd, homes: homes) {
            // The server was started somewhere that bounds nothing (a GUI
            // client's `/`, or `~`). The folders the user listed are then the
            // whole boundary; without a list, accept only a recognisable
            // project, and from the home folder only one inside it.
            guard allowed.isEmpty, ContextService.looksLikeProjectRoot(requested) else { throw Violation.outsideWorkspace }
            let home = homes.first { isInside(cwd, $0) }
            guard home.map({ isInside(root, $0) }) ?? true else { throw Violation.outsideWorkspace }
            return
        }
        if isInside(root, cwd) { return }
        // The project that encloses the folder the tool was started in.
        if isInside(cwd, root), ContextService.looksLikeProjectRoot(requested) { return }
        throw Violation.outsideWorkspace
    }

    public static func allowedRootsFromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        (environment[allowedRootsKey] ?? "").split(separator: ":").map {
            URL(fileURLWithPath: (String($0) as NSString).expandingTildeInPath)
        }
    }

    // MARK: - Paths

    /// Both the process's home and the account's home, so overriding `HOME`
    /// cannot make the real home folder look like an ordinary project.
    private static func homes() -> [String] {
        var found = [resolved(URL(fileURLWithPath: NSHomeDirectory()))]
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            found.append(resolved(URL(fileURLWithPath: String(cString: directory))))
        }
        return Array(Set(found))
    }

    static func resolved(_ url: URL) -> String {
        if let real = Darwin.realpath(url.path, nil) {
            defer { free(real) }
            return String(cString: real)
        }
        return url.standardizedFileURL.path
    }

    static func isInside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }
}
