import Foundation

/// Finds the image a project uses as its own logo — its app icon, favicon or
/// logo file — so the dashboard can show that instead of a letter.
///
/// Conventional places are checked first, then a shallow search that skips
/// dependency and build folders, so a monorepo's `frontend/public/favicon.ico`
/// is found without walking `node_modules`. Nothing is decoded here: this only
/// names a file, and the app decides whether it can draw it. A candidate that is
/// a link, not a regular file, or over `maximumBytes` counts as no logo.
public enum ProjectLogo {

    /// Largest logo image read. A real icon is a few hundred KB at most.
    public static let maximumBytes = BoundedFile.maximumImageBytes

    /// The bytes of a logo file `find` named, re-checked as the file is opened
    /// (no link, regular file, within `maximumBytes`); nil means "no logo".
    public static func imageData(at url: URL) -> Data? {
        BoundedFile.data(atPath: url.path, maximumBytes: maximumBytes)
    }

    /// Paths that are a project's logo by convention, best first.
    static let conventional = [
        "AppIcon.icns",
        "assets/icon.png", "assets/logo.png", "icon.png", "logo.png",
        "public/apple-touch-icon.png", "public/logo512.png", "public/logo192.png",
        "public/icon.png", "public/logo.png",
        "app/apple-icon.png", "app/icon.png", "src/app/apple-icon.png", "src/app/icon.png",
        "static/logo.png", "static/icon.png", "resources/icon.png", "build/icon.png",
        "public/favicon.png", "public/favicon.ico", "app/favicon.ico", "src/app/favicon.ico",
        "static/favicon.ico", "favicon.ico",
        "public/favicon.svg", "public/logo.svg", "logo.svg", "assets/logo.svg", "icon.svg"
    ]

    /// File names worth picking up a few levels down, ranked: big, deliberate
    /// icons before 16px favicons, raster before SVG.
    static let ranked: [String: Int] = [
        "AppIcon.icns": 0, "apple-touch-icon.png": 0, "logo512.png": 1,
        "icon.png": 2, "logo.png": 2, "apple-icon.png": 2, "logo192.png": 3,
        "favicon.png": 4, "favicon.ico": 5,
        "icon.svg": 6, "logo.svg": 6, "favicon.svg": 7
    ]

    /// Folders that hold other people's files, or build output, never the
    /// project's own logo.
    static let skipped: Set<String> = [
        "node_modules", ".git", ".build", "build", "dist", "out", "DerivedData", "Pods",
        "vendor", ".next", "target", ".venv", "venv", "__pycache__", "coverage",
        ".turbo", ".cache", "Carthage", ".gradle", "tmp"
    ]

    /// The best logo file in `root`, or nil when the project has none.
    public static func find(in root: URL, maxDepth: Int = 3) -> URL? {
        let fm = FileManager.default
        var realFolders: [String: Bool] = ["": true]
        /// Whether every folder of `path` below the root is a folder, not a link.
        func isReal(_ path: String) -> Bool {
            if let known = realFolders[path] { return known }
            let parent = (path as NSString).deletingLastPathComponent
            let real = isReal(parent) && FileStatus(path: root.appendingPathComponent(path).path)?.isDirectory == true
            realFolders[path] = real
            return real
        }
        for relative in conventional where isReal((relative as NSString).deletingLastPathComponent) {
            let url = root.appendingPathComponent(relative)
            if isFile(url) { return url }
        }

        var best: (url: URL, rank: Int, depth: Int)?
        func consider(_ url: URL, rank: Int, depth: Int) {
            if best == nil || (rank, depth) < (best!.rank, best!.depth) { best = (url, rank, depth) }
        }
        var queue: [(URL, Int)] = [(root, 0)]
        var visited = 0
        // Bounded twice over — by depth and by directories read — so a huge
        // tree costs a few milliseconds at most.
        while !queue.isEmpty, visited < 400 {
            let (dir, depth) = queue.removeFirst()
            visited += 1
            guard let entries = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles])
            else { continue }
            for entry in entries {
                let name = entry.lastPathComponent
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                // A link could point anywhere on disk; it is never a project's own logo.
                if values?.isSymbolicLink == true { continue }
                let isDirectory = values?.isDirectory ?? false
                if isDirectory {
                    if name == "AppIcon.appiconset", let largest = largestPNG(in: entry) {
                        consider(largest, rank: 0, depth: depth)
                    } else if depth < maxDepth || name.hasSuffix(".xcassets"), !skipped.contains(name),
                              !name.hasSuffix(".app"), !name.hasSuffix(".framework") {
                        queue.append((entry, depth + 1))
                    }
                } else if let rank = ranked[name], isFile(entry) {
                    consider(entry, rank: rank, depth: depth)
                }
            }
        }
        return best?.url
    }

    /// An Xcode icon set holds one PNG per size; the biggest draws best.
    private static func largestPNG(in iconSet: URL) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: iconSet, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "png" && isFile($0) }
            .max { size($0) < size($1) }
    }

    private static func size(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    /// A regular file within the size limit; links, FIFOs and directories are not logos.
    private static func isFile(_ url: URL) -> Bool {
        BoundedFile.isUsable(atPath: url.path, maximumBytes: maximumBytes)
    }
}
