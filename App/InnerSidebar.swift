import StudioArt
import SwiftUI

extension View {
    /// A page's own list on its left — databases, clusters, branches, servers — in the app's quiet pane colour
    /// rather than the bright sidebar material, which beside the app's sidebar made a third grey.
    func innerSidebar() -> some View {
        listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(StudioColor.pane)
    }
}
