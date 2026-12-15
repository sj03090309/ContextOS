import Foundation

/// Decides when a project's Finder / Terminal chips may act on its path.
///
/// A project path comes from agent logs, so it can name a regular file, an
/// executable or a script. Handing such a path to Terminal.app runs or opens it
/// instead of starting a shell in a folder; only an existing directory is safe.
enum ProjectActionPolicy {
    /// The path exists and is a directory (a link to a directory counts).
    static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// A plain source file inside a project, safe to hand to the default app:
    /// not a directory, a link, a FIFO or a device.
    static func isPlainFile(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }
}
