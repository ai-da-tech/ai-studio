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
            RememberedSplit(storageKey: "ProjectTreeFractionRight", minLeading: 560, minTrailing: 200, defaultFraction: 0.22, panel: .trailing, hidesTrailing: hidden) {
                content()
            } trailing: {
                navigator()
            }
        } else {
            RememberedSplit(storageKey: "ProjectTreeFraction", minLeading: 200, minTrailing: 560, defaultFraction: 0.8, panel: .leading, hidesLeading: hidden) {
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

/// A list's foot, as a Mac list has it and the same on every page — Servers, Databases, Kubernetes, Files: add and
/// remove at the left, then what the page has of its own (a filter, a file to edit).
struct ListFoot<Add: View, Trailing: View>: View {
    @ViewBuilder let add: () -> Add
    /// Removes what is chosen; nil while nothing that can go is.
    var remove: (() -> Void)?
    var removeHelp: LocalizedStringKey = "Remove the chosen one"
    @ViewBuilder let trailing: () -> Trailing

    init(remove: (() -> Void)? = nil, removeHelp: LocalizedStringKey = "Remove the chosen one",
         @ViewBuilder add: @escaping () -> Add, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.add = add
        self.remove = remove
        self.removeHelp = removeHelp
        self.trailing = trailing
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack(spacing: 2) {
                add()
                Button { remove?() } label: { Image(systemName: "minus").frame(width: 22, height: 20) }
                    .disabled(remove == nil)
                    .help(removeHelp)
                    .accessibilityLabel("Remove")
                trailing()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.15))
        }
    }
}

extension ListFoot where Trailing == Spacer {
    init(remove: (() -> Void)? = nil, removeHelp: LocalizedStringKey = "Remove the chosen one", @ViewBuilder add: @escaping () -> Add) {
        self.init(remove: remove, removeHelp: removeHelp, add: add) { Spacer() }
    }
}

/// The foot's add: a plus, or a menu of the ways to add.
struct ListFootAdd<Items: View>: View {
    let help: LocalizedStringKey
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu {
            items()
        } label: {
            Image(systemName: "plus").frame(width: 22, height: 20)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(help)
        .accessibilityLabel(help)
    }
}

extension ListFootAdd where Items == EmptyView {
    /// A plain plus.
    static func button(_ help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "plus").frame(width: 22, height: 20) }
            .help(help)
            .accessibilityLabel(help)
    }
}
