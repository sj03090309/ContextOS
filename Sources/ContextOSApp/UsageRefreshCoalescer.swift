import Foundation

/// One bounded-delay refresh for a burst of log writes. Later writes do not
/// postpone the deadline, so a continuously streaming session still updates.
@MainActor
final class UsageRefreshCoalescer {
    private var timer: Timer?
    var isPending: Bool { timer != nil }

    /// `reading` is a backlog left from a cold start: with nothing on screen it
    /// is caught up sooner, so the widget is not left waiting for its totals.
    static func delay(visible: Bool, conservingEnergy: Bool, reading: Bool = false) -> TimeInterval {
        if visible { return conservingEnergy ? 2 : 1 }
        return conservingEnergy ? 60 : reading ? 5 : 30
    }

    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                action()
            }
        }
        timer.tolerance = min(5, delay * 0.1)
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }
}
