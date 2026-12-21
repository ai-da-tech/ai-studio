import SwiftUI

extension EnvironmentValues {
    @Entry var insideStudioGlassBar = false
}

extension View {
    /// Keep the control strip's original layout and hit targets, including in narrow split panes.
    func studioGlassBar(active: Bool = true) -> some View {
        environment(\.insideStudioGlassBar, active)
        .background {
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
    @AppStorage("glass.level") private var level = 1
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        if level == 0 || reduceTransparency || contrast == .increased {
            shape.fill(Color(nsColor: .controlBackgroundColor))
                .overlay(shape.strokeBorder(.secondary.opacity(0.5)))
        } else {
            Color.clear.glassEffect(level == 2 ? .regular.tint(Color.accentColor.opacity(0.12)) : .regular, in: shape)
        }
    }
}
