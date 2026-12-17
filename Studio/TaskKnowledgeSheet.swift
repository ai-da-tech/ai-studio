import Store
import SwiftUI

/// A task can contribute to the project's existing memory only after the user edits and saves the note.
struct TaskKnowledgeSheet: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var topic = 0
    @State private var error: String?
    @State private var notes: [MemoryNote] = []
    @State private var query = ""

    private var topics: [String] {
        [String(localized: "Architecture"), String(localized: "Business rules"), String(localized: "Services and dependencies"),
         String(localized: "Development conventions"), String(localized: "Decisions"), String(localized: "Known issues"),
         String(localized: "Environment"), String(localized: "Fixes")]
    }

    private var latest: String? {
        for entry in (workspace.entries[task.id] ?? []).reversed() {
            if case .turn(_, _, let answer, _, nil, _) = entry.kind, !answer.isEmpty { return answer }
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Project knowledge").font(.title2.bold())
            Text(verbatim: workspace.project.name + " · " + (task.source.label ?? task.title)).lineLimit(1)
            HStack {
                Picker("Category", selection: $topic) {
                    ForEach(topics.indices, id: \.self) { Text(verbatim: topics[$0]).tag($0) }
                }
                if let latest {
                    Button("Use last answer") { note = latest }.disabled(!note.isEmpty)
                }
            }
            TextEditor(text: $note).frame(height: 130)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
            Text("Saved notes are sent to project agents in future conversations. Remove secrets before saving.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Search project notes", text: $query)
            List(notes.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) }) { item in
                Text(verbatim: item.text).font(.callout).textSelection(.enabled)
            }
            if let error { Text(verbatim: error).foregroundStyle(.red) }
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save to project memory") {
                    do {
                        guard let store = MemoryBook.store else { return }
                        let source = task.source.label ?? task.title
                        let text = "[\(topics[topic])] \(source)\n" + note.trimmingCharacters(in: .whitespacesAndNewlines)
                        try store.save(MemoryNote(projectID: workspace.project.id, text: text, author: "user"))
                        note = ""
                        reload()
                    } catch { self.error = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent)
                .disabled(MemoryBook.store == nil || note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 600, height: 560)
        .onAppear { reload() }
    }

    private func reload() {
        do {
            notes = try MemoryBook.store?.notes(for: workspace.project.id).filter { $0.projectID == workspace.project.id } ?? []
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
