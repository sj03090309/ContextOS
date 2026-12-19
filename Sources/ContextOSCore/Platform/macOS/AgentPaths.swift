import Foundation

/// How a project's paths are written for the agent that will use them.
///
/// The index holds paths relative to the project root, and every hook answer
/// printed them that way. A hook's `cwd` is the agent's shell folder, though:
/// after `cd backend`, or in a session started there, `backend/app/models.py`
/// does not open from where the agent stands. A file under the agent's folder
/// is written relative to that folder, any other file with its absolute path
/// — what the agent's own Grep and Glob print. At the project root every path
/// stays exactly as the index holds it.
public struct AgentPaths: Equatable, Sendable {
    /// The project root's path.
    let root: String
    /// The agent's folder relative to the root; empty at the root.
    let folder: String

    /// The agent stands at the project root.
    public static let atRoot = AgentPaths(root: "", folder: "")

    init(root: String, folder: String) {
        self.root = root
        self.folder = folder
    }

    /// A `workingDirectory` that is not inside `projectRoot` counts as the
    /// root: no path is rewritten on a guess.
    public init(projectRoot: URL, workingDirectory: URL) {
        let root = projectRoot.standardizedFileURL.path, folder = workingDirectory.standardizedFileURL.path
        guard folder.hasPrefix(root + "/") else { self = .atRoot; return }
        self.init(root: root, folder: String(folder.dropFirst(root.count + 1)))
    }

    /// A project-relative file path as the agent can open it.
    public func shown(_ path: String) -> String {
        guard !folder.isEmpty else { return path }
        if path.hasPrefix(folder + "/") { return String(path.dropFirst(folder.count + 1)) }
        return root + "/" + path
    }

    /// A project-relative folder (empty for the root) as the agent can `cd`
    /// to it; nil when the agent already stands there.
    func entering(_ target: String) -> String? {
        if target == folder { return nil }
        guard !folder.isEmpty else { return target }
        if target.hasPrefix(folder + "/") { return String(target.dropFirst(folder.count + 1)) }
        return target.isEmpty ? root : root + "/" + target
    }

    /// The project-relative files that the paths written in `text` name when
    /// read from the agent's folder: `src/util.py` typed in `backend` is
    /// `backend/src/util.py` if that file exists. Empty at the root, where a
    /// written path already reads as the index holds it.
    func filesNamedFromHere(in text: String, projectRoot: URL) -> [String] {
        guard !folder.isEmpty else { return [] }
        return TextTokens.fileReferences(in: text).prefix(8).compactMap { reference in
            let written = reference.hasPrefix("./") ? String(reference.dropFirst(2)) : reference
            guard !written.hasPrefix("/"), !written.split(separator: "/").contains("..") else { return nil }
            let path = folder + "/" + written
            var isFolder: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: projectRoot.appendingPathComponent(path).path, isDirectory: &isFolder)
            return exists && !isFolder.boolValue ? path : nil
        }
    }

    /// Whether a project-relative path lies under the agent's folder.
    func holds(_ path: String) -> Bool { !folder.isEmpty && path.hasPrefix(folder + "/") }

    /// The agent's folder and each folder above it, below the root.
    var foldersBelowRoot: [String] {
        var parts = folder.split(separator: "/"), found: [String] = []
        while !parts.isEmpty {
            found.append(parts.joined(separator: "/"))
            parts.removeLast()
        }
        return found
    }
}
