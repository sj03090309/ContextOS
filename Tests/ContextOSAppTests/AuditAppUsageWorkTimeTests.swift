import AppKit
import Testing
import ContextOSCore
import ContextOSUsage
@testable import ContextOSApp

@Suite("Audit: work time", .serialized)
@MainActor
struct AuditAppUsageWorkTimeTests {
    private final class Clock {
        var tick: UInt64 = 1_000_000_000_000
        var wall = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3_600)
        func advance(_ seconds: UInt64) {
            tick += seconds * 1_000_000_000
            wall = wall.addingTimeInterval(Double(seconds))
        }
    }
    private func controller(_ clock: Clock, distributed: NotificationCenter = NotificationCenter(),
                            suspensions: Set<WorkTimeController.SuspensionReason>? = nil,
                            home: URL? = nil, retry: TimeInterval = 60) -> WorkTimeController {
        WorkTimeController(restoreConnections: false, workspaceNotifications: NotificationCenter(),
                           distributedNotifications: distributed, applicationNotifications: NotificationCenter(),
                           frontmostBundleIdentifier: { "com.apple.dt.Xcode" }, secondsSinceLastInput: { 0 },
                           uptimeNanoseconds: { clock.tick }, now: { clock.wall },
                           initialSuspensions: suspensions, activityHome: home, receiverRetryDelay: retry)
    }
    private func home(_ name: String = "") throws -> URL {
        let url = URL(fileURLWithPath: "/tmp/aw-\(UUID().uuidString.prefix(6))" + name, isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
        return url
    }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test("Starting locked with recording off does not leave the timer or a later opt-in stuck")
    func lockedStartWithRecordingOff() {
        let clock = Clock(), distributed = NotificationCenter()
        let model = controller(clock, distributed: distributed, suspensions: [.screenLock])
        defer { model.reset() }
        model.startManual()
        #expect(!model.manualRunning)
        distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        model.startManual()
        #expect(model.manualRunning)
        model.setForegroundEnabled(true)
        clock.advance(10); model.capture()
        #expect(model.estimatedActivity.estimatedNanoseconds == 10_000_000_000)
    }

    @Test("A value kept from yesterday is not shown as today's")
    func yesterdayIsNotToday() {
        let clock = Clock(), model = controller(clock)
        defer { model.reset() }
        model.setForegroundEnabled(true)
        for _ in 0..<2 { clock.advance(30); model.capture() }
        model.setForegroundEnabled(false)
        clock.advance(3_600)
        #expect(model.todayActivity().estimatedNanoseconds == 60_000_000_000)
        clock.advance(86_400); model.setUIVisible(true)
        #expect(model.todayActivity().estimatedNanoseconds == nil)
        #expect(DashboardDuration.text(model.todayActivity().estimatedNanoseconds) == "—")
    }

    @Test("Without room for the editor socket the time is still measured and saved")
    func longHome() async throws {
        let folder = try home(String(repeating: "n", count: 60)); defer { try? FileManager.default.removeItem(at: folder) }
        let clock = Clock(), model = controller(clock, home: folder)
        defer { model.reset() }
        model.setForegroundEnabled(true)
        try await wait { model.estimatedActivity.phase == .active }
        for _ in 0..<2 { clock.advance(30); model.capture() }
        #expect(model.estimatedActivity.estimatedNanoseconds == 60_000_000_000)
        #expect(model.activityStoreStatus == nil)
        #expect(model.bridgeStatus.contains("시간 기록은 계속"))
        let saved = folder.appendingPathComponent("Library/Application Support/ContextOS/Activity/activity-day-v1.json")
        #expect(try EstimatedActivityStore.read(from: saved) != nil)
    }

    @Test("A receiver that could not start is tried again by itself")
    func retriesReceiver() async throws {
        let folder = try home(); defer { try? FileManager.default.removeItem(at: folder) }
        let candidate = folder.appendingPathComponent("Library/Application Support/ContextOS Observation Candidate")
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        let clock = Clock(), model = controller(clock, home: folder, retry: 0.05)
        defer { model.reset() }
        model.setForegroundEnabled(true)
        try await wait { model.activityStoreStatus != nil }
        #expect(model.activityStoreStatus != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: candidate.path)
        try await wait { model.estimatedActivity.phase == .active }
        #expect(model.estimatedActivity.phase == .active)
        #expect(model.activityStoreStatus == nil)
    }

    @Test("A damaged saved day does not stop today's measurement")
    func damagedDay() async throws {
        let folder = try home(); defer { try? FileManager.default.removeItem(at: folder) }
        let activity = folder.appendingPathComponent("Library/Application Support/ContextOS/Activity")
        try FileManager.default.createDirectory(at: activity, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data().write(to: activity.appendingPathComponent("activity-day-v1.json"))
        let clock = Clock(), model = controller(clock, home: folder)
        defer { model.reset() }
        model.setForegroundEnabled(true)
        try await wait { model.estimatedActivity.phase == .active }
        clock.advance(30); model.capture()
        #expect(model.estimatedActivity.estimatedNanoseconds == 30_000_000_000)
        let names = try FileManager.default.contentsOfDirectory(atPath: activity.path)
        #expect(names.contains { $0.hasPrefix("activity-day-v1.json.unreadable-") })
        #expect(names.contains("activity-day-v1.json"))
    }

    @Test("The manual timer in settings ticks every second while it runs")
    func timerRefresh() async throws {
        let model = WorkTimeController(restoreConnections: false, workspaceNotifications: NotificationCenter(),
                                       distributedNotifications: NotificationCenter(), applicationNotifications: NotificationCenter(),
                                       frontmostBundleIdentifier: { nil })
        defer { model.reset() }
        model.setTimerVisible(true)
        model.startManual()
        try await Task.sleep(for: .milliseconds(1_400))
        #expect((model.snapshot.manualNanoseconds ?? 0) >= 900_000_000)
    }
}
