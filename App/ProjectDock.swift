#if !EDITOR_ONLY
import AgentKit
import MCPKit
import TaskSources
#endif
import AppKit
import CodeEditing
import Debugging
import Environments
import Running
import LanguageServers
import Store
import StudioArt
import SwiftUI

/// The Editor mode before a file is open: where files come from.
struct EditorHome: View {
    let hasFiles: Bool

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
            Text(hasFiles ? "Pick a file’s tab above" : "Open a file from the tree")
                .font(.title3.weight(.semibold))
            hint
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var hint: Text {
        #if EDITOR_ONLY
        Text("Git — the changes with their diffs, the commit, history and branches — opens from the line under the files (⌘9); the terminal is under ⌃`.")
        #else
        Text("Git — the changes with their diffs, the commit, history and branches — opens from the line under the files (⌘9); tasks and their agents are in Tasks.")
        #endif
    }
}

/// The project's name and where it runs, as a coloured badge: this Mac, an SSH host or a sandbox.
/// The project's pages as tabs in the title bar: each as wide as its name, the chosen one in a soft pill — not a
/// segmented control, whose segments all take the widest name's width.
/// The project's views as icons along its bottom, at the right, as an IDE's tool window buttons: the shown one lit; Git,
/// Databases or Kubernetes picked again goes back to the tasks.
struct ProjectDock: View {
    struct Item {
        let mode: ProjectView.Mode
        let symbol: String
        let title: LocalizedStringKey
        let detail: LocalizedStringKey
    }

    let items: [Item]
    let chosen: ProjectView.Mode
    /// Tasks or Code in a window of its own, from their buttons' menu.
    var openInWindow: ((ProjectView.Mode) -> Void)?
    let pick: (ProjectView.Mode) -> Void
    /// The chosen button's glass, which flows to the next one picked (Liquid Glass, the user's request of 2026-12-17).
    @Namespace private var glass

    var body: some View {
        ViewThatFits(in: .horizontal) {
            buttons(labeled: true)
            buttons(labeled: false)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 10)
        .frame(height: 34)
        .animation(.snappy(duration: 0.22), value: chosen)
    }

    private func buttons(labeled: Bool) -> some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 4) {
                ForEach(items, id: \.mode) { item in
                    DockButton(item: item, isChosen: item.mode == chosen, glass: glass, showsTitle: labeled || item.mode == chosen) { pick(item.mode) }
                        .contextMenu {
                            if let openInWindow, item.mode == .agents || item.mode == .editor {
                                Button(item.mode == .agents ? "Open Tasks in New Window" : "Open Code in New Window") { openInWindow(item.mode) }
                            }
                        }
                }
            }
        }
    }
}

/// One view at the project's bottom, in the app's colours: grey, the shown one tinted in a pill with its name.
struct DockButton: View {
    let item: ProjectDock.Item
    let isChosen: Bool
    let glass: Namespace.ID
    let showsTitle: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: item.symbol)
                    .font(.callout.weight(.semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isChosen ? AnyShapeStyle(.tint) : hovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                if showsTitle {
                    Text(item.title)
                        .font(.callout.weight(isChosen ? .semibold : .regular))
                        .foregroundStyle(isChosen || hovered ? .primary : .secondary)
                        .fixedSize()
                        .transition(.opacity.combined(with: .move(edge: .leading)))
                }
            }
            .padding(.horizontal, isChosen ? 10 : 7)
            .frame(minWidth: 28)
            .frame(height: 28)
            .background {
                if !isChosen && hovered { Capsule().fill(Color.primary.opacity(0.07)) }
            }
            .glassEffect(isChosen ? .regular.interactive() : .identity, in: Capsule())
            .glassEffectID(item.mode, in: glass)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(Text("\(Text(item.title)): \(Text(item.detail))"))
        .accessibilityLabel(Text(item.title))
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

/// Tabs in the middle of the window's line: a project's Tasks | Code, Setup's sections.
struct ModeTabs<Value: Hashable>: View {
    @Binding var selection: Value
    let tabs: [(Value, LocalizedStringKey)]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs.indices, id: \.self) { index in
                let (value, title) = tabs[index]
                let chosen = value == selection
                Button { selection = value } label: {
                    Text(title)
                        .font(.system(size: 13, weight: chosen ? .semibold : .regular))
                        .foregroundStyle(chosen ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .padding(.horizontal, 12)
                        .frame(height: 26)
                        .background {
                            if chosen { Capsule().fill(Color.primary.opacity(0.10)) }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .padding(2)
        // Its own glass, as the toolbar's other items have (the toolbar's shared one is hidden for it).
        .glassEffect(.regular, in: Capsule())
        .fixedSize()
    }
}

struct ProjectTitle: View {
    let project: Project

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: project.name)
                .font(.headline)
                .lineLimit(1)
            // Not a Label: a toolbar shows a label's icon alone.
            HStack(spacing: 4) {
                Image(systemName: project.environment.symbol)
                Text(verbatim: project.environment.summary).lineLimit(1)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
        }
        .fixedSize()
        .help(Text("\(project.environment.summary) — \(project.repositories.map(\.name).joined(separator: ", ")). Click to edit the project."))
    }

    private var tint: Color {
        switch project.environment.kind {
        case .local: .secondary
        case .ssh: .orange
        case .sandbox: StudioColor.accent
        }
    }
}

/// Two panes one over the other with a draggable divider; the bottom pane's share of the height is remembered.
/// Without a bottom pane the top one fills the height.
struct RememberedVSplit<Top: View, Bottom: View>: View {
    /// The bottom's share until the user drags: the Git diff's and the bottom panel's, so they open alike.
    static var bottomShare: Double { 0.38 }

    let minTop: CGFloat
    let minBottom: CGFloat
    @AppStorage private var fraction: Double
    @State private var dragStart: Double?
    private let top: Top
    private let bottom: Bottom?

    init(storageKey: String, minTop: CGFloat, minBottom: CGFloat, defaultFraction: Double = bottomShare,
         @ViewBuilder top: () -> Top, @ViewBuilder bottom: () -> Bottom?) {
        _fraction = AppStorage(wrappedValue: defaultFraction, storageKey)
        self.minTop = minTop
        self.minBottom = minBottom
        self.top = top()
        self.bottom = bottom()
    }

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let open = clamped(fraction, height: height) * height
            VStack(spacing: 0) {
                top.frame(height: bottom == nil ? height : max(height - open - 1, 0))
                if let bottom {
                    Rectangle()
                        .fill(StudioColor.hairline)
                        .frame(height: 1)
                        .overlay {
                            Color.clear
                                .frame(height: 9)
                                .contentShape(Rectangle())
                                .onHover { inside in
                                    if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                                }
                                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .onChanged { drag in
                                        let start = dragStart ?? clamped(fraction, height: height)
                                        dragStart = start
                                        fraction = clamped(start - drag.translation.height / height, height: height)
                                    }
                                    .onEnded { _ in dragStart = nil })
                        }
                    bottom.frame(height: open)
                }
            }
        }
    }

    private func clamped(_ value: Double, height: CGFloat) -> Double {
        guard height > minTop + minBottom else { return 0.5 }
        return min(max(value, minBottom / height), 1 - minTop / height)
    }
}
