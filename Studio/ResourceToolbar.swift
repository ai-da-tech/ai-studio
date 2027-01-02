import SwiftUI

/// Keep the filter and actions together when the connection name needs its own row.
struct ResourceToolbar<Heading: View, Controls: View>: View {
    @ViewBuilder let heading: Heading
    @ViewBuilder let controls: Controls

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                heading
                Spacer(minLength: 0)
                controls
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) { heading }
                FlowLayout(spacing: 6, centerVertically: true) { controls }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
