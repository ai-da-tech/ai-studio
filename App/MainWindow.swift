import NimbArt
import SwiftUI

enum SidebarItem: String, CaseIterable, Identifiable {
    case feed, chats, meetings, automations, agents, tools, memory

    var id: Self { self }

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
        case .meetings: "Calls Nimb listened to"
        case .automations: "When something happens: which agent, and what it does"
        case .agents: "Model, instructions, tools and limits of each agent"
        case .tools: "Built-in and MCP tools, and what they may do"
        case .memory: "What Nimb remembers about you"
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
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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
                .help("Ask Nimb (⌃⌥Space)")
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .containerBackground(for: .window) { NimbSky() }
    }
}

/// The floating glass sidebar: room for the window buttons, the mark, the sections and what runs now.
private struct Sidebar: View {
    @Binding var selection: SidebarItem

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 44)
            HStack(spacing: 10) {
                HaloMark().frame(width: 24, height: 24)
                Text("Nimb").font(.headline)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            List(SidebarItem.allCases, selection: Binding($selection)) { item in
                Label(item.title, systemImage: item.symbol)
                    .tag(item)
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            ActivityCard()
                .padding(10)
        }
    }
}

/// A section's page: its title and purpose in large type, then its content.
private struct SectionView: View {
    let item: SidebarItem

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.title)
                .font(.largeTitle.weight(.bold))
            Text(item.subtitle)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
            SectionPlaceholder(item: item)
        }
        .padding(.horizontal, 28)
        .padding(.top, 8)
    }
}

/// A section that is not built yet: the mark at rest and when the section arrives.
private struct SectionPlaceholder: View {
    let item: SidebarItem

    var body: some View {
        VStack(spacing: 14) {
            HaloMark()
                .frame(width: 64, height: 64)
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
        // Stage 5 (docs/ROADMAP.md) shows running agents and the next call here.
        HStack(spacing: 8) {
            Circle()
                .fill(.secondary)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text("No agents running")
                .font(.callout.monospaced())
            Spacer()
        }
        .foregroundStyle(.secondary)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
