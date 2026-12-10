import Store
import StudioArt
import SwiftUI

/// A section's page: its title and what it is for on the window's line — and, at its end, the page's own controls such
/// as its panel's toggle — over its content.
struct SectionPage<Content: View, Accessory: View>: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    @ViewBuilder let content: () -> Content
    @ViewBuilder let accessory: () -> Accessory

    init(title: LocalizedStringKey, subtitle: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder accessory: @escaping () -> Accessory) {
        self.title = title
        self.subtitle = subtitle
        self.content = content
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
                if Accessory.self != EmptyView.self {
                    // Without a middle item the line fills from the left: the page's controls go to its right end.
                    ToolbarSpacer(.flexible)
                    ToolbarItem(placement: .primaryAction) {
                        accessory()
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
    }
}

/// A page's name on the window's line, and what it is for in grey; the grey goes first when the window narrows.
struct PageTitle: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.headline)
                .fixedSize()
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

/// A page with nothing to show yet: the mark, what it is for and how things get here.
struct EmptyPage: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
