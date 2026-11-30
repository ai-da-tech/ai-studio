import SwiftUI

/// The sky of the ai-da mark: sky blue lit by azure in the middle, indigo, violet, cyan and blush at the edges.
/// For the brand's few moments — the sidebar's name card by day, empty states — never behind work.
public struct SkyGround: View {
    public init() {}

    public var body: some View {
        GeometryReader { geometry in
            let size = max(geometry.size.width, geometry.size.height)
            ZStack {
                Color(hex: 0x2E8BFF)
                glow(0x1FB6FF, 0.95, at: UnitPoint(x: 0.5, y: 0.52), radius: size * 0.75)
                glow(0x5B5BFF, 0.95, at: UnitPoint(x: 0.05, y: 0.05), radius: size * 0.6)
                glow(0xC66BFF, 0.7, at: UnitPoint(x: 0.95, y: 0.08), radius: size * 0.5)
                glow(0x38E1FF, 0.9, at: UnitPoint(x: 0.92, y: 0.7), radius: size * 0.5)
                glow(0xFFB3D9, 0.6, at: UnitPoint(x: 0.05, y: 0.98), radius: size * 0.5)
            }
        }
        .accessibilityHidden(true)
    }

    private func glow(_ hex: UInt32, _ opacity: Double, at center: UnitPoint, radius: CGFloat) -> some View {
        RadialGradient(colors: [Color(hex: hex, opacity: opacity), Color(hex: hex, opacity: 0)], center: center, startRadius: 0, endRadius: radius)
    }
}
