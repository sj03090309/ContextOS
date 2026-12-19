import Foundation
import Testing
@testable import ContextOSCore

/// Nothing writes the instruction block any more; what remains removes one
/// an earlier release left (`RetiredInstruction` holds those bytes).
@Suite("ClaudeIntegration")
struct ClaudeIntegrationTests {

    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("contextos-claude-\(UUID().uuidString)")
            .appendingPathComponent("CLAUDE.md")
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test("remove strips exactly the block and the line break after it")
    func removeStripsBlock() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try write("# 내 규칙\n항상 한국어로 답하기\n" + RetiredInstruction.block746 + "\n## 뒤에 쓴 규칙\n", to: url)

        try ClaudeIntegration.removeInstruction(at: url)
        #expect(try Data(contentsOf: url) == Data("# 내 규칙\n항상 한국어로 답하기\n## 뒤에 쓴 규칙\n".utf8))
    }

    @Test("remove leaves a file without a block as it is, and creates none")
    func removeWithoutBlock() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try ClaudeIntegration.removeInstruction(at: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        try write("# 내 규칙\n", to: url)
        try ClaudeIntegration.removeInstruction(at: url)
        #expect(try Data(contentsOf: url) == Data("# 내 규칙\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(".contextos-backups").path))
    }

    @Test("an earlier release's block is recognised by its bytes, in every length shipped")
    func recognisesShippedBlocks() {
        for block in [RetiredInstruction.block449, RetiredInstruction.block616, RetiredInstruction.block746] {
            #expect(block.hasPrefix(ClaudeIntegration.beginMarker) && block.hasSuffix(ClaudeIntegration.endMarker))
            #expect(ConnectionManager.instructionLeftover("# rules\n" + block + "\n", recorded: nil) == .owned(cleaned: "# rules\n"))
            #expect(ConnectionManager.instructionLeftover("# rules\n" + block.replacingOccurrences(of: "ContextOS를", with: "ContextOS 를") + "\n",
                                                          recorded: nil) == .foreign)
        }
    }
}
