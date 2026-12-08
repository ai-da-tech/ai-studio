import CodeEditing
import StudioArt
import SwiftUI

/// A project page with its navigator placed as Code places the file tree: on the same side, as wide, shown and
/// hidden with the same button (⌥⌘0). Databases, Kubernetes and Git use it, so they read the same way; Servers too,
/// with `alwaysShown`, as its page has no such button.
struct ProjectNavigatorSplit<Content: View, Navigator: View>: View {
    @AppStorage("ShowsProjectPanel") private var showsPanel = true
    @AppStorage(EditorSettings.Key.filesOnRight) private var onRight = true
    /// For a page without the project's toolbar, where the panel couldn't be shown again.
    var alwaysShown = false
    @ViewBuilder let content: () -> Content
    @ViewBuilder let navigator: () -> Navigator

    var body: some View {
        if !showsPanel && !alwaysShown {
            content()
        } else if onRight {
            RememberedSplit(storageKey: "ProjectTreeFractionRight", minLeading: 560, minTrailing: 200, defaultFraction: 0.22) {
                content()
            } trailing: {
                navigator()
            }
        } else {
            RememberedSplit(storageKey: "ProjectTreeFraction", minLeading: 200, minTrailing: 560, defaultFraction: 0.8) {
                navigator()
            } trailing: {
                content()
            }
        }
    }
}

/// A navigator's ground, as the file tree's: a bar with what it lists, a hairline, then the list.
struct NavigatorPanel<List: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    @ViewBuilder let list: () -> List

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Label { Text(title) } icon: { Image(systemName: symbol) }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            list()
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
        }
        .frame(maxHeight: .infinity)
        .background(.quaternary.opacity(0.15))
    }
}
