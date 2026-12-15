import Foundation

/// Reads a file the repository (or a download) chose, without trusting it.
///
/// A project can hold a symlink, a FIFO or a multi-gigabyte file under the name
/// of a manifest or a logo. These helpers open only regular files, never follow
/// a final symbolic link, and refuse anything over a byte limit, so reading
/// `.git/config`, `Package.swift` or an icon cannot hang or exhaust memory.
enum BoundedFile {
    /// Settings and manifests (`.git/config`, `Package.swift`).
    static let maximumConfigBytes = 1_000_000
    /// Logo and icon images.
    static let maximumImageBytes = 5_000_000

    /// A regular file (not a link, FIFO or device) no larger than `maximumBytes`.
    /// Metadata only; use `data` to read it, which re-checks on the open file.
    static func isUsable(atPath path: String, maximumBytes: Int) -> Bool {
        guard let status = FileStatus(path: path) else { return false }
        return status.isRegular && status.size <= maximumBytes
    }

    /// The file's bytes, or nil if it is missing, not a regular file, reached
    /// through a final symlink, or larger than `maximumBytes`.
    static func data(atPath path: String, maximumBytes: Int) -> Data? {
        // O_NONBLOCK so opening a FIFO cannot wait for a writer.
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, Int(info.st_size) <= maximumBytes else { return nil }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 { return nil }
            if count == 0 { break }
            // The file may have grown since fstat.
            guard result.count + count <= maximumBytes else { return nil }
            result.append(contentsOf: buffer[0..<count])
        }
        return result
    }

    /// `data` decoded as UTF-8; nil when the bytes are not valid text.
    static func text(atPath path: String, maximumBytes: Int) -> String? {
        data(atPath: path, maximumBytes: maximumBytes).flatMap { String(data: $0, encoding: .utf8) }
    }
}
