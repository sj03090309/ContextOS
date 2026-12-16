import Foundation
import Darwin

/// The main worktree behind a linked git worktree, found from git's own files
/// (no `git` process). Used for one thing only: where project memory lives, so
/// a note remembered in a worktree outlives `git worktree remove`. Every other
/// read stays inside the project root through `ProjectFileAccess`.
///
/// A linked worktree's root holds a `.git` *file*, `gitdir: <main>/.git/worktrees/<name>`.
/// That folder's `commondir` names `<main>/.git`, and its `gitdir` names the
/// worktree's `.git` file back. All three must agree, the main root and its
/// `.git` must be real directories (not links), and none of the files read may
/// be a link; otherwise the project keeps its own memory as before.
enum LinkedWorktree {
    static let maximumPointerBytes = 4_096

    /// The main worktree's root for `root` (already resolved, as
    /// `ProjectFileAccess.root` is), or nil when `root` is not a linked worktree.
    static func mainRoot(of root: URL) -> URL? {
        let root = URL(fileURLWithPath: lexical(root.path), isDirectory: true)
        guard let pointer = smallFile(root.appendingPathComponent(".git").path),
              let value = gitdirValue(pointer) else { return nil }
        let gitdir = resolve(value, against: root)
        let worktrees = gitdir.deletingLastPathComponent()
        guard worktrees.lastPathComponent == "worktrees", isRealDirectory(gitdir.path),
              let commonValue = smallFile(gitdir.appendingPathComponent("commondir").path)?.firstLine,
              !commonValue.isEmpty else { return nil }
        let common = resolve(commonValue, against: gitdir)
        // A bare repository (`repo.git`) has no main worktree to share with.
        guard common.path == worktrees.deletingLastPathComponent().path, common.lastPathComponent == ".git",
              let backValue = smallFile(gitdir.appendingPathComponent("gitdir").path)?.firstLine,
              !backValue.isEmpty, samePlace(resolve(backValue, against: gitdir), root.appendingPathComponent(".git"))
        else { return nil }
        let main = common.deletingLastPathComponent()
        guard main.path != root.path, main.path != "/", isRealDirectory(main.path), isRealDirectory(common.path) else {
            return nil
        }
        return main
    }

    /// `gitdir: <path>` on the first line.
    private static func gitdirValue(_ text: String) -> String? {
        let line = text.firstLine
        guard line.hasPrefix("gitdir:") else { return nil }
        let value = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// An absolute path as written, or one relative to `base`, with `.` and
    /// `..` removed by text alone (no link is looked up).
    private static func resolve(_ value: String, against base: URL) -> URL {
        URL(fileURLWithPath: lexical(value.hasPrefix("/") ? value : base.path + "/" + value))
    }

    /// `.`, `..` and empty components removed from an absolute path, as text.
    /// (Foundation's `standardizedFileURL` also rewrites `/private/var` to
    /// `/var`, which would no longer compare equal to a resolved root.)
    static func lexical(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            if part == "." { continue }
            if part == ".." { _ = parts.popLast(); continue }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Whether two paths name the same file. The worktree's root came through
    /// `realpath` while git may have written `/var/...` for `/private/var/...`,
    /// so the parent folders are compared resolved; the file names must match.
    private static func samePlace(_ a: URL, _ b: URL) -> Bool {
        guard a.lastPathComponent == b.lastPathComponent else { return false }
        func real(_ url: URL) -> String? {
            guard let pointer = Darwin.realpath(url.deletingLastPathComponent().path, nil) else { return nil }
            defer { free(pointer) }
            return String(cString: pointer)
        }
        guard let left = real(a), let right = real(b) else { return false }
        return left == right
    }

    private static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// A small regular file's text, never through a link.
    private static func smallFile(_ path: String) -> String? {
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= maximumPointerBytes else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(info.st_size))
        let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        guard count > 0 else { return nil }
        return String(bytes: buffer.prefix(count), encoding: .utf8)
    }
}

private extension String {
    var firstLine: String {
        (split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
