import SwiftUI

/// The surface behind AI Studio's windows: plain and neutral, as the editor area of the JetBrains New UI
/// themes — dark grey by night, white by day.
public struct StudioBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        Color(hex: colorScheme == .dark ? 0x1E1F22 : 0xFFFFFF)
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}
