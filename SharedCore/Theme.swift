import SwiftUI

/// RafiDrive identity: glassy pink -> violet -> cyan (Rafi's pick,
/// 2026-12-24). Tokens match the app
/// icon (scripts/generate_icon.py) so icon, app, share sheet and
/// widget read as one product. Defined in code so every target
/// shares them without asset catalogs.
extension Color {
    init(rafiHex hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }

    static let rafiPink = Color(rafiHex: 0xFF5E8A)
    static let rafiViolet = Color(rafiHex: 0x8B5CF6)
    static let rafiCyan = Color(rafiHex: 0x00C2FF)

    /// Primary tint (tab bar, toggles, progress, links). Violet is
    /// the middle of the gradient and stays legible on light and
    /// dark glass alike.
    static let rafiAccent = Color.rafiViolet
}

extension LinearGradient {
    /// The one identity gradient: pink -> violet -> cyan.
    static let rafiGradient = LinearGradient(
        colors: [.rafiPink, .rafiViolet, .rafiCyan],
        startPoint: .topLeading, endPoint: .bottomTrailing)

    /// Same gradient at a given opacity (card wash / hairline).
    static func rafiGradient(opacity: Double) -> LinearGradient {
        LinearGradient(
            colors: [Color.rafiPink.opacity(opacity),
                     Color.rafiViolet.opacity(opacity),
                     Color.rafiCyan.opacity(opacity)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// Two-stop variant for small capsules/badges.
    static let rafiGradientShort = LinearGradient(
        colors: [.rafiPink, .rafiViolet],
        startPoint: .leading, endPoint: .trailing)
}

/// Aurora/mesh backdrop: three soft colour glows (pink, violet,
/// cyan) blurred over the system background, so glass cards have
/// colour to refract in both light and dark mode. Static (no
/// animation) — it sits behind scrolling content and must cost
/// nothing per frame. Works on iOS 17 (no MeshGradient needed).
struct AuroraBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Color(.systemBackground)
            glow(.rafiPink, x: -0.25, y: -0.30)
            glow(.rafiViolet, x: 0.35, y: -0.05)
            glow(.rafiCyan, x: 0.10, y: 0.42)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func glow(_ color: Color, x: CGFloat, y: CGFloat) -> some View {
        GeometryReader { proxy in
            Circle()
                .fill(color.opacity(colorScheme == .dark ? 0.34 : 0.26))
                .frame(width: proxy.size.width * 0.95,
                       height: proxy.size.width * 0.95)
                .blur(radius: 70)
                .position(x: proxy.size.width * (0.5 + x),
                          y: proxy.size.height * (0.5 + y))
        }
    }
}
