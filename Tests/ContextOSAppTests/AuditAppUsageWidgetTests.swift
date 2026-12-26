import AppKit
import SwiftUI
import Testing
import ContextOSUsage
import ContextOSUsageUI
@testable import ContextOSApp

@Suite("Audit: widget", .serialized)
@MainActor
struct AuditAppUsageWidgetTests {
    private let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3_600)
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aaw-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func snapshot(_ tokens: [Int64?], reading: Bool = false, model: String = "old") -> WidgetUsageSnapshot {
        let start = Calendar.current.startOfDay(for: now)
        return WidgetUsageSnapshot(generatedAt: now, days: tokens.enumerated().map { index, value in
            .init(date: Calendar.current.date(byAdding: .day, value: index - tokens.count + 1, to: start)!, tokens: value)
        }, models: [.init(model, tokens.last.flatMap { $0 } ?? 0)], projects: [.init(model, 1)],
        providers: [.init(name: "Codex", state: reading ? .partial : .ready, isCollecting: reading,
                          issues: reading ? [.readBudget, .unreportedUsage] : nil)])
    }
    private func pixels(_ value: WidgetUsageSnapshot, size: UsageWidgetView.Size = .small, after: TimeInterval = 0, name: String) throws -> Data {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: size == .small ? 158 : 338, height: 158)
        let window = NSWindow(contentRect: frame.offsetBy(dx: -10_000, dy: -10_000), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: UsageWidgetView(snapshot: value, size: size, now: now.addingTimeInterval(after))
            .padding(14).frame(width: frame.width, height: frame.height).background { UsageWidgetBackground() })
        host.sizingOptions = []; host.frame = frame; window.contentView = host
        window.layoutIfNeeded(); host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: frame))
        host.cacheDisplay(in: frame, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        if let path = ProcessInfo.processInfo.environment["CONTEXTOS_DESIGN_QA_DIR"] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appendingPathComponent("widget-\(name).png"))
        }
        return png
    }

    @Test("A partial read after launch keeps the figures already known, and the finished one replaces them")
    func partialRead() throws {
        let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
        try WidgetSnapshotStore.write(snapshot([700, nil, 50]), to: directory)
        // Relaunched: nothing in memory, the first 4 MiB hold part of the week.
        let publisher = WidgetSnapshotPublisher()
        try publisher.publish(snapshot([5, 20, 10], reading: true, model: "new"), to: directory, at: now) {}
        var saved = try #require(WidgetSnapshotStore.read(from: directory))
        #expect(saved.days.map(\.tokens) == [700, 20, 50])
        #expect(saved.models.map(\.name) == ["old"] && saved.projects.map(\.name) == ["old"])
        #expect(saved.providers.first?.isCollecting == true)
        // Today passed what was known: its ranking follows. 700 + 20 + 60 < 5 + 20 + 60 is false, projects stay.
        try publisher.publish(snapshot([5, 20, 60], reading: true, model: "new"), to: directory, force: true, at: now.addingTimeInterval(5)) {}
        saved = try #require(WidgetSnapshotStore.read(from: directory))
        #expect(saved.days.map(\.tokens) == [700, 20, 60])
        #expect(saved.models.map(\.name) == ["new"] && saved.projects.map(\.name) == ["old"])
        // Whole again, and smaller: the read figure wins.
        let whole = snapshot([600, 20, 60], model: "new")
        try publisher.publish(whole, to: directory, at: now.addingTimeInterval(10)) {}
        #expect(WidgetSnapshotStore.read(from: directory) == whole)
    }

    @Test("Known figures are matched by date and never across a time zone")
    func matchedByDate() {
        var stored = snapshot([100, 200])
        stored.days = stored.days.map { .init(date: Calendar.current.date(byAdding: .day, value: -1, to: $0.date)!, tokens: $0.tokens) }
        let fresh = snapshot([1, 2], reading: true, model: "new")
        let merged = WidgetSnapshotPublisher.keepingKnownFigures(fresh, stored: stored)
        #expect(merged.days.map(\.tokens) == [200, 2])
        #expect(merged.models.map(\.name) == ["new"] && merged.projects.map(\.name) == ["new"])
        stored.timeZoneID = "Pacific/Kiritimati"
        #expect(WidgetSnapshotPublisher.keepingKnownFigures(fresh, stored: stored) == fresh)
    }

    @Test("A backlog is caught up sooner while closed, but not on low power")
    func backlogDelay() {
        #expect(UsageRefreshCoalescer.delay(visible: false, conservingEnergy: false, reading: true) == 5)
        #expect(UsageRefreshCoalescer.delay(visible: false, conservingEnergy: false) == 30)
        #expect(UsageRefreshCoalescer.delay(visible: false, conservingEnergy: true, reading: true) == 60)
        #expect(UsageRefreshCoalescer.delay(visible: true, conservingEnergy: false, reading: true) == 1)
    }

    @Test("Switching apps saves at once but reloads only a widget that shows that time")
    func appSwitches() throws {
        for (metric, expected) in [(SmallWidgetMetric.tokens, 1), (.workTimer, 1), (.editorForeground, 21), (.activity, 21)] {
            let directory = try folder(); defer { try? FileManager.default.removeItem(at: directory) }
            let publisher = WidgetSnapshotPublisher()
            var value = snapshot([1, 2]), reloads = 0
            value.smallMetric = metric; value.timing = .init(generatedAt: now, foregroundState: .waitingForEditor)
            try publisher.publish(value, to: directory, at: now) { reloads += 1 }
            for index in 1...20 {
                value.timing?.foregroundState = index.isMultiple(of: 2) ? .waitingForEditor : .running
                #expect(try publisher.publish(value, to: directory, at: now.addingTimeInterval(Double(index) * 20)) { reloads += 1 })
                #expect(WidgetSnapshotStore.read(from: directory) == value)
            }
            #expect(reloads == expected)
        }
    }

    @Test("Paused and never-connected widgets do not turn old, and a reading one compares nothing")
    func states() throws {
        var paused = snapshot([]); paused.models = []; paused.projects = []
        paused.providers = [.init(name: "Codex", state: .paused), .init(name: "Claude Code", state: .paused)]
        let empty = WidgetUsageSnapshot(generatedAt: now)
        #expect(try pixels(paused, name: "paused") == pixels(paused, after: 1_801, name: "paused-later"))
        #expect(try pixels(empty, name: "empty") == pixels(empty, after: 1_801, name: "empty-later"))
        // A figure that is old still says so.
        let ready = snapshot([45, 46])
        #expect(try pixels(ready, name: "ready") != pixels(ready, after: 1_801, name: "ready-later"))
        // Same totals: the reading widget differs from one with a record gap only
        // if it hides the comparison and names its state.
        var reading = snapshot([45_000_000, 3_500_000], reading: true), gap = reading
        gap.providers[0].isCollecting = false
        #expect(try pixels(reading, name: "reading") != pixels(gap, name: "gap"))
        reading.days[0].tokens = 90_000_000
        let other = try pixels(reading, name: "reading-other")
        reading.days[0].tokens = 45_000_000
        #expect(try other == pixels(reading, name: "reading-again"))
    }

    @Test("Another day's activity is not titled today's")
    func oldActivity() throws {
        var value = snapshot([1, 2]); value.smallMetric = .activity
        func at(_ offset: TimeInterval) -> WidgetUsageSnapshot {
            var copy = value; let date = now.addingTimeInterval(offset)
            copy.timing = .init(generatedAt: date, activity: .init(now: date, estimatedNanoseconds: 18_000_000_000_000, phase: .paused))
            return copy
        }
        // Same clock time and figure; only the day differs.
        #expect(try pixels(at(-3_600), name: "activity-today") != pixels(at(-3_600 - 3 * 86_400), name: "activity-3days"))
    }
}
