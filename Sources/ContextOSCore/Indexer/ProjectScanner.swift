import Foundation
import Darwin

/// A filesystem file discovered during a scan, before its content is read.
public struct ScannedFile: Sendable {
    public var absoluteURL: URL
    public var relativePath: String
    public var language: Language
    public var byteSize: Int
    public var modifiedAt: Double
    public var changeStamp: String? = nil
}

/// Walks a project tree, pruning ignored directories, and yields candidate files.
public struct ProjectScanner: Sendable {

    public let filter: FileFilter

    public init(filter: FileFilter = FileFilter()) {
        self.filter = filter
    }

    /// Recursively scan `root`, returning files worth indexing.
    ///
    /// Directories that match the filter are pruned wholesale (never descended
    /// into), which is what keeps `node_modules`-style trees cheap.
    public func scan(root: URL) throws -> [ScannedFile] {
        let fm = FileManager.default
        let scanRoot = root.resolvingSymlinksInPath().standardizedFileURL
        guard !SensitiveFilePolicy.isSensitiveRoot(scanRoot) else { throw CocoaError(.fileReadNoPermission) }
        var results: [ScannedFile] = []

        // Explicit stack so we control directory pruning precisely. Each
        // directory carries its project-relative path, so a child's path is one
        // append instead of standardizing and prefix-matching its URL.
        struct IgnoreScope { var prefix: String; var matcher: GitignoreMatcher }
        var stack: [(url: URL, relative: String, scopes: [IgnoreScope])] = [(scanRoot, "", [])]

        while let (dir, dirRelative, inherited) = stack.popLast() {
            let entries: [URL]
            do {
                // Include hidden entries so the filter can decide (e.g. keep .github,
                // drop .git). Hidden-dir pruning happens in `shouldSkipDirectory`.
                entries = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [])
            } catch {
                if dirRelative.isEmpty { throw error }
                continue // unreadable directory — skip, don't abort the whole scan
            }

            var scopes = inherited
            // Most directories have no `.gitignore`; the listing already says so.
            // Compare without case so a case-insensitive volume behaves as before.
            if entries.contains(where: { $0.lastPathComponent.caseInsensitiveCompare(".gitignore") == .orderedSame }),
               let matcher = GitignoreMatcher.load(projectRoot: dir) {
                scopes.append(IgnoreScope(prefix: dirRelative.isEmpty ? "" : dirRelative + "/", matcher: matcher))
            }
            func ignored(_ path: String, isDirectory: Bool) -> Bool {
                var ignored = false
                for scope in scopes where path.hasPrefix(scope.prefix) {
                    if let decision = scope.matcher.decision(String(path.dropFirst(scope.prefix.count)), isDirectory: isDirectory) {
                        ignored = decision
                    }
                }
                return ignored
            }

            for entry in entries {
                // One `lstat` answers type, size and both timestamps. It never
                // follows a link, so reading outside the root, directory cycles,
                // duplicate aliases and special files whose reads could block
                // forever are all skipped here.
                var info = stat()
                guard lstat(entry.path, &info) == 0 else { continue }
                let kind = info.st_mode & S_IFMT
                guard kind != S_IFLNK else { continue }
                let name = entry.lastPathComponent
                // Indexed paths have always used the spelling a standardized
                // file URL reports (decomposed on current systems), whatever
                // form the name has on disk, and an existing index is keyed by
                // it. Only a non-ASCII name can differ, so only it pays for the
                // URL work the walk otherwise avoids.
                let component = name.utf8.allSatisfy { $0 < 0x80 } ? name
                    : Self.lastComponent(of: entry.standardizedFileURL.path, fallback: name)
                let relative = dirRelative.isEmpty ? component : dirRelative + "/" + component

                if kind == S_IFDIR {
                    if filter.shouldSkipDirectory(named: name) { continue }
                    if ignored(relative, isDirectory: true) { continue }
                    stack.append((entry, relative, scopes))
                    continue
                }

                guard kind == S_IFREG else { continue }

                if filter.shouldSkipFile(named: name) { continue }
                if SensitiveFilePolicy.isSensitivePath(relative) { continue }
                if ignored(relative, isDirectory: false) { continue }

                let size = Int(info.st_size)
                if size > filter.maxFileSize { continue }

                let language = Language.detect(fromExtension: entry.pathExtension)

                // Keep nanoseconds as integers; converting ctime to Double can
                // collapse rapid same-size edits into one metadata value.
                let stamp = "\(info.st_dev):\(info.st_ino):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
                let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000

                results.append(
                    ScannedFile(
                        absoluteURL: entry,
                        relativePath: relative,
                        language: language,
                        byteSize: size,
                        modifiedAt: mtime,
                        changeStamp: stamp
                    )
                )
            }
        }

        results.sort { $0.relativePath < $1.relativePath }
        return results
    }

    private static func lastComponent(of path: String, fallback: String) -> String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let slash = trimmed.lastIndex(of: "/") else { return fallback }
        let component = String(trimmed[trimmed.index(after: slash)...])
        return component.isEmpty ? fallback : component
    }
}
