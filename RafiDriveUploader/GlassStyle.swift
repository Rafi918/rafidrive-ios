import SwiftUI

/// Liquid Glass on iOS 26+, frosted material fallback below it.
/// Deployment target is iOS 17, so every glass API sits behind
/// #available. Cards carry a faint pink->violet->cyan wash plus a
/// gradient hairline edge, so the glass reads colourful over the
/// aurora backdrop instead of flat grey/black.
struct GlassCard: ViewModifier {
    var cornerRadius: CGFloat = 24

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius,
                                     style: .continuous)
        return content
            .background(
                LinearGradient.rafiGradient(opacity: 0.10), in: shape)
            .modifier(GlassSurface(cornerRadius: cornerRadius))
            .overlay(shape.strokeBorder(
                LinearGradient.rafiGradient(opacity: 0.45), lineWidth: 0.8))
            .shadow(color: Color.rafiViolet.opacity(0.14),
                    radius: 14, y: 6)
    }
}

private struct GlassSurface: ViewModifier {
    var cornerRadius: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular,
                                in: .rect(cornerRadius: cornerRadius))
        } else {
            content.background(
                .ultraThinMaterial,
                in: RoundedRectangle(cornerRadius: cornerRadius,
                                     style: .continuous))
        }
    }
}

extension View {
    func glassCard(cornerRadius: CGFloat = 24) -> some View {
        modifier(GlassCard(cornerRadius: cornerRadius))
    }
}

/// Primary action button: glass-prominent on iOS 26,
/// bordered-prominent below. Tinted violet (gradient middle) so
/// it never falls back to a system colour.
struct PrimaryButtonStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.buttonStyle(.glassProminent)
                .tint(Color.rafiViolet)
        } else {
            content.buttonStyle(.borderedProminent)
                .tint(Color.rafiViolet)
        }
    }
}

/// Secondary action button: glass on iOS 26, bordered below.
struct SecondaryButtonStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.buttonStyle(.glass)
                .tint(Color.rafiViolet)
        } else {
            content.buttonStyle(.bordered)
                .tint(Color.rafiViolet)
        }
    }
}

extension View {
    func primaryButton() -> some View { modifier(PrimaryButtonStyle()) }
    func secondaryButton() -> some View { modifier(SecondaryButtonStyle()) }
}
