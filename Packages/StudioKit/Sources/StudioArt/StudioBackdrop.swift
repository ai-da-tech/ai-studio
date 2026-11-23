import SwiftUI

/// The surface behind AI Studio's windows: a neutral instrument panel with a faint 32-point grid
/// and a soft light in the upper right. Near black at night, warm off-white by day.
public struct StudioBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        let night = colorScheme == .dark
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                Color(hex: night ? 0x0A0A0B : 0xF5F5F3)
                Grid(color: night ? .white.opacity(0.028) : .black.opacity(0.022))
                RadialGradient(
                    colors: [night ? Color.white.opacity(0.05) : Color.white.opacity(0.6), .clear],
                    center: UnitPoint(x: 0.62, y: 0.2),
                    startRadius: 0,
                    endRadius: max(size.width, size.height) * 0.5
                )
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

private struct Grid: View {
    let color: Color
    let spacing: CGFloat = 32

    var body: some View {
        Canvas { context, size in
            var path = Path()
            var x: CGFloat = 0
            while x <= size.width {
                path.addRect(CGRect(x: x, y: 0, width: 1, height: size.height))
                x += spacing
            }
            var y: CGFloat = 0
            while y <= size.height {
                path.addRect(CGRect(x: 0, y: y, width: size.width, height: 1))
                y += spacing
            }
            context.fill(path, with: .color(color))
        }
    }
}
