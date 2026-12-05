import SwiftUI

/// Floating chrome (tab docks and the buttons beside them): Liquid Glass where
/// the system has it, a material elsewhere, a plain surface when less
/// transparency is requested. Figures stay on solid cards so they remain readable.
struct GlassSurface<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    let shape: S
    /// Buttons answer a press with the glass's own light; a bar holding
    /// several buttons leaves that to each of them.
    var interactive = false

    func body(content: Content) -> some View {
        if opaque {
            content.background(Brand.surface, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5).allowsHitTesting(false))
        } else {
            glass(content)
        }
    }

    @ViewBuilder
    private func glass(_ content: Content) -> some View {
        // The glass API only exists in the macOS 26 SDK; CI still builds with 6.1.
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            material(content)
        }
        #else
        material(content)
        #endif
    }

    private func material(_ content: Content) -> some View {
        content.background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5).allowsHitTesting(false))
    }
}

extension View {
    func glassCapsule(interactive: Bool = false) -> some View {
        modifier(GlassSurface(shape: Capsule(style: .continuous), interactive: interactive))
    }
    func glassCircle(interactive: Bool = true) -> some View {
        modifier(GlassSurface(shape: Circle(), interactive: interactive))
    }
}

/// Neighbouring glass shapes render and refract together, as one piece of chrome.
struct GlassCluster<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer { content }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Shared measurements for the floating docks. The selection pill is inset by
/// `inset` on every side, so its corners stay concentric with the dock's.
enum GlassDock {
    static let inset: CGFloat = 4
    /// Popover tabs: icon over label.
    static let stackedTab: CGFloat = 44
    /// Window tabs: icon beside label.
    static let inlineTab: CGFloat = 40
    static var inlineHeight: CGFloat { inlineTab + inset * 2 }
    static let gap: CGFloat = 10
}

/// The selected tab inside a glass dock: a quiet tint, not a card on the glass.
struct DockSelection: View {
    var body: some View {
        Capsule(style: .continuous).fill(Color.primary.opacity(0.10))
    }
}

/// The canvas with two faint washes of colour for the glass to pick up.
struct SoftBackdrop: View {
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        ZStack {
            Brand.canvas
            if !opaque {
                RadialGradient(colors: [Color(red: 0.50, green: 0.70, blue: 1.0).opacity(0.18), .clear],
                               center: .topLeading, startRadius: 0, endRadius: 440)
                RadialGradient(colors: [Color(red: 0.55, green: 0.88, blue: 0.71).opacity(0.15), .clear],
                               center: .bottomTrailing, startRadius: 0, endRadius: 440)
            }
        }
        .accessibilityHidden(true)
    }
}
