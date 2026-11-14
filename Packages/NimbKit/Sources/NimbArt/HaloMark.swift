import SwiftUI

/// Nimb's mark inside the app: the lunar halo of the app icon without its night sky, so it sits on glass,
/// sidebars and menus. Drawn on the 24-unit grid of the menu bar glyph, so the two match.
///
/// It is alive: at rest the halo slowly breathes, and while an agent thinks a small mock moon
/// circles the ring. In dark appearance the halo glows; in light it turns to ink, like the template glyph.
/// With Reduce Motion on, it stands still and shows thinking by the moon resting on the ring.
public struct HaloMark: View {
    public var isThinking: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(isThinking: Bool = false) {
        self.isThinking = isThinking
    }

    public var body: some View {
        GeometryReader { geometry in
            let u = min(geometry.size.width, geometry.size.height) / 24
            if reduceMotion {
                mark(u, breath: 0.5, orbit: 0)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    mark(u, breath: (1 - cos(t * 2 * .pi / 4)) / 2, orbit: (t / 2.4).truncatingRemainder(dividingBy: 1))
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    /// `breath` runs 0…1 over four seconds; `orbit` is the moon's turn, 0…1 from the top, clockwise.
    private func mark(_ u: CGFloat, breath: Double, orbit: Double) -> some View {
        ZStack {
            if colorScheme == .dark { glowing(u, breath: breath) } else { ink(u) }
            if isThinking { orbitingMoon(u, orbit: orbit) }
        }
        .frame(width: 24 * u, height: 24 * u)
    }

    /// The icon's halo: blue haze outside, a white ring, a warm inner edge, a bright moon.
    @ViewBuilder private func glowing(_ u: CGFloat, breath: Double) -> some View {
        ring(8.9, Color(hex: 0x8FA8FF, opacity: 0.3 + 0.35 * breath), width: 2.6, u).blur(radius: (0.8 + 0.8 * breath) * u)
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

    private func orbitingMoon(_ u: CGFloat, orbit: Double) -> some View {
        let angle = orbit * 2 * .pi
        let dark = colorScheme == .dark
        return ZStack {
            if dark {
                disc(2.6, Color(hex: 0xFFE7D2, opacity: 0.6), u).blur(radius: 1 * u)
            }
            disc(1.9, dark ? Color.white : Color(hex: 0x4B5FD6), u)
        }
        .offset(x: 8.5 * u * sin(angle), y: -8.5 * u * cos(angle))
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
