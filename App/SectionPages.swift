import Store
import StudioArt
import SwiftUI

/// A section's page: its title and what it is for on the window's line — and, at its end, the page's own controls such
/// as its panel's toggle — over its content.
struct SectionPage<Content: View, Accessory: View>: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let showsAccessory: Bool
    @ViewBuilder let content: () -> Content
    @ViewBuilder let accessory: () -> Accessory

    init(title: LocalizedStringKey, subtitle: LocalizedStringKey, showsAccessory: Bool = true, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder accessory: @escaping () -> Accessory) {
        self.title = title
        self.subtitle = subtitle
        self.content = content
        self.showsAccessory = showsAccessory
        self.accessory = accessory
    }

    var body: some View {
        // The page's title and actions sit on the window's own line, as a project's do (docs/DESIGN.md): every page
        // starts its content at the same height, and nothing moves from one bar to another between pages.
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    PageTitle(title: title, subtitle: subtitle)
                }
                .sharedBackgroundVisibility(.hidden)
                if showsAccessory, Accessory.self != EmptyView.self {
                    // Without a middle item the line fills from the left: the page's controls go to its right end.
                    ToolbarSpacer(.flexible)
                    ToolbarItem(placement: .primaryAction) {
                        // One row: a toolbar item given several views shows only the first.
                        HStack(spacing: 8) { accessory() }
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
    }
}

extension EnvironmentValues {
    /// The page's name is on a tab of the window's line, so its title shows only what it is for.
    @Entry var titleInTabs = false
}

/// A page's name on the window's line, and what it is for in grey; the grey goes first when the window narrows.
struct PageTitle: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    @Environment(\.titleInTabs) private var titleInTabs

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // A page that is one of a group's tabs is named on its tab already: "Providers" twice on one line said
            // nothing more (the user, 2026-12-13).
            if !titleInTabs {
                Text(title)
                    .font(.headline)
                    .fixedSize()
            }
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.leading, 4)
    }
}

extension SectionPage where Accessory == EmptyView {
    init(title: LocalizedStringKey, subtitle: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, subtitle: subtitle, content: content) { EmptyView() }
    }
}

/// Shows or hides a page's side panel, the same everywhere: the panel's side as the symbol, the accent while it
/// shows, and ⌥⌘0. The panel's state is the caller's, kept between launches.
struct PanelToggle: View {
    enum Side { case leading, trailing }
    let side: Side
    @Binding var shown: Bool
    /// What the panel holds, for the tooltip: "the details", "the calls"…
    let help: LocalizedStringKey

    var body: some View {
        Button {
            withAnimation(.snappy) { shown.toggle() }
        } label: {
            Image(systemName: side == .leading ? "sidebar.left" : "sidebar.right")
                .foregroundStyle(shown ? StudioColor.accent : .secondary)
        }
        .buttonStyle(.borderless)
        .keyboardShortcut("0", modifiers: [.command, .option])
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: Inbox

/// A page or pane with nothing to show yet, one pattern everywhere (docs/DESIGN.md): the mark, a title, a line or
/// two on how things get here and at most one action, in the middle of what it fills. The system's own empty view,
/// so it reads as the rest of macOS does.
struct EmptyPage<Actions: View>: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: Text
    @ViewBuilder let actions: Actions

    init(symbol: String, title: LocalizedStringKey, message: LocalizedStringKey, @ViewBuilder actions: () -> Actions) {
        self.symbol = symbol
        self.title = title
        self.message = Text(message)
        self.actions = actions()
    }

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            message
        } actions: {
            actions.buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension EmptyPage where Actions == EmptyView {
    init(symbol: String, title: LocalizedStringKey, message: LocalizedStringKey) {
        self.init(symbol: symbol, title: title, message: message) { EmptyView() }
    }
}

/// The page widths a column takes in the middle of the window (docs/DESIGN.md): reading — lists, conversations,
/// transcripts — and forms; anything wider fills the page.
enum PageWidth: CGFloat {
    case reading = 760
    case form = 880
}

extension View {
    /// The column at its page width, in the middle of what is left.
    func pageWidth(_ width: PageWidth, alignment: Alignment = .center) -> some View {
        frame(maxWidth: width.rawValue, alignment: alignment).frame(maxWidth: .infinity)
    }
}
