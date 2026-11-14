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
    @State private var selection: SidebarItem? = .feed

    var body: some View {
        NavigationSplitView {
            List(SidebarItem.allCases, selection: $selection) { item in
                Label(item.title, systemImage: item.symbol)
                    .tag(item)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
            .safeAreaInset(edge: .top) {
                HStack(spacing: 10) {
                    HaloMark().frame(width: 22, height: 22)
                    Text("Nimb").font(.headline)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        } detail: {
            ContentUnavailableView(
                selection?.title ?? "Nimb",
                systemImage: selection?.symbol ?? "circle",
                description: Text("Arrives in a later stage of docs/ROADMAP.md.")
            )
        }
        .frame(minWidth: 760, minHeight: 480)
    }
}
