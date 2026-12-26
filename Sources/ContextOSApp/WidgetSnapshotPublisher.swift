import Foundation
import ContextOSUsage

/// Coalesces ordinary counters while publishing user actions and observation
/// boundaries immediately. State advances only after the shared file is saved.
@MainActor
final class WidgetSnapshotPublisher {
    private var lastPublished: WidgetUsageSnapshot?
    private var lastWrite = Date.distantPast
    private var lastReload = Date.distantPast
    private var pendingPreferenceReload = false

    @discardableResult
    func publish(_ snapshot: WidgetUsageSnapshot, to container: URL, force: Bool = false,
                 preferenceChange: Bool = false,
                 at now: Date = Date(), reload: () -> Void) throws -> Bool {
        // An empty startup placeholder must never replace a real aggregate.
        guard !snapshot.providers.isEmpty else { return false }
        let snapshot = Self.keepingKnownFigures(snapshot, stored: Self.isReading(snapshot)
            ? lastPublished ?? WidgetSnapshotStore.read(from: container) : nil)
        let boundary = lastPublished.map { previous in
            previous.timeZoneID != snapshot.timeZoneID
                || previous.days.last?.date != snapshot.days.last?.date
                || previous.stale(at: now) != snapshot.stale(at: now)
                || Self.collectionStatus(previous) != Self.collectionStatus(snapshot)
                || previous.smallMetric != snapshot.smallMetric
                || previous.showMascot != snapshot.showMascot
        } ?? true
        // Saved at once, so the next timeline is right. A new timeline is only
        // worth asking for when the widget shows that clock: switching apps
        // changes these many times an hour, and WidgetKit's reloads are limited.
        let manual = lastPublished?.timing?.manualState != snapshot.timing?.manualState
        let automatic = lastPublished?.timing?.foregroundState != snapshot.timing?.foregroundState
            || lastPublished?.timing?.activity?.phase != snapshot.timing?.activity?.phase
        let clockShown = switch snapshot.smallMetric ?? .tokens {
        case .tokens: false
        case .workTimer: manual
        case .activity, .editorForeground: automatic
        }
        let writeElapsed = now.timeIntervalSince(lastWrite)
        guard force || preferenceChange || boundary || manual || automatic || writeElapsed >= 60 || writeElapsed < 0 else { return false }

        try WidgetSnapshotStore.write(snapshot, to: container)
        lastPublished = snapshot
        lastWrite = now
        if preferenceChange { pendingPreferenceReload = true }
        let reloadElapsed = now.timeIntervalSince(lastReload)
        if force || preferenceChange || boundary || clockShown || reloadElapsed >= 15 * 60 || reloadElapsed < 0 {
            reload()
            lastReload = now
        }
        return true
    }

    /// WidgetKit may defer requests while the settings app is in front. Ask
    /// once more when the user leaves, after the final preference is on disk.
    /// Ordinary counters and subsequent focus changes never queue this retry.
    func finishPreferenceChanges(at now: Date = Date(), reload: () -> Void) {
        guard pendingPreferenceReload else { return }
        pendingPreferenceReload = false
        reload()
        lastReload = now
    }

    private static func isReading(_ snapshot: WidgetUsageSnapshot) -> Bool {
        !snapshot.isSample && snapshot.providers.contains { $0.isCollecting == true }
    }

    /// After a launch the week is read again from the start, in parts. Until it
    /// is whole, a day already known to hold more keeps that figure; the state
    /// still says the records are being read, and the finished read replaces all.
    static func keepingKnownFigures(_ new: WidgetUsageSnapshot, stored: WidgetUsageSnapshot?) -> WidgetUsageSnapshot {
        guard let stored, !stored.isSample, stored.timeZoneID == new.timeZoneID else { return new }
        var known: [Date: Int64] = [:]
        for day in stored.days { if let tokens = day.tokens { known[day.date] = tokens } }
        var result = new
        for index in result.days.indices {
            guard let before = known[result.days[index].date] else { continue }
            result.days[index].tokens = max(before, result.days[index].tokens ?? 0)
        }
        // Rankings belong to a total: today's follow today, projects the week.
        if let day = new.days.last?.date, let before = known[day], before > new.today ?? 0 {
            result.models = stored.models; result.agents = stored.agents
        }
        if stored.days.last?.date == new.days.last?.date, (stored.weekTotal ?? 0) > (new.weekTotal ?? 0) {
            result.projects = stored.projects
        }
        return result
    }

    private static func collectionStatus(_ snapshot: WidgetUsageSnapshot) -> [UsageProvider] {
        // A new log timestamp alone is an ordinary counter update, not a
        // connection or collection-state transition.
        snapshot.providers.map { provider in
            var status = provider
            status.latestEvent = nil
            return status
        }
    }
}
