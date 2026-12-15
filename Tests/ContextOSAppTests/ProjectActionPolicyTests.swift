import Foundation
import Testing
@testable import ContextOSApp

@Suite("Project quick actions")
struct ProjectActionPolicyTests {
    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("contextos-actions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Terminal and Finder chips are for directories only")
    func directoriesOnly() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("run.sh")
        try "#!/bin/sh\n".write(to: file, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("folder-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)

        #expect(ProjectActionPolicy.isDirectory(dir.path))
        #expect(ProjectActionPolicy.isDirectory(link.path))
        #expect(!ProjectActionPolicy.isDirectory(file.path))
        #expect(!ProjectActionPolicy.isDirectory(dir.appendingPathComponent("missing").path))
    }

    @Test("a source file is opened only when it is a plain file")
    func plainFiles() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.swift")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("b.swift")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)

        #expect(ProjectActionPolicy.isPlainFile(file.path))
        #expect(!ProjectActionPolicy.isPlainFile(link.path))
        #expect(!ProjectActionPolicy.isPlainFile(dir.path))
        #expect(!ProjectActionPolicy.isPlainFile(dir.appendingPathComponent("missing").path))
    }
}
