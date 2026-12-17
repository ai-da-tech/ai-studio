import Store
import StudioArt
import SwiftUI

/// Chats outside projects: the chosen chat in the middle, where you write; their history where Code has the file
/// tree, newest first, with a button for a new one.
struct ChatsPage: View {
    let list: ChatList
    /// The open chat; nil shows the newest.
    let selected: Chat.ID?
    let open: (Chat.ID) -> Void

    @AppStorage("ShowsChatHistory") private var showsHistory = true

    private var current: Chat? {
        selected.flatMap(list.chat) ?? list.chats.first
    }

    var body: some View {
        SectionPage(title: "Chats", subtitle: "Outside projects, on this Mac; kept between launches") {
            ProjectNavigatorSplit(shown: $showsHistory) {
                Group {
                    if let chat = current {
                        ChatPage(chat: chat, list: list, newChat: newChat)
                    } else {
                        empty
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } navigator: {
                NavigatorPanel(title: "History (\(list.chats.count))", symbol: "clock", dense: false) {
                    history
                } accessory: {
                    Button(action: newChat) {
                        Image(systemName: "square.and.pencil")
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("New Chat (⌘N)")
                    .accessibilityLabel("New Chat")
                }
            }
        } accessory: {
            PreviewToggle(preview: PreviewPanels.chats)
                .buttonStyle(.borderless)
            PanelToggle(side: .navigator, shown: $showsHistory, help: "Show or hide the history (⌥⌘0)")
        }
    }

    private var history: some View {
        List(selection: Binding(get: { current?.id }, set: { if let id = $0 { open(id) } })) {
            ForEach(list.chats) { chat in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: chat.title).lineLimit(1)
                    Text(chat.updatedAt, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .tag(chat.id)
                .contextMenu {
                    Button("Delete Chat", role: .destructive) { list.remove(chat) }
                }
            }
            if let error = list.errorMessage {
                Text(verbatim: error).foregroundStyle(StudioColor.failure).selectionDisabled()
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No chats yet").font(.title3.weight(.semibold))
            Button("New Chat", action: newChat)
                .buttonStyle(.borderedProminent)
        }
    }

    private func newChat() {
        if let chat = list.newChat() { open(chat.id) }
    }
}
