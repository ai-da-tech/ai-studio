import SwiftUI

/// The sky behind Nimb's windows: a 22° halo around the window's upper middle, as on the app icon.
/// At night it is dark with stars; by day it is a pale sky with the halo drawn faintly in ink.
public struct NimbSky: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let night = colorScheme == .dark
            ZStack {
                LinearGradient(
                    colors: night ? [Color(hex: 0x04050B), Color(hex: 0x0B1030)] : [Color(hex: 0xD9E1F6), Color(hex: 0xF4F1EC)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                halo(radius: max(size.width, size.height) * 0.55, night: night)
                    .position(x: size.width / 2, y: size.height * 0.38)
                if night { Stars().opacity(0.85) }
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func halo(radius: CGFloat, night: Bool) -> some View {
        let edge = night ? Color.white.opacity(0.13) : Color(hex: 0x2B3680, opacity: 0.12)
        let haze = night ? Color(hex: 0x8FA8FF, opacity: 0.10) : Color(hex: 0x4B5FD6, opacity: 0.08)
        return Circle()
            .fill(RadialGradient(
                stops: [
                    .init(color: .clear, location: 0.6),
                    .init(color: Color(hex: 0xFFB08A, opacity: 0.10), location: 0.66),
                    .init(color: edge, location: 0.69),
                    .init(color: haze, location: 0.76),
                    .init(color: .clear, location: 1)
                ],
                center: .center,
                startRadius: 0,
                endRadius: radius
            ))
            .frame(width: 2 * radius, height: 2 * radius)
    }
}

/// A fixed scatter of stars, the same on every launch, so the sky does not jump between windows.
private struct Stars: View {
    var body: some View {
        Canvas { context, size in
            var seed: UInt64 = 0x4E494D42 // "NIMB"
            func next() -> Double {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return Double(seed >> 11) / Double(1 << 53)
            }
            for _ in 0..<70 {
                let point = CGPoint(x: next() * size.width, y: next() * size.height)
                let radius = 0.4 + next() * 0.8
                let opacity = 0.25 + next() * 0.6
                context.fill(
                    Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius)),
                    with: .color(.white.opacity(opacity))
                )
            }
        }
    }
}
