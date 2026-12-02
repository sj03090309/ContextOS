import SwiftUI

/// Floating chrome (tab dock, sidebar): Liquid Glass where the system has it,
/// a material elsewhere, a plain surface when less transparency is requested.
/// Figures stay on solid cards so they remain readable.
struct GlassPanel: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    let radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if opaque {
            content.background(Brand.surface, in: shape)
        } else {
            glass(content, in: shape)
        }
    }

    @ViewBuilder
    private func glass(_ content: Content, in shape: RoundedRectangle) -> some View {
        // The glass API only exists in the macOS 26 SDK; CI still builds with 6.1.
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            material(content, in: shape)
        }
        #else
        material(content, in: shape)
        #endif
    }

    private func material(_ content: Content, in shape: RoundedRectangle) -> some View {
        content.background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5).allowsHitTesting(false))
    }
}

extension View {
    func glassPanel(radius: CGFloat) -> some View { modifier(GlassPanel(radius: radius)) }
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
