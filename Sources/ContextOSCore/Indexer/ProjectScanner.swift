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
        var stack: [(url: URL, relative: String, scopes: [IgnoreScope])] = [(scanRoot, "", Self.enclosingScopes(of: scanRoot))]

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
                Self.ignored(path, isDirectory: isDirectory, by: scopes)
            }

            // Names in this listing, built only when a context-dependent
            // directory name (`build`, `vendor`, …) needs its siblings.
            var siblingNames: Set<String>?
            func hasSibling(_ name: String) -> Bool {
                if siblingNames == nil { siblingNames = Set(entries.map(\.lastPathComponent)) }
                return siblingNames!.contains(name)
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
                let component = name.utf8.allSatisfy { $0 < 0x80 } ? name
                    : Self.recordedName(name, in: dir.path, info: info)
                let relative = dirRelative.isEmpty ? component : dirRelative + "/" + component

                if kind == S_IFDIR {
                    if filter.shouldSkipDirectory(named: name, atRoot: dirRelative.isEmpty, sibling: hasSibling,
                                                  child: { Self.exists(entry.path + "/" + $0) }) { continue }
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

    /// One `.gitignore` and where it stands: below the project root (`prefix`
    /// is removed from a project-relative path) or above it (`lead` is added).
    private struct IgnoreScope {
        var prefix = ""
        var lead = ""
        var matcher: GitignoreMatcher
    }

    private static func ignored(_ path: String, isDirectory: Bool, by scopes: [IgnoreScope]) -> Bool {
        var ignored = false
        for scope in scopes where path.hasPrefix(scope.prefix) {
            if let decision = scope.matcher.decision(scope.lead + path.dropFirst(scope.prefix.count), isDirectory: isDirectory) {
                ignored = decision
            }
        }
        return ignored
    }

    /// The `.gitignore` files between the top of the enclosing repository and
    /// the project, outermost first, as Git applies them. Only those files are
    /// read outside the project. A project that is itself ignored there (a
    /// scratch checkout) was opened on purpose, so those rules are left out
    /// rather than hiding all of it.
    private static func enclosingScopes(of root: URL) -> [IgnoreScope] {
        let project = root.path
        var folders: [String] = [], folder = project
        while !exists(folder + "/.git") {
            let parent = (folder as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != folder, parent != "/" else { return [] }
            folder = parent
            folders.append(folder)
        }
        var scopes: [IgnoreScope] = []
        for folder in folders.reversed() where exists(folder + "/.gitignore") {
            guard let matcher = GitignoreMatcher.load(projectRoot: URL(fileURLWithPath: folder, isDirectory: true)) else { continue }
            let lead = String(project.dropFirst(folder.count + 1)) + "/"
            scopes.append(IgnoreScope(lead: lead.precomposedStringWithCanonicalMapping, matcher: matcher))
        }
        guard !scopes.isEmpty else { return [] }
        // Is the project folder, or a folder on the way to it, ignored?
        var on = project
        while on != folder {
            var hidden = false
            for scope in scopes {
                let base = String(project.dropLast(scope.lead.count - 1)) // the scope's folder with its slash
                guard on.hasPrefix(base) else { continue }
                hidden = scope.matcher.decision(String(on.dropFirst(base.count)), isDirectory: true) ?? hidden
            }
            if hidden { return [] }
            on = (on as NSString).deletingLastPathComponent
        }
        return scopes
    }

    /// Whether anything (file, directory or link) is at `path`, not following links.
    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// The spelling a non-ASCII name is indexed and delivered under.
    ///
    /// Precomposed (NFC) is what people type, what Git reports and what
    /// `.gitignore` patterns are written in, and a reader spends fewer tokens
    /// on it than on the decomposed form a name can have on disk (a Hangul
    /// syllable is one code point composed, two or three decomposed). It is
    /// used only when the volume resolves that spelling to this very file, so
    /// a recorded path always opens; otherwise the name stays as listed.
    private static func recordedName(_ name: String, in directory: String, info: stat) -> String {
        let composed = name.precomposedStringWithCanonicalMapping
        if composed.utf8.elementsEqual(name.utf8) { return name }
        var other = stat()
        guard lstat(directory + "/" + composed, &other) == 0,
              other.st_ino == info.st_ino, other.st_dev == info.st_dev else { return name }
        return composed
    }
}
