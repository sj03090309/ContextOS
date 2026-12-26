import Foundation
import Combine
import AppKit
import ContextOSCore
import ContextOSUsage
import WidgetKit

/// Drives the menu-bar **monitor**. Optimization itself runs automatically via
/// the MCP server inside Claude Code — this panel just shows the results:
/// tokens saved, connected AI tools, and AI token usage.
///
/// This object lives for as long as the Mac is on, so nothing in it polls:
/// - Whether an agent is working comes from the hook and heartbeat
///   notifications plus a file-event stream on the session logs. A single
///   one-shot timer covers the moment a quiet window closes.
/// - Savings come from the MCP server's notification; a slow poll is only a
///   safety net, and what rolls "today" over at midnight.
/// - AI usage, agents and the week in code are only ever on screen inside the
///   panel, so they refresh when it opens and while it stays open. Closed, the
///   transcript cache is topped up every few minutes so opening stays instant.
@MainActor
final class DashboardModel: ObservableObject {

    @Published var concurrentUsage = ConcurrentUsageSnapshot() {
        didSet {
            guard concurrentUsage.sessions != oldValue.sessions else { return }
            // Build status groups once per snapshot, not during every render,
            // hover or disclosure. Token totals remain in the collector.
            let providers = Dictionary(grouping: concurrentUsage.sessions, by: \.agent)
            usageSessionGroups = Dictionary(uniqueKeysWithValues: providers.map { provider, sessions in
                (provider, ModelSessionGroup.groups(sessions, provider: provider))
            })
        }
    }
    private(set) var usageSessionGroups: [String: [ModelSessionGroup]] = [:]
    @Published private(set) var agentLogCollectionEnabled = false
    private var collectionGeneration = 0
    private let servicesStarted: Bool
    private let settings: AppSettings
    private var logCollectionSuspended: Bool { backgroundSuspended || !agentLogCollectionEnabled }
    private let concurrentReader = ConcurrentUsageReader()
    private var latestUsageReadAt: Date?
    private let widgetPublisher = WidgetSnapshotPublisher()
    private var pendingWidgetPreferenceChange = false
    private var timeSubscriptions = Set<AnyCancellable>()
    private let tokenRefresh = UsageRefreshCoalescer()
    private var evaluatingWorking = false
    private var pendingWorkingEvaluation = false
    private var rescanningWorking = false
    private var pendingWorkingRescan = false
    private var screensAsleep = false
    private var screenLocked = false
    private var sessionInactive = false
    private var backgroundSuspended: Bool { screensAsleep || screenLocked || sessionInactive }
    private var conservingEnergy: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled || ProcessInfo.processInfo.thermalState == .serious
            || ProcessInfo.processInfo.thermalState == .critical
    }
    nonisolated(unsafe) private var runtimeObservers: [(NotificationCenter, NSObjectProtocol)] = []

    private var latestWidgetUsage: WidgetUsageSnapshot {
        var widget = concurrentUsage.widget
        if let latestUsageReadAt { widget.generatedAt = latestUsageReadAt }
        return widget
    }

    /// Agents whose usage records, recent or all-time, look like a changed format.
    var usageFormatWarningAgents: [String] {
        Array(Set(concurrentUsage.formatWarningAgents).union(historyFormatWarnings)).sorted()
    }

    /// Lines under a usage figure: a format warning, Codex's plan limits.
    /// Empty while log reading is off or the figures are not current.
    func usageNotices(now: Date = Date()) -> [UsageNotice] {
        guard agentLogCollectionEnabled, hasFreshConcurrentUsage(at: now) else { return [] }
        return UsageNotices.lines(warningAgents: usageFormatWarningAgents,
                                  rateLimits: concurrentUsage.codexRateLimits, now: now)
    }

    func hasFreshConcurrentUsage(at now: Date = Date()) -> Bool {
        let widget = latestWidgetUsage
        return widget.isSample || !widget.stale(at: now)
    }

    func shareMeasuredTime(force: Bool = false, timing: WidgetTimeSnapshot? = nil,
                           metric: SmallWidgetMetric? = nil, mascot: Bool? = nil,
                           preferenceChange: Bool = false) {
        // Keep a setting interaction through cold collection or a failed save.
        // The first successful aggregate must carry the final display choice.
        if preferenceChange { pendingWidgetPreferenceChange = true }
        // Do not publish the empty startup placeholder before the first token
        // collection; it could otherwise throttle the first real snapshot.
        guard !concurrentUsage.widget.providers.isEmpty,
              let container = WidgetSnapshotStore.container() else { return }
        var payload = latestWidgetUsage
        payload.timing = timing ?? WorkTimeController.shared.snapshot
        payload.smallMetric = metric ?? WorkTimeController.shared.smallMetric
        payload.showMascot = mascot ?? WorkTimeController.shared.showWidgetMascot
        do {
            let published = try widgetPublisher.publish(payload, to: container, force: force,
                                                        preferenceChange: pendingWidgetPreferenceChange) {
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.kind)
            }
            if published { pendingWidgetPreferenceChange = false }
            if widgetUpdateStatus != nil { widgetUpdateStatus = nil }
        } catch {
            // No path or system error text belongs on screen; the next save retries.
            widgetUpdateStatus = "위젯 갱신 실패 · 위젯이 이전 값을 보여 줄 수 있어요. 다음 집계 때 다시 저장해요."
        }
    }

    /// Set when the last attempt to save the widget's shared snapshot failed.
    @Published private(set) var widgetUpdateStatus: String?

    @Published var connectionBusy = false
    /// ContextOS's own calls, hints and receipts from the local counters.
    @Published var contextUse = ContextUse() { didSet { updateHealth() } }
    /// Index state of the projects agents used ContextOS in, read while a
    /// dashboard is open.
    @Published var indexStatuses: [ProjectIndexStatus] = []
    /// CLI and MCP version agreement in this installation.
    @Published var runtimeCheck: RuntimeCheck = .unknown { didSet { updateHealth() } }
    /// The status line and menu-bar dot, derived from the three facts above.
    @Published private(set) var health: ContextHealth = .unknown
    /// False until tools were looked for once, so "none found" is never a guess.
    @Published private(set) var agentsKnown = false
    /// Reads which tools are present and configured; replaced in tests.
    var detectPresence: @Sendable () -> [DetectedAgent] = { AgentDetector.detect() }
    /// Reads one calendar day's work from Git; nil when it could not be read.
    var readDay: @Sendable (_ day: String) async -> DayDetail? = { await DashboardModel.loadDayDetail($0) }
    /// The last day picked, read again on a refresh; and the newest read of it.
    private var pickedDay: String?
    private var detailRequest = 0
    private var loadingIndexStatus = false
    private var runtimeCheckRunning = false
    @Published var todaySaved = 0
    /// Estimated tokens not sent over the last seven local days, today included.
    @Published var weekSaved = 0
    @Published var totalSaved = 0
    @Published var queryCount = 0
    @Published var aiTokens = 0
    @Published var agents: [DetectedAgent] = [] { didSet { updateHealth() } }
    @Published var connected = false
    /// Token usage grouped by project, broken down per AI agent.
    @Published var projectUsage: [ProjectAIUsage] = []
    /// What the projects left out of `projectUsage` add up to.
    @Published var otherProjects = OtherProjects()
    /// AI tokens per local day (`yyyy-MM-dd`), for the calendar.
    @Published var tokensByDay: [String: Int] = [:]
    /// Code shipped over the last 7 days.
    @Published var week = BuildSummary()
    /// Most recent optimization events, newest first.
    @Published var recent: [UsageEvent] = []
    /// Tokens saved per local day over the last two weeks, for the trend line.
    /// agent → local day → tokens, for the calendar's per-agent split.
    @Published var agentDayTokens: [String: [String: Int]] = [:]
    /// Agents whose all-time records look like a changed log format.
    @Published var historyFormatWarnings: [String] = []
    /// Commits and lines for days picked on the calendar, loaded on demand.
    @Published var dayDetails: [String: DayDetail] = [:]
    /// When the panel's numbers were last brought up to date.
    @Published var lastUpdated: Date?
    @Published private(set) var savingsUnavailable = false
    private var hasSavingsSnapshot = false
    var savingsDisplayAvailable: Bool { hasSavingsSnapshot || !savingsUnavailable }
    var savingsStatus: String? {
        guard savingsUnavailable else { return nil }
        return hasSavingsSnapshot ? "통계 읽기 실패 · 이전 값 유지" : "통계 확인 불가 · 새로고침 필요"
    }
    /// What an agent is doing this minute, for the header. An object of its own
    /// so a turn starting or stopping redraws the header, not the whole panel.
    let live = LiveStatus()
    /// Both renderers derive the work pose and completion cue from these timestamps.
    let mascot = MascotState()

    private lazy var activityMonitor = AgentActivityMonitor()
    private let sessionTracker = SessionActivityTracker()
    private var logEvents: FileEventStream?
    /// The roots `logEvents` was started on, to notice a new one (Codex
    /// installed after launch) and restart the stream.
    private var watchedPaths: [String] = []
    /// Only used when the event stream can't be started: the old rescan poll.
    private var pollTimer: Timer?
    /// Fires when the current verdict's quiet window closes — the only way
    /// `working` can change without an event.
    private var recheckTimer: Timer?
    /// Bumped by every evaluation, so a tail read that finishes after a newer
    /// evaluation has started can't overwrite it.
    private var evaluation = 0

    private var savingsTimer: Timer?
    private var usageTimer: Timer?
    private var dashboardVisibility = DashboardVisibility()
    private var panelOpen: Bool { dashboardVisibility.isVisible }
    private var historyVisible: Bool { dashboardVisibility.showsHistory }
    private var isRefreshingUsage = false
    private var isRefreshingSavings = false
    private var queuedSavingsRefresh: Bool?
    /// A refresh asked for while another was running, run as soon as it ends —
    /// so opening the panel mid-way through a background top-up still gets the
    /// week in code, which the background pass skips.
    private var queuedUsageRefresh: (force: Bool, includeWeek: Bool, priority: TaskPriority)?
    nonisolated(unsafe) private var optimizedObserver: NSObjectProtocol?
    nonisolated(unsafe) private var activityObserver: NSObjectProtocol?
    nonisolated(unsafe) private var startObserver: NSObjectProtocol?
    nonisolated(unsafe) private var stopObserver: NSObjectProtocol?

    /// Usage refresh cadence while the panel is open — its numbers stay live.
    private static let openUsageInterval: TimeInterval = 32
    /// Cadence while it is closed. Nothing on screen depends on it: it only
    /// keeps the transcript parse caught up, so the panel opens on fresh numbers
    /// without having hours of logs to read first.
    private static let closedUsageInterval: TimeInterval = 10 * 60
    /// The savings safety net. Every recorded optimization posts a notification,
    /// which is the real trigger.
    private static let savingsInterval: TimeInterval = 60

    init(startServices: Bool = true, settings: AppSettings = .shared) {
        self.servicesStarted = startServices
        self.settings = settings
        agentLogCollectionEnabled = settings.agentLogsEnabled
        if !agentLogCollectionEnabled { concurrentUsage = Self.pausedUsage() }
        settings.$agentLogsEnabled.dropFirst().removeDuplicates().sink { [weak self] _ in
            // @Published sends before UserDefaults is updated in didSet.
            Task { @MainActor in
                guard let self else { return }
                self.setAgentLogCollectionEnabled(self.settings.agentLogsEnabled)
            }
        }.store(in: &timeSubscriptions)
        guard startServices else { return }
        screensAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        screenLocked = (session?["CGSSessionScreenIsLocked"] as? Bool) ?? false
        observeRuntimeState()
        refreshFast()
        refreshAgentPresence()
        checkRuntime()
        if !logCollectionSuspended { refreshSlow(includeWeek: false, priority: .utility) }
        let center = DistributedNotificationCenter.default()
        // Real-time: the MCP server posts this the instant it records an
        // optimization, so the mascot reacts with no polling lag.
        optimizedObserver = center.addObserver(
            forName: UsageStore.optimizedNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onOptimized() }
        }
        // Hooks wake the monitor; session logs identify which turn changed.
        startObserver = center.addObserver(
            forName: UsageStore.turnStartNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.rescanWorking() }
        }
        // A Stop may belong to a different concurrently open session.
        stopObserver = center.addObserver(
            forName: UsageStore.turnStopNotification, object: nil, queue: .main) { [weak self] _ in
            // Old hooks carry no session identity. A Stop is a request to read
            // the logs, never permission to end every other agent's turn.
            Task { @MainActor in self?.rescanWorking() }
        }
        // A real MCP tool call wakes the log reader; protocol pings do not.
        activityObserver = center.addObserver(
            forName: UsageStore.activityNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateWorking()
                self?.queueTokenRefresh()
            }
        }

        watchSessionLogs()
        rescanWorking()
        scheduleSavingsRefresh()
        scheduleUsageRefresh()
        WorkTimeController.shared.$snapshot.sink { [weak self] value in
            guard let self else { return }
            // The publisher saves a changed state at once, and asks for a new
            // timeline only when the widget shows that figure.
            self.shareMeasuredTime(timing: value)
        }.store(in: &timeSubscriptions)
        WorkTimeController.shared.$smallMetric.dropFirst().removeDuplicates().sink { [weak self] value in
            self?.shareMeasuredTime(force: true, metric: value, preferenceChange: true)
        }.store(in: &timeSubscriptions)
        WorkTimeController.shared.$showWidgetMascot.dropFirst().removeDuplicates().sink { [weak self] value in
            self?.shareMeasuredTime(force: true, mascot: value, preferenceChange: true)
        }.store(in: &timeSubscriptions)
    }

    /// Revocation also invalidates results already being parsed on a worker.
    /// Source logs and stored history remain intact.
    func setAgentLogCollectionEnabled(_ enabled: Bool) {
        guard enabled != agentLogCollectionEnabled else { return }
        collectionGeneration &+= 1
        agentLogCollectionEnabled = enabled
        if !enabled {
            evaluation &+= 1
            tokenRefresh.cancel()
            logEvents?.stop(); logEvents = nil; watchedPaths = []
            [usageTimer, pollTimer, recheckTimer].forEach { $0?.invalidate() }
            usageTimer = nil; pollTimer = nil; recheckTimer = nil
            queuedUsageRefresh = nil
            pendingWorkingEvaluation = false; pendingWorkingRescan = false
            mascot.setWorking(false)
            live.update(.empty)
            aiTokens = 0; projectUsage = []; otherProjects = OtherProjects(); historyFormatWarnings = []
            // Stop observing new logs without hiding the already saved calendar.
            agents = agents.map { agent in
                var agent = agent
                if ManagedAgent(rawValue: agent.name) != nil {
                    agent.usage = .paused
                    agent.detail = nil
                }
                return agent
            }
            week = BuildSummary(); dayDetails = [:]
            latestUsageReadAt = nil
            concurrentUsage = Self.pausedUsage()
            if servicesStarted {
                WorkTimeController.shared.clearAIExecution()
                shareMeasuredTime(force: true)
                refreshFast(forceHistory: true)
            }
        } else if servicesStarted {
            refreshSlow(force: true, includeWeek: panelOpen && historyVisible, priority: .utility)
            watchSessionLogs(); rescanWorking(); scheduleUsageRefresh()
        }
        if servicesStarted { refreshAgentPresence() }
    }

    private static func pausedUsage() -> ConcurrentUsageSnapshot {
        ConcurrentUsageSnapshot(widget: WidgetUsageSnapshot(providers: [
            UsageProvider(name: "Claude Code", state: .paused),
            UsageProvider(name: "Codex", state: .paused)
        ]))
    }

    private func refreshAgentPresence() {
        let detect = detectPresence
        Task {
            let found = await Task.detached(priority: .utility) { detect() }.value
            // Presence/configuration can be shown without opening session logs.
            // While logs are collected this only fills in for the first read.
            if !agentLogCollectionEnabled || !agentsKnown {
                agentsKnown = true
                agents = found
                connected = found.contains { $0.connection.isConfigured }
            }
        }
    }

    /// Coalesce existing log-write notifications; keep the slow timer as a
    /// recovery path. This is not a promise of a fixed physical-display latency.
    private func queueTokenRefresh(reading: Bool = false) {
        guard !logCollectionSuspended else { return }
        // A write that arrived meanwhile must not hold a backlog to its longer delay.
        if reading { tokenRefresh.cancel() }
        tokenRefresh.schedule(after: UsageRefreshCoalescer.delay(visible: panelOpen, conservingEnergy: conservingEnergy,
                                                                 reading: reading)) { [weak self] in
            guard let self else { return }
            self.refreshSlow(includeWeek: false, priority: self.panelOpen ? .userInitiated : .utility)
        }
    }

    deinit {
        let center = DistributedNotificationCenter.default()
        [optimizedObserver, activityObserver, startObserver, stopObserver]
            .compactMap { $0 }.forEach { center.removeObserver($0) }
        for (center, token) in runtimeObservers { center.removeObserver(token) }
    }

    // MARK: - Panel lifecycle

    private func observeRuntimeState() {
        func on(_ center: NotificationCenter, _ name: Notification.Name,
                _ action: @escaping @MainActor (DashboardModel) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            }
            runtimeObservers.append((center, token))
        }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        on(.default, NSApplication.didResignActiveNotification) { model in
            model.widgetPublisher.finishPreferenceChanges {
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.kind)
            }
        }
        on(workspace, NSWorkspace.screensDidSleepNotification) { $0.setSuspension(asleep: true) }
        on(workspace, NSWorkspace.screensDidWakeNotification) { $0.setSuspension(asleep: false) }
        on(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.setSuspension(inactive: true) }
        on(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.setSuspension(inactive: false) }
        on(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.setSuspension(locked: true) }
        on(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.setSuspension(locked: false) }
        on(.default, .NSProcessInfoPowerStateDidChange) { $0.energyPolicyChanged() }
        on(.default, ProcessInfo.thermalStateDidChangeNotification) { $0.energyPolicyChanged() }
        on(.default, .NSCalendarDayChanged) {
            $0.refreshSlow(includeWeek: $0.panelOpen && $0.historyVisible, priority: .utility)
        }
        on(.default, .NSSystemTimeZoneDidChange) {
            $0.refreshSlow(includeWeek: $0.panelOpen && $0.historyVisible, priority: .utility)
        }
    }

    private func energyPolicyChanged() {
        scheduleUsageRefresh()
        if tokenRefresh.isPending { tokenRefresh.cancel(); queueTokenRefresh() }
    }

    private func scheduleSavingsRefresh() {
        savingsTimer?.invalidate()
        guard !backgroundSuspended else { savingsTimer = nil; return }
        savingsTimer = Self.repeating(every: Self.savingsInterval) { [weak self] in self?.refreshFast() }
    }

    private func setSuspension(asleep: Bool? = nil, locked: Bool? = nil, inactive: Bool? = nil) {
        let wasSuspended = backgroundSuspended
        if let asleep { screensAsleep = asleep }
        if let locked { screenLocked = locked }
        if let inactive { sessionInactive = inactive }
        guard backgroundSuspended != wasSuspended else { return }
        if backgroundSuspended {
            tokenRefresh.cancel()
            [usageTimer, savingsTimer, pollTimer, recheckTimer].forEach { $0?.invalidate() }
            usageTimer = nil; savingsTimer = nil; pollTimer = nil; recheckTimer = nil
        } else {
            refreshFast()
            refreshSlow(includeWeek: panelOpen && historyVisible, priority: .utility)
            if !agentLogCollectionEnabled { refreshAgentPresence() }
            watchSessionLogs()
            rescanWorking()
            scheduleUsageRefresh()
            scheduleSavingsRefresh()
        }
    }

    /// The panel just opened: bring everything on it up to date now, then keep
    /// it live while it stays open.
    func panelDidOpen(_ surface: DashboardSurface = .popover) {
        // With collection off nothing else looks at the tools again, and the
        // person may have just connected one or approved Codex's hook.
        if !agentLogCollectionEnabled { refreshAgentPresence() }
        let hadHistory = historyVisible
        guard dashboardVisibility.open(surface) else {
            if historyVisible && !hadHistory { refreshHistory() }
            return
        }
        tokenRefresh.cancel() // opening reads immediately, including pending writes
        rereadDayDetails()
        refreshFast(forceHistory: true)
        refreshSlow(includeWeek: historyVisible, priority: .userInitiated)
        rescanWorking()
        scheduleUsageRefresh()
    }

    /// The panel closed: nothing on it is visible, so drop to the slow cadence.
    func panelDidClose(_ surface: DashboardSurface = .popover) {
        guard dashboardVisibility.close(surface) else { return }
        if tokenRefresh.isPending {
            tokenRefresh.cancel()
            queueTokenRefresh()
        }
        scheduleUsageRefresh()
    }

    func setHistoryVisible(_ visible: Bool, surface: DashboardSurface) {
        let hadHistory = historyVisible
        dashboardVisibility.setHistory(visible, on: surface)
        if historyVisible && !hadHistory { refreshHistory() }
    }

    private func refreshHistory() {
        if agentLogCollectionEnabled { refreshSlow(includeWeek: true, priority: .userInitiated) }
        else { refreshFast(forceHistory: true) }
    }

    private func scheduleUsageRefresh() {
        usageTimer?.invalidate()
        guard !logCollectionSuspended else { usageTimer = nil; return }
        let interval = (panelOpen ? Self.openUsageInterval : Self.closedUsageInterval) * (conservingEnergy ? 2 : 1)
        usageTimer = Self.repeating(every: interval) { [weak self] in
            guard let self else { return }
            if self.panelOpen {
                self.refreshSlow(includeWeek: self.historyVisible, priority: .userInitiated)
            } else {
                // Utility, not background: a panel opened mid-way waits for this
                // pass to finish, and background work can be throttled for long.
                self.refreshSlow(includeWeek: false, priority: .utility)
                self.watchSessionLogs()     // a log root may have appeared since launch
            }
        }
    }

    // The MCP server posts this after recording the savings from a delivery.
    private func onOptimized() {
        mascot.completeOptimization()
        refreshFast()
    }

    /// Manual refresh (the ↻ button): rebuild everything from disk now, rather
    /// than serving whatever the memo last computed.
    func refresh() {
        tokenRefresh.cancel()
        refreshAgentPresence()
        checkRuntime()
        LogoStore.shared.reset()
        rereadDayDetails()
        refreshFast(forceHistory: true)
        refreshSlow(force: true, includeWeek: historyVisible, priority: .userInitiated)
    }

    // MARK: - Working detection

    /// Anonymous cross-process notifications are wake-ups. Transcript events
    /// supply session identity and the actual start/end, including after relaunch.
    private func rescanWorking() {
        guard !logCollectionSuspended else { return }
        guard !rescanningWorking else { pendingWorkingRescan = true; return }
        rescanningWorking = true
        let monitor = activityMonitor
        Task.detached(priority: .utility) { [weak self] in
            monitor.rescan()
            await self?.workingRescanFinished()
        }
    }

    private func workingRescanFinished() {
        rescanningWorking = false
        evaluateWorking()
        if pendingWorkingRescan {
            pendingWorkingRescan = false
            rescanWorking()
        }
    }

    /// Watch the session-log trees for writes. Each one tells the monitor which
    /// log is hottest, replacing the directory rescan the old 2s poll did every
    /// few seconds for as long as the app ran.
    private func watchSessionLogs() {
        guard !logCollectionSuspended else { return }
        let fm = FileManager.default
        // A root that doesn't exist yet is watched through its parent, so the
        // agent's first session after install is seen too.
        let paths = activityMonitor.watchRoots.compactMap { root -> String? in
            if fm.fileExists(atPath: root.path) { return root.path }
            let parent = root.deletingLastPathComponent().path
            return fm.fileExists(atPath: parent) ? parent : nil
        }
        guard paths != watchedPaths || (logEvents == nil && pollTimer == nil) else { return }
        watchedPaths = paths
        logEvents?.stop()
        logEvents = nil
        pollTimer?.invalidate()
        pollTimer = nil
        // No agent installed at all: nothing to watch, and nothing to poll either.
        // The closed-panel refresh calls back in here, so a later install is seen.
        guard !paths.isEmpty else { return }

        let monitor = activityMonitor
        let stream = FileEventStream(paths: paths) { [weak self] events in
            var wrote = false
            var lost = false
            for event in events {
                if event.requiresRescan {
                    lost = true
                } else if monitor.noteWrite(atPath: event.path) {
                    wrote = true
                }
            }
            if lost { monitor.rescan() }
            guard wrote || lost else { return }
            Task { @MainActor in
                self?.evaluateWorking()
                self?.queueTokenRefresh()
            }
        }
        if stream.start() {
            logEvents = stream
        } else {
            // No event stream: fall back to rescanning on a timer, like before.
            pollTimer = Self.repeating(every: 4) { [weak self] in
                self?.rescanWorking()
            }
        }
    }

    /// Re-decide whether an agent is working, and arm a timer for the moment
    /// that answer next changes on its own.
    private func evaluateWorking() {
        guard !logCollectionSuspended else { return }
        guard !evaluatingWorking else { pendingWorkingEvaluation = true; return }
        evaluatingWorking = true
        evaluation += 1
        let ticket = evaluation
        recheckTimer?.invalidate()
        recheckTimer = nil

        let monitor = activityMonitor
        let tracker = sessionTracker
        Task.detached(priority: .utility) { [weak self] in
            let snapshot = tracker.snapshot(logs: monitor.sessionLogs)
            await self?.workingEvaluated(ticket: ticket, snapshot: snapshot)
        }
    }

    private func workingEvaluated(ticket: Int, snapshot: SessionActivitySnapshot) {
        evaluatingWorking = false
        guard !logCollectionSuspended else { return }
        if pendingWorkingEvaluation {
            pendingWorkingEvaluation = false
            evaluateWorking()
            return
        }
        guard ticket == evaluation else { return }
        mascot.setWorking(snapshot.activeSessions > 0)
        live.update(snapshot)
        if let at = snapshot.recheckAt {
            let timer = Timer(fire: at, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.evaluateWorking() }
            }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            recheckTimer = timer
        }
    }


    // MARK: - Data

    /// Assign only when the value actually changed.
    ///
    /// `@Published` fires on every assignment, equal or not, and each fire
    /// re-runs the whole panel's SwiftUI body. Through a key path the old value
    /// is read first and the setter is skipped outright; the `inout` helper this
    /// replaces could not do that — Swift writes an `inout` property back through
    /// its setter whether or not it changed, so every poll published anyway.
    private func update<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<DashboardModel, T>, _ value: T) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
    }

    private func markStatsChecked(force: Bool, now: Date = Date()) {
        guard !savingsUnavailable else { return }
        // The footer has minute-level granularity. Rapid log writes should not
        // invalidate the dashboard just to replace one "방금" with another.
        if !force, let lastUpdated, (0..<30).contains(now.timeIntervalSince(lastUpdated)) { return }
        lastUpdated = now
    }

    // Cheap: savings counters from the local usage DB.
    private func refreshFast(forceHistory: Bool = false) {
        // A preview or test model never opens the real database or logs.
        guard servicesStarted, !backgroundSuspended else { return }
        // An older asynchronous read must not overwrite a newer count.
        guard !isRefreshingSavings else {
            queuedSavingsRefresh = forceHistory || queuedSavingsRefresh == true
            return
        }
        isRefreshingSavings = true
        let generation = collectionGeneration
        let includeHistory = !agentLogCollectionEnabled && (forceHistory || tokensByDay.isEmpty)
        let includeWeek = includeHistory && panelOpen && historyVisible
        Task(priority: .utility) {
            defer {
                isRefreshingSavings = false
                if let next = queuedSavingsRefresh {
                    queuedSavingsRefresh = nil
                    refreshFast(forceHistory: next)
                }
            }
            let s = await Self.loadSavings(includeHistory: includeHistory, includeWeek: includeWeek)
            guard !backgroundSuspended else { return }
            applySavings(s, restoreHistory: !agentLogCollectionEnabled && generation == collectionGeneration,
                         force: forceHistory)
        }
    }

    /// Apply only a complete successful read. A transient DB failure cannot
    /// erase known totals/history or claim that stale data was just refreshed.
    func applySavings(_ s: Savings, restoreHistory: Bool = false, force: Bool = false, now: Date = Date()) {
        guard !s.unavailable else { savingsUnavailable = true; return }
        savingsUnavailable = false
        hasSavingsSnapshot = true
        update(\.todaySaved, s.todaySaved)
        update(\.weekSaved, s.weekSaved)
        update(\.totalSaved, s.totalSaved)
        update(\.recent, s.recent)
        if let use = s.contextUse { update(\.contextUse, use) }
        updateHealth(now: now)
        refreshIndexStatus()
        if restoreHistory, let history = s.history {
            update(\.tokensByDay, history.byDay)
            update(\.agentDayTokens, history.byAgentDay)
            if let week = s.week { update(\.week, week) }
            if let projects = s.projects { showProjects(projects) }
        }
        update(\.queryCount, s.queryCount)
        markStatsChecked(force: force, now: now)
    }

    private func applyConcurrentUsage(_ usage: ConcurrentUsageSnapshot) {
        // A new read timestamp keeps the widget fresh but does not change
        // the dashboard's figures or session status. Publish a timestamp-only
        // read when it clears the overview's stale state.
        var comparable = usage
        comparable.widget.generatedAt = concurrentUsage.widget.generatedAt
        comparable.aiExecution.generatedAt = concurrentUsage.aiExecution.generatedAt
        let changed = comparable != concurrentUsage
        if !changed {
            let now = Date()
            let fresh = usage.widget.isSample || !usage.widget.stale(at: now)
            if fresh != hasFreshConcurrentUsage(at: now) { objectWillChange.send() }
        }
        latestUsageReadAt = usage.widget.generatedAt
        if changed { concurrentUsage = usage }

        let workTime = WorkTimeController.shared
        var execution = usage.aiExecution
        if let current = workTime.aiExecution { execution.generatedAt = current.generatedAt }
        if execution != workTime.aiExecution { workTime.updateAIExecution(usage.aiExecution) }
    }

    // Heavier: AI token usage (parses session logs) + agent detection, and — only
    // when the panel will show it — the week in code, which shells out to git.
    private func refreshSlow(force: Bool = false, includeWeek: Bool, priority: TaskPriority) {
        guard servicesStarted, !logCollectionSuspended else { return }
        // One at a time: a refresh that lands while another is still parsing
        // would only wait on the same lock and redo its work. Remember it instead.
        guard !isRefreshingUsage else {
            let queued = queuedUsageRefresh
            queuedUsageRefresh = (force || queued?.force == true, includeWeek || queued?.includeWeek == true,
                                  max(priority, queued?.priority ?? priority))
            return
        }
        isRefreshingUsage = true
        let generation = collectionGeneration
        Task(priority: priority) {
            defer {
                isRefreshingUsage = false
                if let next = queuedUsageRefresh {
                    queuedUsageRefresh = nil
                    if !logCollectionSuspended {
                        refreshSlow(force: next.force, includeWeek: next.includeWeek, priority: next.priority)
                    }
                }
            }
            let reader = concurrentReader
            let usage = await Task.detached(priority: priority) {
                reader.snapshot()
            }.value
            guard !logCollectionSuspended, generation == collectionGeneration else { return }
            applyConcurrentUsage(usage)
            shareMeasuredTime(force: force)
            let a = await Self.loadAgentsAndUsage(force: force, includeWeek: includeWeek)
            guard !logCollectionSuspended, generation == collectionGeneration else { return }
            update(\.aiTokens, a.aiTokens)
            agentsKnown = true
            update(\.agents, a.agents)
            update(\.connected, a.connected)
            showProjects(a.projectUsage)
            update(\.tokensByDay, a.tokensByDay)
            update(\.agentDayTokens, a.agentDayTokens)
            update(\.historyFormatWarnings, a.formatWarnings)
            if let week = a.week { update(\.week, week) }
            markStatsChecked(force: force)
            if usage.widget.providers.contains(where: { $0.isCollecting == true }) {
                // Continue a bounded cold read even when no new log write arrives.
                queueTokenRefresh(reading: true)
            }
        }
    }

    /// The largest projects get a card; the rest still count towards the whole.
    func showProjects(_ all: [ProjectAIUsage]) {
        update(\.projectUsage, Array(all.prefix(Self.projectCards)))
        let rest = all.dropFirst(Self.projectCards)
        update(\.otherProjects, OtherProjects(count: rest.count, tokens: rest.reduce(0.0) { $0 + Double($1.total) }))
    }
    private static let projectCards = 8

    // MARK: - ContextOS status

    func updateHealth(now: Date = Date()) {
        // Read by day key, so yesterday's figures do not carry over midnight.
        let today = contextUse.byDay[TimeKeys.localDay(now.timeIntervalSince1970)]
        let next = ContextHealth.evaluate(configured: agents.contains { $0.connection.isConfigured },
                                          agentsKnown: agentsKnown, runtime: runtimeCheck,
                                          lastCall: contextUse.lastCall,
                                          deliveredToday: today?.deliveredOnItsOwn == true, now: now)
        if next != health { health = next }
    }

    /// Runs this app's own CLI and MCP with `--version` (a few milliseconds
    /// each). Reads no agent settings, projects or logs.
    func checkRuntime() {
        guard servicesStarted, !runtimeCheckRunning, let executable = Bundle.main.executableURL else { return }
        runtimeCheckRunning = true
        Task {
            let check = await Task.detached(priority: .utility) { RuntimeCheck.read(executable: executable) }.value
            runtimeCheckRunning = false
            update(\.runtimeCheck, check)
        }
    }

    /// Index state for the projects shown on the dashboard. Read-only, and only
    /// while a dashboard is open, so a closed app never opens project folders.
    private func refreshIndexStatus() {
        guard panelOpen, !loadingIndexStatus else { return }
        let roots = Array(contextUse.projects.prefix(6))
        guard !roots.isEmpty else { update(\.indexStatuses, []); return }
        loadingIndexStatus = true
        Task {
            let statuses = await Task.detached(priority: .utility) {
                roots.map { ProjectIndexStatus.read(projectRoot: URL(fileURLWithPath: $0)) }
            }.value
            loadingIndexStatus = false
            update(\.indexStatuses, statuses)
        }
    }

    // MARK: - Calendar days

    /// Load a picked day's commits and lines, unless they are already known.
    func loadDetail(for day: String) {
        pickedDay = day
        guard dayDetails[day] == nil else { return }
        readDetail(for: day)
    }

    /// Commits may have been made since. The picked day keeps its figures until
    /// the new ones arrive; the others are read again when they are picked.
    private func rereadDayDetails() {
        guard let day = pickedDay, dayDetails[day] != nil else { dayDetails = [:]; return }
        dayDetails = dayDetails.filter { $0.key == day }
        if historyVisible { readDetail(for: day) } else { dayDetails = [:] }
    }

    private func readDetail(for day: String) {
        let generation = collectionGeneration, read = readDay
        detailRequest += 1
        let request = detailRequest
        Task(priority: .userInitiated) {
            let detail = await read(day)
            guard let detail, generation == collectionGeneration else { return }
            // An older read of a day may only fill a gap, never replace.
            guard request == detailRequest || dayDetails[day] == nil else { return }
            dayDetails[day] = detail
        }
    }

    private nonisolated static func loadDayDetail(_ day: String) async -> DayDetail? {
        guard let usage = try? AgentSessionReader.historySnapshot() else { return nil }
        let log = BuildLogReader.log(since: BuildLogReader.dayStart(day), snapshot: usage)
        guard let entry = log.days.first(where: { $0.day == day }) else { return DayDetail() }
        return DayDetail(commits: entry.commits.count, added: entry.added, deleted: entry.deleted)
    }

    // MARK: - Connecting agents

    func connect(agent name: String, in ui: DashboardUIState) { prepareConnection(agent: name, action: "connect", in: ui) }
    func disconnect(agent name: String, in ui: DashboardUIState) { prepareConnection(agent: name, action: "disconnect", in: ui) }
    func restoreSettings(agent name: String, in ui: DashboardUIState) { prepareConnection(agent: name, action: "restore", in: ui) }

    /// Claude Code's "claude.ai 커넥터·안 쓴 스킬 설명 빼기": shown as a preview like a
    /// connection (transcripts are read off the main thread), written only
    /// when it is applied.
    func setSlim(_ on: Bool, in ui: DashboardUIState) {
        prepareConnection(agent: ManagedAgent.claudeCode.rawValue,
                          action: on ? ConnectionManager.slimAction : ConnectionManager.slimOffAction, in: ui)
    }

    /// `DashboardUIState.preparingAgent` while the Slim preview is read, so
    /// its own switch shows the progress, not the Claude Code connection row.
    nonisolated static let slimPreparing = "Claude Code · Slim"

    /// Read-only; nil when settings.json cannot be read safely.
    nonisolated static func slimState() async -> Slim.State? {
        await Task.detached(priority: .userInitiated) {
            try? ConnectionManager(mcpBinaryPath: "", cliBinaryPath: "").slimState()
        }.value
    }

    private static func connectionManager() -> ConnectionManager? {
        guard let executable = Bundle.main.executableURL, let binaries = RuntimeBinaries.resolve(executable: executable) else { return nil }
        return ConnectionManager(mcpBinaryPath: binaries.mcp.path, cliBinaryPath: binaries.cli.path)
    }

    private func prepareConnection(agent name: String, action: String, in ui: DashboardUIState) {
        guard !connectionBusy else { return }
        guard let agent = ManagedAgent(rawValue: name) else { ui.showNotice("설정 관리는 Claude Code·Codex만 지원해요."); return }
        guard let manager = Self.connectionManager() else { ui.showNotice("연결에 필요한 실행 파일을 찾지 못했어요. 앱을 다시 설치해 주세요."); return }
        let slim = action == ConnectionManager.slimAction || action == ConnectionManager.slimOffAction
        ui.prepareConnection(agent: slim ? Self.slimPreparing : name) {
            try await Task.detached(priority: .userInitiated) {
                switch action {
                case "disconnect": return try manager.previewDisconnect(agent)
                case "restore": return try manager.previewRestore(agent)
                case ConnectionManager.slimAction: return try manager.previewSlim(on: true)
                case ConnectionManager.slimOffAction: return try manager.previewSlim(on: false)
                default: return try manager.previewConnect(agent)
                }
            }.value
        }
    }

    func applyConnectionPreview(_ preview: ConnectionPreview, in ui: DashboardUIState) {
        guard !connectionBusy, ui.connectionPreview?.id == preview.id,
              let manager = Self.connectionManager() else { return }
        connectionBusy = true
        Task {
            let notice: AppliedNotice
            do {
                _ = try await Task.detached(priority: .userInitiated) { try manager.apply(preview) }.value
                notice = Self.appliedNotice(agent: preview.agent.rawValue, action: preview.action,
                                            hasChanges: preview.hasChanges, summary: preview.summary)
                refreshAgentPresence()
                refreshSlow(includeWeek: false, priority: .userInitiated)
            } catch { notice = AppliedNotice(text: error.localizedDescription, sticky: false, awaitsCall: false) }
            connectionBusy = false
            if ui.connectionPreview?.id == preview.id {
                ui.connectionPreview = nil
                ui.showNotice(notice.text, sticky: notice.sticky,
                              awaitingCallFrom: notice.awaitsCall ? preview.agent.rawValue : nil)
            }
        }
    }

    struct AppliedNotice: Equatable {
        var text: String
        /// Asks for a next step, so it stays until dismissed.
        var sticky: Bool
        /// Clears itself once the agent's first call after the change arrives.
        var awaitsCall: Bool
    }

    /// What to say after a settings change was written. A change only takes
    /// effect once the tool restarts, so that request stays on screen. Slim
    /// says what its preview changed (`summary`); without one no settings
    /// file changed, only its record.
    nonisolated static func appliedNotice(agent: String, action: String, hasChanges: Bool,
                                          summary: String? = nil) -> AppliedNotice {
        guard hasChanges else { return AppliedNotice(text: "바꿀 설정이 없어요.", sticky: false, awaitsCall: false) }
        switch action {
        case ConnectionManager.slimAction, ConnectionManager.slimOffAction:
            guard let summary else { return AppliedNotice(text: "바꿀 설정이 없어요. 남은 관리 기록만 지웠어요.", sticky: false, awaitsCall: false) }
            return AppliedNotice(text: "\(summary) · 새로 여는 \(agent) 세션부터 반영돼요.", sticky: true, awaitsCall: false)
        case "disconnect":
            return AppliedNotice(text: "\(agent) 연결을 해제했어요 · \(agent)를 다시 시작하면 반영돼요.",
                                 sticky: true, awaitsCall: false)
        case "restore":
            return AppliedNotice(text: "\(agent) 설정을 백업으로 되돌렸어요 · \(agent)를 다시 시작하면 반영돼요.",
                                 sticky: true, awaitsCall: false)
        default:
            return AppliedNotice(text: "\(agent) 설정을 바꿨어요 · \(agent)를 다시 시작해야 연결돼요. 첫 호출이 확인되면 이 안내는 사라져요.",
                                 sticky: true, awaitsCall: true)
        }
    }

    /// A repeating main-run-loop timer with enough tolerance for macOS to fold
    /// its wakeups in with everyone else's.
    private static func repeating(every interval: TimeInterval,
                                  _ body: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { body() }
        }
        timer.tolerance = interval * 0.1
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    struct Savings: Sendable {
        var todaySaved = 0, weekSaved = 0, totalSaved = 0, queryCount = 0
        var recent: [UsageEvent] = []
        var contextUse: ContextUse?
        var history: AgentUsageSnapshot?
        var week: BuildSummary?
        /// Every project in the saved history; nil when it was not read.
        var projects: [ProjectAIUsage]?
        var unavailable = false
    }
    struct OtherProjects: Sendable, Equatable {
        var count = 0
        var tokens = 0.0
    }
    /// One calendar day's work in Git.
    struct DayDetail: Sendable, Equatable {
        var commits = 0
        var added = 0
        var deleted = 0
    }
    struct AgentsUsage: Sendable {
        var aiTokens = 0
        var agents: [DetectedAgent] = []
        var connected = false
        var projectUsage: [ProjectAIUsage] = []
        var tokensByDay: [String: Int] = [:]
        var agentDayTokens: [String: [String: Int]] = [:]
        var formatWarnings: [String] = []
        /// Nil when this refresh skipped git.
        var week: BuildSummary?
    }

    nonisolated static func loadSavings(includeHistory: Bool = false, includeWeek: Bool = false,
                                       storePath: String = UsageStore.defaultURL().path) async -> Savings {
        do {
            let store = try UsageStore(path: storePath)
            var result = try store.withReadSnapshot {
                let totals = try store.checkedSavingsTotals(
                    since: Calendar.current.startOfDay(for: Date()).timeIntervalSince1970)
                let history = includeHistory ? try AgentSessionReader.checkedSavedSnapshot(from: store) : nil
                // As long as the counters are kept: the calendar has no earliest
                // month, and a tool's last call may be long ago.
                let since = ToolCallReport.period(days: 365).firstDay
                let use = ContextUse.make(rows: try store.toolCallRows(since: since),
                                          clientRows: try store.clientCallRows(since: since))
                let weekStart = Calendar.current.date(byAdding: .day, value: -6,
                    to: Calendar.current.startOfDay(for: Date()))?.timeIntervalSince1970 ?? 0
                let weekSaved = store.savingsByDay(since: weekStart).values.reduce(0) { Int(UsageNumbers.add(Int64($0), Int64($1))) }
                return Savings(todaySaved: totals.todaySaved, weekSaved: weekSaved, totalSaved: totals.totalSaved,
                               queryCount: totals.queryCount, recent: try store.checkedRecentEvents(limit: 30),
                               contextUse: use, history: history)
            }
            if includeWeek, let history = result.history {
                result.week = BuildLogReader.log(since: TimeKeys.localStartOfDay(Date().timeIntervalSince1970, daysBefore: 6), snapshot: history).summary
                result.projects = ProjectAITokenReader.topProjects(limit: .max, snapshot: history)
            }
            return result
        } catch {
            // No paths, requests or database diagnostics belong in the UI.
            return Savings(unavailable: true)
        }
    }

    private nonisolated static func loadAgentsAndUsage(force: Bool, includeWeek: Bool) async -> AgentsUsage {
        if force {
            AgentSessionReader.invalidate()
            BuildLogReader.invalidate()
            ProjectAITokenReader.invalidate()
        }
        // One transcript pass feeds the headline figure, the per-project cards,
        // the calendar, and the week strip; they used to walk ~/.claude/projects
        // independently.
        let usage = AgentSessionReader.snapshot(maxAge: 5, force: force)
        let week = includeWeek
            ? BuildLogReader.log(
                since: TimeKeys.localStartOfDay(Date().timeIntervalSince1970, daysBefore: 6),
                snapshot: usage).summary
            : nil
        let agents = AgentDetector.detect(usage: usage)
        return AgentsUsage(aiTokens: usage.totalTokens,
                           agents: agents,
                           connected: agents.contains { $0.connection.isConfigured },
                           projectUsage: ProjectAITokenReader.topProjects(limit: .max, snapshot: usage),
                           tokensByDay: usage.byDay,
                           agentDayTokens: usage.byAgentDay,
                           formatWarnings: usage.formatWarningAgents,
                           week: week)
    }
}

/// Who is working where, right now — the dashboard header's live line.
@MainActor
final class LiveStatus: ObservableObject {
    @Published private(set) var snapshot = SessionActivitySnapshot.empty
    var working: Bool { snapshot.activeSessions > 0 }
    var phase: AgentWorkPhase { snapshot.selected?.phase ?? .unknown }
    var agent: String? { snapshot.selected?.agent }
    var project: String? { snapshot.selected?.project }
    var since: Date? { snapshot.selected?.startedAt }
    var endedAt: Date? { snapshot.selected?.endedAt }
    var lastEventAt: Date? { snapshot.selected?.lastEventAt }
    var pendingTools: Int { snapshot.selected?.pendingTools ?? 0 }

    func update(_ snapshot: SessionActivitySnapshot) {
        guard snapshot != self.snapshot else { return }
        self.snapshot = snapshot
    }
}
