import Store
import StudioArt
import SwiftUI

/// Chats outside projects: their history on the left, newest first, with a button for a new one; the chosen chat
/// on the right, where you write.
struct ChatsPage: View {
    let list: ChatList
    /// The open chat; nil shows the newest.
    let selected: Chat.ID?
    let open: (Chat.ID) -> Void

    @AppStorage("ChatHistoryWidth") private var historyWidth = 240.0

    private var current: Chat? {
        selected.flatMap(list.chat) ?? list.chats.first
    }

    var body: some View {
        HStack(spacing: 0) {
            history
                .frame(width: historyWidth)
            Divider()
            Group {
                if let chat = current {
                    ChatPage(chat: chat, list: list)
                } else {
                    empty
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("History")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: newChat) {
                    Image(systemName: "square.and.pencil")
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("New Chat (⌘N)")
                .accessibilityLabel("New Chat")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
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
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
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
