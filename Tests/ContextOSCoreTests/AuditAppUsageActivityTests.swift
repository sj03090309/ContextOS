import Foundation
import Darwin
import Testing
import ContextOSUsage
@testable import ContextOSCore

@Suite("Audit: agent activity", .serialized)
struct AuditAppUsageActivityTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func directory(_ prefix: String = "au") throws -> URL {
        // Short: a Unix socket path holds 103 bytes.
        let url = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }
    private func record(_ type: String, _ text: String, _ seconds: Double, stop: String? = nil,
                        extra: [String: Any] = [:]) -> [String: Any] {
        var message: [String: Any] = ["content": text]
        if let stop { message["stop_reason"] = stop }
        var value: [String: Any] = ["type": type, "message": message,
            "timestamp": ISO8601DateFormatter().string(from: now.addingTimeInterval(seconds))]
        value.merge(extra) { _, new in new }
        return value
    }
    private func state(_ records: [[String: Any]]) -> SessionActivityStatus {
        var state = SessionTurnState()
        for record in records { SessionActivityTracker.consume(record, state: &state, now: now) }
        return state.status(session: "s", agent: "Claude Code", now: now)
    }

    @Test("Local commands after a finished turn are not work, a custom command that is answered is")
    func localCommands() {
        let finished = [record("user", "do it", -100), record("assistant", "done", -90, stop: "end_turn")]
        let model = [record("user", "<command-name>/model</command-name>", -30),
                     record("user", "<local-command-stdout>Set model</local-command-stdout>", -30)]
        #expect(state(finished + model).phase == .completed)
        #expect(state(model).phase == .unknown)
        #expect(state(finished + [record("user", "<bash-input>ls</bash-input>", -20)]).phase == .completed)
        #expect(state(finished + [record("user", "This session is being continued", -20, extra: ["isCompactSummary": true])]).phase == .completed)

        let custom = state(finished + [record("user", "<command-message>review</command-message>", -10, extra: ["isMeta": true]),
                                       record("assistant", "looking", -5)])
        #expect(custom.phase == .working)
        #expect(custom.startedAt == now.addingTimeInterval(-10))
        // A prompt typed after a command starts its own turn, at its own time.
        let prompted = state(finished + model + [record("user", "next", -8), record("assistant", "ok", -5)])
        #expect(prompted.phase == .working)
        #expect(prompted.startedAt == now.addingTimeInterval(-8))
        // A command entered during a turn changes nothing about that turn.
        let during = state([record("user", "go", -40)] + model + [record("assistant", "still", -5)])
        #expect(during.phase == .working)
        #expect(during.startedAt == now.addingTimeInterval(-40))
    }

    @Test("A linked log folder is refused by events as it is by the scan")
    func linkedLogFolder() throws {
        let home = try directory(), real = try directory()
        defer { for url in [home, real] { try? FileManager.default.removeItem(at: url) } }
        let project = real.appendingPathComponent("projects/p", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let log = project.appendingPathComponent("a.jsonl")
        try Data("{}\n".utf8).write(to: log)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".claude"), withDestinationURL: real)
        let monitor = AgentActivityMonitor(home: home)
        monitor.rescan()
        #expect(monitor.sessionLogs.isEmpty)
        let reported = try #require(realpath(log.path, nil)); defer { free(reported) }
        #expect(!monitor.noteWrite(atPath: String(cString: reported)))
        #expect(monitor.sessionLogs.isEmpty)
    }

    @Test("A logo is never taken through a linked folder")
    func linkedLogoFolder() throws {
        let root = try directory(), outside = try directory()
        defer { for url in [root, outside] { try? FileManager.default.removeItem(at: url) } }
        try Data("outside".utf8).write(to: outside.appendingPathComponent("logo.png"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("public"), withDestinationURL: outside)
        #expect(ProjectLogo.find(in: root) == nil)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src/app"), withIntermediateDirectories: true)
        try Data("own".utf8).write(to: root.appendingPathComponent("src/app/icon.png"))
        #expect(ProjectLogo.find(in: root)?.path.hasSuffix("src/app/icon.png") == true)
    }

    // MARK: - Receiver

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [ObservationBridgeEvent] = []
        func add(_ event: ObservationBridgeEvent) { lock.withLock { values.append(event) } }
        func count(_ match: (ObservationBridgeEvent) -> Bool) -> Int { lock.withLock { values.filter(match).count } }
        var ready: Int { count { if case .ready = $0 { true } else { false } } }
        private var owned = 0
        func own() { lock.withLock { owned += 1 } }
        var withoutReceiver: Int { lock.withLock { owned } }
        var failed: Int { count { if case .failed = $0 { true } else { false } } }
        var packets: Int { count { if case .packet = $0 { true } else { false } } }
        var disconnected: Int { count { if case .disconnected = $0 { true } else { false } } }
    }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }
    private func connect(_ path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in path.utf8CString.withUnsafeBytes { target.copyBytes(from: $0) } }
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        return fd
    }
    private func packets(_ sequences: ClosedRange<Int>) -> Data {
        Data(sequences.map { #"{"version":1,"editor":"vscode","nonce":"12345678-1234-1234-1234-123456789abc","sequence":\#($0),"kind":"heartbeat"}"# + "\n" }
            .joined().utf8)
    }

    @Test("Packets that queued up during a pause are all taken; the rate limit still ends a flood")
    func queuedPackets() async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let events = Events(), server = ObservationBridgeServer { events.add($0) }
        defer { server.stopSynchronously() }
        server.start(directory: folder)
        try await wait { events.ready == 1 }
        let fd = connect(folder.appendingPathComponent("observations.sock").path); defer { close(fd) }
        let six = packets(1...6)
        #expect(six.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == six.count)
        try await wait { events.packets == 6 }
        #expect(events.packets == 6 && events.disconnected == 0)
        let flood = packets(7...106)
        _ = flood.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        try await wait { events.disconnected == 1 }
        #expect(events.disconnected == 1 && events.packets <= 64)
    }

    @Test("Peers that vanish before they are accepted cannot end the process")
    func vanishedPeers() async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let events = Events(), server = ObservationBridgeServer { events.add($0) }
        defer { server.stopSynchronously() }
        server.start(directory: folder)
        try await wait { events.ready == 1 }
        let path = folder.appendingPathComponent("observations.sock").path
        let one = packets(1...1)
        for _ in 0..<40 {
            let fd = connect(path)
            _ = one.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            close(fd)
            server.publish(EstimatedActivitySnapshot(now: now))
        }
        // The receiver still serves the next editor.
        try await Task.sleep(for: .milliseconds(50))
        let before = events.packets
        let fd = connect(path); defer { close(fd) }
        _ = one.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        try await wait { events.packets > before }
        #expect(events.packets > before)
    }

    @Test("A path too long for a socket still grants ownership of the activity file")
    func longSocketPath() async throws {
        let base = try directory(); defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent(String(repeating: "n", count: 100), isDirectory: true)
        let events = Events(), server = ObservationBridgeServer { events.add($0) } withoutReceiver: { events.own() }
        server.start(directory: folder)
        try await wait { events.withoutReceiver + events.failed > 0 }
        #expect(events.withoutReceiver == 1 && events.failed == 0 && events.ready == 0)
        // Ownership stays exclusive although there is no socket.
        let others = Events(), other = ObservationBridgeServer { others.add($0) } withoutReceiver: { others.own() }
        other.start(directory: folder)
        try await wait { others.failed == 1 }
        #expect(others.failed == 1 && others.withoutReceiver == 0)
        other.stopSynchronously(); server.stopSynchronously()
        let third = Events(), next = ObservationBridgeServer { third.add($0) } withoutReceiver: { third.own() }
        next.start(directory: folder)
        try await wait { third.withoutReceiver == 1 }
        #expect(third.withoutReceiver == 1)
        next.stopSynchronously()
    }

    @Test("A damaged activity file is kept under another name, a link is left alone")
    func damagedActivityFile() throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("activity-day-v1.json")
        for (index, bytes) in [Data(), Data("{\"later\":1}".utf8), Data(repeating: 32, count: 20_000)].enumerated() {
            try bytes.write(to: file)
            #expect(throws: (any Error).self) { try EstimatedActivityStore.read(from: file) }
            let at = now.addingTimeInterval(Double(index))
            #expect(try EstimatedActivityStore.readSettingDamagedAside(from: file, now: at) == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try Data(contentsOf: file.appendingPathExtension("unreadable-\(1_800_000_000 + index)")) == bytes)
        }
        let value = EstimatedActivitySnapshot(now: now, estimatedNanoseconds: 5, phase: .paused)
        try EstimatedActivityStore.write(value, to: file)
        #expect(try EstimatedActivityStore.readSettingDamagedAside(from: file)?.estimatedNanoseconds == 5)
        let link = folder.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: (any Error).self) { try EstimatedActivityStore.readSettingDamagedAside(from: link) }
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}
