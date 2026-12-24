import Store
import StudioArt
import SwiftUI

/// One thing the palette can open or do.
struct PaletteItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let action: () -> Void
}

/// ⌘K: find a task, chat, project or section by a few letters and open it, or run an action, without the mouse.
struct CommandPalette: View {
    let items: [PaletteItem]
    let close: () -> Void
    var prompt: LocalizedStringKey = "Tasks, chats, projects, actions"
    var queryChanged: (String) -> Void = { _ in }
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool

    private var found: [PaletteItem] {
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return Array(items.prefix(60)) }
        return Array(items.filter { item in
            let text = (item.title + " " + item.subtitle).lowercased()
            return words.allSatisfy { text.contains($0) }
        }.prefix(60))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $query, prompt: Text(prompt))
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit(run)
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
            }
            .padding(14)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(found.enumerated()), id: \.element.id) { index, item in
                            HStack(spacing: 10) {
                                Image(systemName: item.symbol)
                                    .frame(width: 20)
                                    .foregroundStyle(index == highlighted ? .white : .secondary)
                                Text(verbatim: item.title).lineLimit(1)
                                Text(verbatim: item.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(index == highlighted ? .white.opacity(0.8) : .secondary)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .foregroundStyle(index == highlighted ? .white : .primary)
                            .background(index == highlighted ? StudioColor.accent : .clear, in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                            .onTapGesture { highlighted = index; run() }
                            .id(index)
                        }
                        if found.isEmpty {
                            Text("Nothing matches").foregroundStyle(.secondary).padding(20)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: highlighted) { proxy.scrollTo(highlighted) }
            }
        }
        .frame(width: 600, height: 440)
        .onAppear { focused = true }
        .onChange(of: query) { highlighted = 0; queryChanged(query) }
    }

    private func move(_ step: Int) {
        guard !found.isEmpty else { return }
        highlighted = (highlighted + step + found.count) % found.count
    }

    private func run() {
        guard found.indices.contains(highlighted) else { return }
        let item = found[highlighted]
        close()
        item.action()
    }
}
