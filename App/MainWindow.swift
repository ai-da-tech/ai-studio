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
    @State private var selection: SidebarItem? = .feed

    var body: some View {
        NavigationSplitView {
            List(SidebarItem.allCases, selection: $selection) { item in
                Label(item.title, systemImage: item.symbol)
                    .tag(item)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 232)
            .safeAreaInset(edge: .top) {
                HStack(spacing: 10) {
                    HaloMark().frame(width: 24, height: 24)
                    Text("Nimb").font(.headline)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .safeAreaInset(edge: .bottom) {
                ActivityCard()
                    .padding(12)
            }
        } detail: {
            let item = selection ?? .feed
            SectionPlaceholder(item: item)
            .navigationTitle(item.title)
            .navigationSubtitle(item.subtitle)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        askPanel.show()
                    } label: {
                        Label("Ask", systemImage: "circle.circle")
                    }
                    .help("Ask Nimb (⌃⌥Space)")
                }
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .containerBackground(for: .window) { NimbSky() }
    }
}

/// A section that is not built yet: the mark at rest, the section's name and when it arrives.
private struct SectionPlaceholder: View {
    let item: SidebarItem

    var body: some View {
        VStack(spacing: 14) {
            HaloMark()
                .frame(width: 64, height: 64)
            Text(item.title)
                .font(.title2.weight(.semibold))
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
