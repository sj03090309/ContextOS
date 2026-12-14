import Foundation
import Darwin

/// The small per-session files the hook leaves in a project's `.contextos`
/// (`.hook-<session>….json`, `.outline-<hash>`). Nothing reads one again once
/// its session is over, and nothing else removed them.
public enum HookStateFiles {
    static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    static let maximumRemovals = 200

    static func isStateFile(_ name: String) -> Bool {
        (name.hasPrefix(".hook-") && name.hasSuffix(".json")) || name.hasPrefix(".outline-")
    }

    /// Removes state files in `directory` (a real `.contextos`, not a link)
    /// last written more than `maximumAge` ago, `maximumRemovals` at most.
    /// Called when a session's state file is first created, not on every
    /// hook. Only regular files with those names: a link, a folder, the
    /// index and the memory file are never touched. Failures are ignored.
    @discardableResult
    public static func removeStale(in directory: URL, now: Date = Date()) -> Int {
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return 0 }
        defer { Darwin.close(descriptor) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var removed = 0
        for name in names where isStateFile(name) {
            guard removed < maximumRemovals else { break }
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  now.timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec) > maximumAge else { continue }
            if unlinkat(descriptor, name, 0) == 0 { removed += 1 }
        }
        return removed
    }
}
