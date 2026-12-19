import SwiftUI

extension View {
    /// Keep the control strip's original layout and hit targets, including in narrow split panes.
    func studioGlassBar(active: Bool = true) -> some View {
        background {
            if active {
                StudioGlassSurface()
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct StudioGlassSurface: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        if reduceTransparency || contrast == .increased {
            shape.fill(Color(nsColor: .controlBackgroundColor))
                .overlay(shape.strokeBorder(.secondary.opacity(0.5)))
        } else {
            Color.clear.glassEffect(.regular, in: shape)
        }
    }
}
