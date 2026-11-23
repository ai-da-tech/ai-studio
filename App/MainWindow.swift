import StudioArt
import SwiftUI

enum SidebarItem: String, CaseIterable, Identifiable {
    case feed, chats, meetings, automations, agents, tools, memory

    var id: Self { self }

    /// Sections the user works in, then sections that set AI Studio up.
    static let work: [Self] = [.feed, .chats, .meetings, .automations]
    static let setup: [Self] = [.agents, .tools, .memory]

    var title: LocalizedStringKey {
        switch self {
        case .feed: "Feed"
        case .chats: "Chats"
        case .meetings: "Meetings"
        case .automations: "Automations"
        case .agents: "Agents"
        case .tools: "Tools"
        case .memory: "Memory"
        }
    }

    /// One line under the title saying what the section is for.
    var subtitle: LocalizedStringKey {
        switch self {
        case .feed: "What agents did while you were away"
        case .chats: "Conversations with agents"
        case .meetings: "Calls AI Studio listened to"
        case .automations: "When something happens: which agent, and what it does"
        case .agents: "Model, instructions, tools and limits of each agent"
        case .tools: "Built-in and MCP tools, and what they may do"
        case .memory: "What AI Studio remembers about you"
        }
    }

    /// When the section starts working, by docs/ROADMAP.md.
    var arrives: LocalizedStringKey {
        switch self {
        case .tools: "Arrives with MCP support."
        case .chats, .agents: "Arrives with the first full interface."
        case .meetings: "Arrives with call support."
        case .feed, .automations: "Arrives with automations."
        case .memory: "Arrives after the first release."
        }
    }

    var symbol: String {
        switch self {
        case .feed: "list.bullet.below.rectangle"
        case .chats: "bubble.left.and.bubble.right"
        case .meetings: "mic"
        case .automations: "bolt"
        case .agents: "person.2"
        case .tools: "wrench.and.screwdriver"
        case .memory: "lightbulb"
        }
    }
}

struct MainWindow: View {
    let askPanel: AskPanelController
    @State private var selection: SidebarItem = .feed
    @State private var showsSidebar = true

    var body: some View {
        HStack(spacing: 0) {
            if showsSidebar {
                Sidebar(selection: $selection)
                    .frame(width: 232)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(8)
                    // The panel floats from the window's top edge and holds the window buttons, as macOS 26 sidebars do.
                    .ignoresSafeArea(.container, edges: .top)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            SectionView(item: selection)
        }
        .navigationTitle(selection.title)
        .toolbar(removing: .title)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    withAnimation(.snappy) { showsSidebar.toggle() }
                } label: {
                    Label("Sidebar", systemImage: "sidebar.left")
                }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .help("Show or hide the sidebar (⌃⌘S)")
            }
            ToolbarSpacer(.flexible)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    askPanel.show()
                } label: {
                    Label("Ask", systemImage: "circle.circle")
                }
                .help("Ask AI Studio (⌃⌥Space)")
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .containerBackground(for: .window) { StudioBackdrop() }
    }
}

/// The floating glass sidebar: room for the window buttons, the wordmark, the sections and what runs now.
private struct Sidebar: View {
    @Binding var selection: SidebarItem

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 44)
            HStack(spacing: 10) {
                HaloMark().frame(width: 20, height: 20)
                Text(verbatim: "ai studio")
                    .font(.system(.body, design: .monospaced, weight: .semibold))
                    .kerning(0.5)
                Spacer()
                Text(verbatim: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
            List(selection: Binding($selection)) {
                Section {
                    ForEach(SidebarItem.work) { row($0) }
                } header: {
                    GroupLabel("Work")
                }
                Section {
                    ForEach(SidebarItem.setup) { row($0) }
                } header: {
                    GroupLabel("Setup")
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            ActivityCard()
                .padding(10)
        }
    }

    private func row(_ item: SidebarItem) -> some View {
        Label(item.title, systemImage: item.symbol)
            .tag(item)
    }
}

/// A sidebar group's name: small monospaced capitals, like a label on an instrument panel.
private struct GroupLabel: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.caption2.monospaced())
            .textCase(.uppercase)
            .kerning(1)
            .foregroundStyle(.tertiary)
    }
}

/// A section's page: a compact header bar with the title and its purpose, a hairline, then the content.
private struct SectionView: View {
    let item: SidebarItem

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(item.title)
                    .font(.title3.weight(.semibold))
                Text(verbatim: "/")
                    .foregroundStyle(.tertiary)
                Text(item.subtitle)
                    .foregroundStyle(.secondary)
            }
            .font(.callout.monospaced())
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            Rectangle()
                .fill(StudioColor.hairline)
                .frame(height: 1)
            SectionPlaceholder(item: item)
        }
    }
}

/// A section that is not built yet: the mark at rest and when the section arrives.
private struct SectionPlaceholder: View {
    let item: SidebarItem

    var body: some View {
        VStack(spacing: 14) {
            HaloMark()
                .frame(width: 48, height: 48)
                .opacity(0.8)
            Text(item.arrives)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What runs in the background, at the foot of the sidebar.
private struct ActivityCard: View {
    var body: some View {
        // Stage 5 (docs/ROADMAP.md) lists running agents here, each with a step bar, and the day's cost.
        HStack(spacing: 8) {
            Rectangle()
                .fill(.tertiary)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text("No agents running")
            Spacer()
        }
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .padding(12)
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(StudioColor.hairline))
    }
}
