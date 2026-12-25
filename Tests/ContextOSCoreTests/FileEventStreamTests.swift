import XCTest
import Foundation
@testable import ContextOSCore

/// What `FileEventStream` promises about its handler once it is stopped or
/// dropped. A callback that outlived the stream used to read freed memory.
final class FileEventStreamTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        @discardableResult
        func add() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private final class Holder: @unchecked Sendable { var stream: FileEventStream? }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("contextos-events-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func write(_ name: String, in root: URL) throws {
        try Data("x".utf8).write(to: root.appendingPathComponent(name))
    }

    /// A started stream whose first batch keeps the handler busy for a moment.
    private func busyStream(_ root: URL, entered: XCTestExpectation, finished: Counter) throws -> FileEventStream {
        let started = Counter()
        let stream = FileEventStream(paths: [root.path], latency: 0.05) { _ in
            guard started.add() == 1 else { return }
            entered.fulfill()
            Thread.sleep(forTimeInterval: 0.5)
            finished.add()
        }
        XCTAssertTrue(stream.start())
        Thread.sleep(forTimeInterval: 0.3)
        try write("first", in: root)
        return stream
    }

    func testStopReturnsOnlyAfterARunningHandlerFinishes() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let entered = expectation(description: "handler running")
        let finished = Counter()
        let stream = try busyStream(root, entered: entered, finished: finished)
        wait(for: [entered], timeout: 10)
        stream.stop()
        XCTAssertEqual(finished.count, 1, "stop() returned while the handler was still running")
    }

    func testDroppingTheStreamWaitsForARunningHandler() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let entered = expectation(description: "handler running")
        let finished = Counter()
        var stream: FileEventStream? = try busyStream(root, entered: entered, finished: finished)
        XCTAssertNotNil(stream)
        wait(for: [entered], timeout: 10)
        stream = nil
        XCTAssertEqual(finished.count, 1, "the stream went away while its handler was still running")
    }

    func testStopFromTheHandlerReturnsAndEndsDelivery() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let returned = expectation(description: "stop() returned inside the handler")
        let calls = Counter()
        let holder = Holder()
        holder.stream = FileEventStream(paths: [root.path], latency: 0.05) { _ in
            guard calls.add() == 1 else { return }
            holder.stream?.stop()
            holder.stream = nil
            returned.fulfill()
        }
        XCTAssertEqual(holder.stream?.start(), true)
        Thread.sleep(forTimeInterval: 0.3)
        try write("first", in: root)
        wait(for: [returned], timeout: 10)
        try write("second", in: root)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(calls.count, 1)
    }
}
