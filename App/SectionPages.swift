import Store
import StudioArt
import SwiftUI

/// A section's page: a bar with its title and what it is for — and, at its end, the page's own controls such as its
/// panels' toggles — then its content.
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
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(title)
                        .font(.headline)
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                accessory()
            }
            .padding(.horizontal, 20)
            .frame(height: 40)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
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
