import Foundation

/// Path helpers shared by ranking and module resolution.
public enum PathResolution {

    /// File name without extension, e.g. "src/auth/login.py" → "login".
    public static func stem(of path: String) -> String {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            return String(name[name.startIndex..<dot])
        }
        return name
    }
}
