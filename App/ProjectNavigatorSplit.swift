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
    /// A page's own show-and-hide (Chats, Calls), in place of the project's.
    var shown: Binding<Bool>? = nil
    @ViewBuilder let content: () -> Content
    @ViewBuilder let navigator: () -> Navigator

    var body: some View {
        // Hidden, the navigator slides out as the window's sidebar does; the page keeps its views, so nothing jumps.
        let hidden = !alwaysShown && !(shown?.wrappedValue ?? showsPanel)
        if onRight {
            RememberedSplit(storageKey: "ProjectTreeFractionRight", minLeading: 560, minTrailing: 200, defaultFraction: 0.22, hidesTrailing: hidden) {
                content()
            } trailing: {
                navigator()
            }
        } else {
            RememberedSplit(storageKey: "ProjectTreeFraction", minLeading: 200, minTrailing: 560, defaultFraction: 0.8, hidesLeading: hidden) {
                navigator()
            } trailing: {
                content()
            }
        }
    }
}

/// A navigator's ground, as the file tree's: a bar with what it lists (and, at its end, a button such as New Chat),
/// a hairline, then the list.
struct NavigatorPanel<List: View, Accessory: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    @ViewBuilder let list: () -> List
    @ViewBuilder let accessory: () -> Accessory
    /// The tree inside, for ⌥⌘→ and ⌥⌘← on its sections.
    @State private var scope = UUID()

    init(title: LocalizedStringKey, symbol: String, @ViewBuilder list: @escaping () -> List,
         @ViewBuilder accessory: @escaping () -> Accessory) {
        self.title = title
        self.symbol = symbol
        self.list = list
        self.accessory = accessory
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Label { Text(title) } icon: { Image(systemName: symbol) }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                accessory()
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            list()
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .treeScoped(scope)
                .navigatorFocusTarget()
        }
        .frame(maxHeight: .infinity)
        .background(.quaternary.opacity(0.15))
    }
}

extension NavigatorPanel where Accessory == EmptyView {
    init(title: LocalizedStringKey, symbol: String, @ViewBuilder list: @escaping () -> List) {
        self.init(title: title, symbol: symbol, list: list) { EmptyView() }
    }
}

/// The side a page's navigator is on, as Code's file tree, for its show-and-hide button.
extension PanelToggle.Side {
    static var navigator: Self { UserDefaults.standard.object(forKey: EditorSettings.Key.filesOnRight) as? Bool ?? true ? .trailing : .leading }
}
