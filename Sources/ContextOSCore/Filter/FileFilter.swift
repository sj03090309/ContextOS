import Foundation

/// Decides which paths are worth indexing.
///
/// This is the "Smart File Filter" from the spec: a strong default deny-list
/// (node_modules, .git, build artifacts, …) plus binary detection. The scanner
/// layers the project's root `.gitignore` on top via `GitignoreMatcher`.
public struct FileFilter: Sendable {

    /// Directory names that are excluded wholesale, at any depth.
    public var ignoredDirectories: Set<String>

    /// Common names that are output in some projects and source in others
    /// (`build`, `logs`, `vendor`, …). Excluded directly under the project
    /// root, and deeper only where their ecosystem's marker says so.
    public var generatedDirectoryMarkers: [String: GeneratedMarkers]

    /// File name suffixes that are excluded (lowercased).
    public var ignoredFileSuffixes: Set<String>

    /// Exact file names that are excluded.
    public var ignoredFileNames: Set<String>

    /// Files larger than this (bytes) are skipped as likely generated/vendored.
    public var maxFileSize: Int

    public init(
        ignoredDirectories: Set<String> = FileFilter.defaultIgnoredDirectories,
        generatedDirectoryMarkers: [String: GeneratedMarkers] = FileFilter.defaultGeneratedDirectoryMarkers,
        ignoredFileSuffixes: Set<String> = FileFilter.defaultIgnoredFileSuffixes,
        ignoredFileNames: Set<String> = FileFilter.defaultIgnoredFileNames,
        maxFileSize: Int = 2_000_000
    ) {
        self.ignoredDirectories = ignoredDirectories
        self.generatedDirectoryMarkers = generatedDirectoryMarkers
        self.ignoredFileSuffixes = ignoredFileSuffixes
        self.ignoredFileNames = ignoredFileNames
        self.maxFileSize = maxFileSize
    }

    /// True if a directory (by name) should be skipped entirely.
    public func shouldSkipDirectory(named name: String) -> Bool {
        if name.hasPrefix(".") && name != "." {
            // Hidden dirs are noise for indexing (.git, .cache, .venv, …),
            // with a couple of exceptions worth keeping.
            if FileFilter.keptHiddenDirectories.contains(name) { return false }
            return true
        }
        return ignoredDirectories.contains(name)
    }

    /// True if a directory should be skipped where it is: the name-only rule,
    /// then a name that is output only in context. `atRoot` means directly
    /// under the project root. `sibling` and `child` answer whether an entry
    /// of that name exists next to, or inside, the directory; they are asked
    /// only for one of the context-dependent names, a few `lstat`s at most.
    public func shouldSkipDirectory(named name: String, atRoot: Bool,
                                    sibling: (String) -> Bool, child: (String) -> Bool) -> Bool {
        if shouldSkipDirectory(named: name) { return true }
        guard let markers = generatedDirectoryMarkers[name] else { return false }
        if atRoot { return true }
        return markers.siblings.contains(where: sibling) || markers.contents.contains(where: child)
    }

    /// Where a context-dependent directory name is generated output.
    public struct GeneratedMarkers: Sendable, Equatable {
        /// Entries next to the directory: the project file of the ecosystem
        /// that writes it (`Cargo.toml` beside `target`).
        public var siblings: [String]
        /// Entries inside it that only that tool writes (`pyvenv.cfg`).
        public var contents: [String]
        public init(siblings: [String] = [], contents: [String] = []) {
            self.siblings = siblings; self.contents = contents
        }
    }

    /// True if a file should be skipped, based on name only (cheap pre-check).
    public func shouldSkipFile(named name: String) -> Bool {
        if SensitiveFilePolicy.isSensitivePath(name) { return true }
        if ignoredFileNames.contains(name) { return true }
        let lower = name.lowercased()
        for suffix in ignoredFileSuffixes where lower.hasSuffix(suffix) {
            return true
        }
        return false
    }

    // MARK: - Defaults

    /// Always generated or downloaded, wherever they appear.
    public static let defaultIgnoredDirectories: Set<String> = [
        "node_modules", "bower_components",
        "dist",
        "DerivedData", ".build", "Pods", "Carthage",
        "coverage", "__pycache__", ".pytest_cache",
        ".next", ".nuxt", ".svelte-kit",
        "venv", ".gradle", ".idea", ".vscode"
    ]

    /// Names that are also ordinary source folders (`src/logs/`, `app/build/`
    /// holding code). Below the root they are skipped only beside the
    /// project file of the tool that writes them, or holding its marker.
    /// A project's `.gitignore` still excludes them at any depth.
    public static let defaultGeneratedDirectoryMarkers: [String: GeneratedMarkers] = {
        let javaScript = ["package.json"]
        let gradle = ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"]
        let cache = ["CACHEDIR.TAG"] // written by Cargo, Bazel and others into their output
        return [
            "target": GeneratedMarkers(siblings: ["Cargo.toml", "pom.xml", "build.sbt"],
                                       contents: cache + [".rustc_info.json", "maven-status", "maven-archiver"]),
            "build": GeneratedMarkers(siblings: javaScript + gradle + ["pubspec.yaml", "setup.py", "pyproject.toml"],
                                      contents: cache + ["CMakeCache.txt", ".ninja_log", "intermediates"]),
            "out": GeneratedMarkers(siblings: javaScript + ["tsconfig.json"] + gradle, contents: ["production"]),
            "env": GeneratedMarkers(contents: ["pyvenv.cfg", "conda-meta"]),
            "vendor": GeneratedMarkers(siblings: ["go.mod", "composer.json", "Gemfile"], contents: ["modules.txt", "autoload.php"]),
            "logs": GeneratedMarkers(),
            "tmp": GeneratedMarkers(),
            "temp": GeneratedMarkers()
        ]
    }()

    /// Hidden directories we deliberately keep despite the "skip hidden" rule.
    public static let keptHiddenDirectories: Set<String> = [
        ".github"
    ]

    public static let defaultIgnoredFileSuffixes: Set<String> = [
        // Binaries / archives
        ".o", ".a", ".so", ".dylib", ".dll", ".exe", ".bin", ".class",
        ".zip", ".tar", ".gz", ".7z", ".rar",
        // Images / media
        ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".icns",
        ".svg", ".pdf", ".mp4", ".mov", ".mp3", ".wav",
        // Fonts
        ".ttf", ".otf", ".woff", ".woff2",
        // Lock / generated
        ".lock", ".min.js", ".min.css", ".map",
        // Data blobs
        ".sqlite", ".db", ".pyc"
    ]

    public static let defaultIgnoredFileNames: Set<String> = [
        ".DS_Store", ".gitignore", "package-lock.json", "yarn.lock",
        "pnpm-lock.yaml", "Package.resolved"
    ]
}
