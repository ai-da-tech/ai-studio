import SwiftUI

/// The surface behind AI Studio's windows. By night a navy pane, lighter at the top, with the brand sky
/// glowing faintly from its corners, as in the app icon. By day a calm cool white with a soft light.
public struct StudioBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        GeometryReader { geometry in
            let reach = max(geometry.size.width, geometry.size.height)
            if colorScheme == .dark {
                ZStack {
                    LinearGradient(colors: [Color(hex: 0x16204F), Color(hex: 0x0B1234)], startPoint: .top, endPoint: .bottom)
                    glow(Color(hex: 0x5B5BFF), at: UnitPoint(x: 0, y: 0), reach: reach * 0.45, opacity: 0.22)
                    glow(Color(hex: 0x38E1FF), at: UnitPoint(x: 1, y: 0.7), reach: reach * 0.4, opacity: 0.12)
                    glow(Color(hex: 0xC66BFF), at: UnitPoint(x: 1, y: 0), reach: reach * 0.3, opacity: 0.1)
                }
            } else {
                ZStack {
                    Color(hex: 0xF4F6FB)
                    glow(Color.white, at: UnitPoint(x: 0.62, y: 0.15), reach: reach * 0.5, opacity: 0.9)
                    glow(Color(hex: 0x1FB6FF), at: UnitPoint(x: 1, y: 0), reach: reach * 0.35, opacity: 0.06)
                }
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func glow(_ color: Color, at center: UnitPoint, reach: CGFloat, opacity: Double) -> some View {
        RadialGradient(colors: [color.opacity(opacity), color.opacity(0)], center: center, startRadius: 0, endRadius: reach)
    }
}
