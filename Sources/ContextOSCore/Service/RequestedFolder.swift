#if os(macOS) && !CONTEXTOS_PORTABLE_BUILD
import Darwin
import Foundation

public extension ContextService {
    /// Why a folder an agent named under the server's working folder is not
    /// opened as a project of its own; nil when it may be. Asked for as the
    /// root, a folder escapes the rules that leave it out of the project
    /// around it: `.git` was indexed with the credentials in its `config`, and
    /// a folder the project's `.gitignore` excludes was handed over.
    ///
    /// Rules are read from the working folder down to the folder's parent. One
    /// that holds its own `.git` (a worktree, a nested checkout) starts over
    /// there, as git does, so a checkout kept in an ignored folder still opens.
    ///
    /// The ignore rules say nothing when the working folder is not a project (a
    /// home folder whose dotfiles repository ignores everything) or when the
    /// user allowed the folder by name.
    static func refusalToOpen(_ requested: URL, workingDirectory: URL,
                              allowedRoots: [URL] = ProjectRootPolicy.allowedRootsFromEnvironment()) -> String? {
        let root = ProjectRootPolicy.resolved(requested), start = ProjectRootPolicy.resolved(workingDirectory)
        if root.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) {
            return "git 내부 폴더(.git)는 프로젝트로 열지 않습니다. 저장소 폴더를 지정하세요."
        }
        guard root != start, ProjectRootPolicy.isInside(root, start), !ProjectRootPolicy.isTooBroad(workingDirectory),
              !allowedRoots.contains(where: {
                  let allowed = ProjectRootPolicy.resolved($0)
                  return allowed != start && ProjectRootPolicy.isInside(allowed, start) && ProjectRootPolicy.isInside(root, allowed)
              }) else { return nil }
        var folder = start == "/" ? "" : start, base = folder
        var scopes: [(folder: String, matcher: GitignoreMatcher)] = []
        var refusal: String?
        for name in root.dropFirst(folder.count).split(separator: "/") {
            if let matcher = GitignoreMatcher.load(projectRoot: URL(fileURLWithPath: folder.isEmpty ? "/" : folder, isDirectory: true)) {
                scopes.append((folder, matcher))
            }
            folder += "/" + name
            var info = stat()
            if lstat(folder + "/.git", &info) == 0 {
                scopes = []
                refusal = nil
                base = folder
                continue
            }
            guard refusal == nil else { continue }
            var ignored = false
            for scope in scopes {
                let relative = String(folder.dropFirst(scope.folder.count + 1)).precomposedStringWithCanonicalMapping
                ignored = scope.matcher.decision(relative, isDirectory: true) ?? ignored
            }
            if ignored {
                let shown = String(folder.dropFirst(base.count + 1))
                refusal = "이 폴더는 상위 프로젝트의 .gitignore가 제외한 폴더(\(shown))라 열지 않습니다. 의도한 것이라면 그 폴더에서 AI 도구를 시작하세요."
            }
        }
        return refusal
    }
}
#endif
