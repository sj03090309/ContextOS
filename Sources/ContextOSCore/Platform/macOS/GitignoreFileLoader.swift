import Foundation
import Darwin

extension GitignoreMatcher {
    /// File loading belongs to the protected platform adapter; pattern matching
    /// remains available without a filesystem implementation.
    public static func load(projectRoot: URL) -> GitignoreMatcher? {
        guard let data = try? ProjectFileAccess(root: projectRoot).read(".gitignore") else { return nil }
        // Git sets `core.ignorecase` from the volume; 0 means it ignores case.
        let matcher = GitignoreMatcher(contents: data, ignoringCase: pathconf(projectRoot.path, _PC_CASE_SENSITIVE) == 0)
        return matcher.isEmpty ? nil : matcher
    }
}
