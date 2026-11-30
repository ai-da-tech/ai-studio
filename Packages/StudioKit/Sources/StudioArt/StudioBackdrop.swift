import SwiftUI

/// The surface behind AI Studio's windows, design v3: by night JetBrains New UI Dark's editor grey, like
/// ai-editor; by day a cool white, so the Mac's own materials stay calm on it.
public struct StudioBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        StudioColor.ground
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}
