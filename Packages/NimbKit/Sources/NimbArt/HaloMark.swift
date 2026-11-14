import SwiftUI

/// Nimb's mark inside the app: the lunar halo of the app icon without its night sky, so it sits on glass,
/// sidebars and menus. Drawn on the 24-unit grid of the menu bar glyph, so the two match.
/// In dark appearance the halo glows; in light it turns to ink, like the template glyph.
public struct HaloMark: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        GeometryReader { geometry in
            let u = min(geometry.size.width, geometry.size.height) / 24
            ZStack {
                if colorScheme == .dark { glowing(u) } else { ink(u) }
            }
            .frame(width: 24 * u, height: 24 * u)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    /// The icon's halo: blue haze outside, a white ring, a warm inner edge, a bright moon.
    @ViewBuilder private func glowing(_ u: CGFloat) -> some View {
        ring(8.9, Color(hex: 0x8FA8FF, opacity: 0.5), width: 2.6, u).blur(radius: 1.1 * u)
        ring(8.5, Color.white.opacity(0.9), width: 1.5, u)
        ring(7.6, Color(hex: 0xFF9A7A, opacity: 0.55), width: 0.6, u).blur(radius: 0.15 * u)
        disc(5.5, Color.white.opacity(0.3), u).blur(radius: 1.6 * u)
        disc(3.2, RadialGradient(
            stops: [.init(color: .white, location: 0), .init(color: Color(hex: 0xF3F1E8), location: 0.6), .init(color: Color(hex: 0xC9C5B6), location: 1)],
            center: UnitPoint(x: 0.42, y: 0.4),
            startRadius: 0,
            endRadius: 3.8 * u
        ), u)
    }

    /// The same shapes in the icon's night blue, readable on light glass.
    @ViewBuilder private func ink(_ u: CGFloat) -> some View {
        ring(8.5, Color(hex: 0x2B3680), width: 1.7, u)
        disc(3.2, Color(hex: 0x141A3E), u)
    }

    private func ring(_ radius: CGFloat, _ color: Color, width: CGFloat, _ u: CGFloat) -> some View {
        Circle()
            .stroke(color, lineWidth: width * u)
            .frame(width: 2 * radius * u, height: 2 * radius * u)
    }

    private func disc(_ radius: CGFloat, _ style: some ShapeStyle, _ u: CGFloat) -> some View {
        Circle()
            .fill(style)
            .frame(width: 2 * radius * u, height: 2 * radius * u)
    }
}
