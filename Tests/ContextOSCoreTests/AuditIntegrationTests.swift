import Foundation
import Testing
@testable import ContextOSCore

/// Where the separately made audit fixes meet: the parser's edges and line
/// counts as the index and the ranking use them.
@Suite("Audit integration")
struct AuditIntegrationTests {
    private func project(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString)")
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    @Test("A relative Python import is stored with its dots and resolves to the sibling, not to a namesake")
    func relativePythonImport() throws {
        let root = try project([
            "pyproject.toml": "[project]\nname = \"shop\"\n",
            "shop/orders.py": "from .tariff import rate\n\ndef order_total(x):\n    return x * rate()\n",
            "shop/tariff.py": "def rate():\n    return 3\n",
            "legacy/tariff.py": "def rate():\n    return 9\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        try ContextService().ensureIndexed(projectRoot: root)
        let snapshot = try Indexer.openStore(forProjectRoot: root).snapshot()
        let file = try #require(snapshot.files.first { $0.relativePath == "shop/orders.py" })
        let id = try #require(file.id)
        let edge = try #require(snapshot.importsByFile[id]?.first)
        let modules = ProjectModuleResolver(paths: snapshot.files.map(\.relativePath))
        #expect(modules.resolve(edge.module, from: file.relativePath, language: .python) == "shop/tariff.py")
    }

    @Test("CRLF files are counted by line")
    func crlfLineCount() throws {
        let root = try project(["package.json": "{}", "a.js": "function a() {\r\n  return 1\r\n}\r\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        try ContextService().ensureIndexed(projectRoot: root)
        let files = try Indexer.openStore(forProjectRoot: root).allFiles()
        #expect(files.first { $0.relativePath == "a.js" }?.lineCount == 4)
    }
}
