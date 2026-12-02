import SwiftUI
import AppKit

enum DashboardSurface: Hashable { case popover, window }

/// One live dashboard may have two presentations. Keep the live cadence until
/// the last presentation closes, without multiplying collectors or timers.
struct DashboardVisibility {
    private var surfaces: Set<DashboardSurface> = []
    var isVisible: Bool { !surfaces.isEmpty }
    mutating func open(_ surface: DashboardSurface) -> Bool {
        let wasVisible = isVisible
        surfaces.insert(surface)
        return !wasVisible && isVisible
    }
    mutating func close(_ surface: DashboardSurface) -> Bool {
        let wasVisible = isVisible
        surfaces.remove(surface)
        return wasVisible && !isVisible
    }
}

/// Relative-time labels need a slow clock only while their panel is visible.
struct PanelClockSchedule: TimelineSchedule {
    let paused: Bool

    func entries(from startDate: Date, mode: Mode) -> AnySequence<Date> {
        if paused { return AnySequence(CollectionOfOne(startDate)) }
        let schedule = PeriodicTimelineSchedule(from: startDate, by: 30)
        return AnySequence(schedule.entries(from: startDate, mode: mode))
    }
}

/// One short response to an action, with no decorative animation loop.
enum PanelMotion {
    static func response(reduced: Bool) -> Animation? {
        reduced ? nil : .spring(duration: 0.23, bounce: 0.04)
    }
    static func feedback(reduced: Bool) -> Animation? {
        reduced ? nil : .easeOut(duration: 0.14)
    }
    static func navigation(reduced: Bool) -> Animation? {
        reduced ? nil : .easeInOut(duration: 0.18)
    }
    static func page(reduced: Bool, forward: Bool) -> AnyTransition {
        guard !reduced else { return .identity }
        let offset: CGFloat = forward ? 7 : -7
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: offset)),
            removal: .opacity.combined(with: .offset(x: -offset)))
    }
    static func overlay(reduced: Bool) -> AnyTransition {
        reduced ? .identity : .opacity.combined(with: .offset(y: 4))
    }
    /// A selection highlight that overshoots a little and lands (rubber dock).
    static func rubber(reduced: Bool) -> Animation? {
        reduced ? nil : .spring(response: 0.42, dampingFraction: 0.64)
    }
    /// Figures rolling to a new value.
    static func roll(reduced: Bool) -> Animation? {
        reduced ? nil : .spring(response: 0.5, dampingFraction: 0.9)
    }
    /// Bars that resize when their data changes (storage meter).
    static func meter(reduced: Bool) -> Animation? {
        reduced ? nil : .spring(response: 0.6, dampingFraction: 0.84)
    }
    /// One-shot growth on appearance, staggered from the leading item.
    static func growth(reduced: Bool, index: Int) -> Animation? {
        reduced ? nil : .spring(response: 0.55, dampingFraction: 0.74).delay(Double(index) * 0.035)
    }
}

/// Fades a block up into place once, after the ones before it.
struct PanelEntrance: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let index: Int
    @State private var shown = false

    func body(content: Content) -> some View {
        let visible = shown || reduced
        content
            .opacity(visible ? 1 : 0)
            .offset(y: visible ? 0 : 10)
            .onAppear {
                guard !shown else { return }
                if reduced { shown = true; return }
                withAnimation(.spring(response: 0.5, dampingFraction: 0.82).delay(Double(index) * 0.05)) { shown = true }
            }
    }
}

extension View {
    func panelEntrance(_ index: Int) -> some View { modifier(PanelEntrance(index: index)) }

    /// Digits roll instead of cutting to the new text.
    func rollingFigure<Value: Equatable>(_ value: Value, reduced: Bool) -> some View {
        contentTransition(reduced ? .identity : .numericText())
            .animation(PanelMotion.roll(reduced: reduced), value: value)
    }
}

struct PanelPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(!isEnabled ? 0.42 : configuration.isPressed ? 0.8 : 1)
            .scaleEffect(isEnabled && configuration.isPressed && !reduced ? 0.97 : 1)
            // Sink quickly, then spring back with a small bounce.
            .animation(reduced ? nil : configuration.isPressed ? .easeOut(duration: 0.1)
                       : .spring(response: 0.32, dampingFraction: 0.55),
                       value: configuration.isPressed)
    }
}

/// Does not depend on SwiftUI's fitting-size feedback or on content length.
enum DashboardLayout {
    static let width: CGFloat = 340
    static let mascotLeading: CGFloat = 18
    static let mascotTop: CGFloat = 12
    static let mascotWidth: CGFloat = 46
    static let mascotHeight: CGFloat = 46

    static func height(visibleHeight: CGFloat) -> CGFloat {
        min(520, max(180, visibleHeight - 56))
    }
}

struct PanelEmptyState: View {
    let symbol: String
    let title: String
    let detail: String
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Brand.accent.opacity(0.75))
                .frame(width: 28, height: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 5)
    }
}

struct PanelSectionHeading: View {
    let title: String
    let detail: String
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 8)
            Text(detail).font(.system(size: 10)).foregroundStyle(.secondary)
        }.padding(.horizontal, 2)
    }
}
