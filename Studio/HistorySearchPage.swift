import Store
import StudioArt
import SwiftUI

/// What was said in past chats and on every project's tasks, found by its words: chats and tasks apart, each with the
/// passage that matched; choosing one opens it.
struct HistorySearchPage: View {
    let search: HistorySearch?
    let projects: ProjectList
    /// Grows with each ⇧⌘F: the field takes the focus again.
    let focusRequests: Int
    let open: (HistoryHit) -> Void

    /// Kept while other pages are open, so coming back from a result shows the same results.
    @SceneStorage("HistorySearchQuery") private var query = ""
    @State private var hits: [HistoryHit] = []
    @State private var searched = ""
    @State private var errorMessage: String?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        SectionPage(title: "Search", subtitle: "What was said in chats and on tasks") {
            VStack(spacing: 0) {
                field
                    .padding(12)
                Divider()
                results
            }
        }
        .onAppear { fieldFocused = true }
        .onChange(of: focusRequests) { fieldFocused = true }
        // Each pause in typing searches once.
        .task(id: query) {
            let text = query
            if !text.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            await run(text)
        }
    }

    private var field: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Words from chats and tasks", text: $query)
                .textFieldStyle(.plain)
                .focused($fieldFocused)
                .onSubmit { if let first = chatHits.first ?? taskHits.first { open(first) } }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Clear")
                    .accessibilityLabel("Clear")
            }
        }
        .font(.title3)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
    }

    private var chatHits: [HistoryHit] { hits.filter { $0.kind == .chat } }
    private var taskHits: [HistoryHit] { hits.filter { $0.kind == .task } }

    @ViewBuilder private var results: some View {
        if let errorMessage {
            note(Text(verbatim: errorMessage).foregroundStyle(StudioColor.failure))
        } else if searched.trimmingCharacters(in: .whitespaces).isEmpty {
            note(Text("Type words from a chat or a task: what was asked, answered or commented. Parts of words are found too."))
        } else if hits.isEmpty {
            note(Text("Nothing found for “\(searched)”"))
        } else {
            List {
                if !chatHits.isEmpty {
                    Section("Chats (\(chatHits.count))") {
                        ForEach(chatHits) { row($0, place: nil) }
                    }
                }
                if !taskHits.isEmpty {
                    Section("Tasks (\(taskHits.count))") {
                        ForEach(taskHits) { hit in row(hit, place: hit.projectID.flatMap(projects.project)?.name) }
                    }
                }
            }
        }
    }

    private func note(_ text: Text) -> some View {
        text
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func row(_ hit: HistoryHit, place: String?) -> some View {
        Button { open(hit) } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: hit.kind == .chat ? "bubble.left" : "checklist")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: hit.title)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(hit.date, format: .relative(presentation: .named))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    if let place {
                        Text(verbatim: place)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(Self.highlighted(hit.snippet))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(hit.kind == .chat ? "Open the chat" : "Open the task")
    }

    /// The snippet on one line, the words found in it bold and in the text's own colour.
    static func highlighted(_ snippet: String) -> AttributedString {
        var text = AttributedString()
        let flat = snippet.replacing(/\s+/, with: " ")
        for (index, part) in flat.split(separator: HistorySearch.matchStart, omittingEmptySubsequences: false).enumerated() {
            if index == 0 {
                text += AttributedString(String(part))
                continue
            }
            let pieces = part.split(separator: HistorySearch.matchEnd, maxSplits: 1, omittingEmptySubsequences: false)
            var match = AttributedString(String(pieces[0]))
            match.inlinePresentationIntent = .stronglyEmphasized
            match.foregroundColor = .primary
            text += match
            if pieces.count > 1 { text += AttributedString(String(pieces[1])) }
        }
        return text
    }

    private func run(_ text: String) async {
        guard let search, !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            hits = []
            searched = text
            errorMessage = nil
            return
        }
        let result = await Task.detached(priority: .userInitiated) { () -> Result<[HistoryHit], any Error> in
            Result { try search.search(text) }
        }.value
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let found):
            hits = found
            errorMessage = nil
        case .failure(let error):
            hits = []
            errorMessage = error.localizedDescription
        }
        searched = text
    }
}
