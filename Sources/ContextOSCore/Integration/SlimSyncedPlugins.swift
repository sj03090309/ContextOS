import Foundation
import Darwin

/// A claude.ai plugin Claude Code syncs into `~/.claude/plugins/synced`: the
/// name in its manifest (`enabledPlugins` takes it as `<name>@synced`) and
/// its skill folder names. Nothing else is read: its `.mcp.json` (server
/// addresses and headers) is never opened.
struct SyncedPlugin: Equatable, Sendable {
    var name: String
    var skills: Set<String> = []
}

/// `~/.claude/plugins/synced/<bucket>/<folder>/.claude-plugin/plugin.json`,
/// the folder named after the plugin or an id. Links are not followed, and
/// two folders with one name are one plugin.
enum SyncedPlugins {
    static let maxFolders = 500
    static let maxManifest = 64 << 10

    static func list(home: URL) -> [SyncedPlugin] {
        var found: [String: Set<String>] = [:]
        var budget = maxFolders
        for bucket in folders(home.appendingPathComponent(".claude/plugins/synced")) {
            for folder in folders(bucket) {
                guard budget > 0 else { break }
                budget -= 1
                guard realDirectory(folder.appendingPathComponent(".claude-plugin")),
                      let name = manifestName(folder.appendingPathComponent(".claude-plugin/plugin.json")) else { continue }
                let skills = folders(folder.appendingPathComponent("skills")).map(\.lastPathComponent).filter(Slim.plainName)
                found[name, default: []].formUnion(skills)
            }
        }
        return found.map { SyncedPlugin(name: $0.key, skills: $0.value) }.sorted { $0.name < $1.name }
    }

    /// Folders in `url`, hidden ones and links left out.
    private static func folders(_ url: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        return urls.filter { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func realDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// The manifest's `name`, when it is a plain name; a link, a file over
    /// `maxManifest` or anything else that is not one is skipped.
    static func manifestName(_ url: URL) -> String? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (1...Int64(maxManifest)).contains(Int64(info.st_size)) else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        var count = 0
        while count < bytes.count {
            let read = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + count, $0.count - count) }
            if read < 0, errno == EINTR { continue }
            guard read > 0 else { break }
            count += read
        }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(bytes[..<count]))) as? [String: Any],
              let name = object["name"] as? String, Slim.plainName(name) else { return nil }
        return name
    }
}
