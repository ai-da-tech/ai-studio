import Store
import SwiftUI

/// Free-form notes require review. Automatic learning keeps only known check names.
struct TaskKnowledgeSheet: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var topic = 0
    @State private var error: String?
    @State private var notes: [MemoryNote] = []
    @State private var query = ""
    @State private var hits: [HistoryHit] = []
    @State private var skills = false
    @State private var learn = true
    @State private var learnChecks = true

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
            Toggle("Remember successful project checks automatically", isOn: $learnChecks)
                .onAppear { learnChecks = UserDefaults.standard.object(forKey: "LearnChecks." + task.projectID.uuidString) as? Bool ?? true }
                .onChange(of: learnChecks) { UserDefaults.standard.set(learnChecks, forKey: "LearnChecks." + task.projectID.uuidString) }
                .help("Only recognized check names are saved, without arguments or output.")
            Toggle("Learn role workflows automatically from completed turns", isOn: $learn)
            .onAppear { learn = UserDefaults.standard.object(forKey: "LearnWorkflows." + task.projectID.uuidString) as? Bool ?? true }
            .onChange(of: learn) { UserDefaults.standard.set(learn, forKey: "LearnWorkflows." + task.projectID.uuidString) }
            .help("Only tool names are learned. Edit the project-workflow skill to keep your version.")
            Text(verbatim: workspace.project.name + " · " + (task.source.label ?? task.title)).lineLimit(1)
            HStack {
                Button("Draft a role skill…") { skills = true }
                    .disabled(latest == nil || workspace.agents.isEmpty)
                    .sheet(isPresented: $skills) {
                        ExperienceSkill(task: task, workspace: workspace, answer: latest ?? "")
                    }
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
            TextField("Search project notes and earlier tasks", text: $query)
            List {
                ForEach(notes.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) }) { item in
                    Text(verbatim: item.text).font(.callout).textSelection(.enabled)
                }
                ForEach(hits, id: \.id) { hit in
                    VStack(alignment: .leading) {
                        Text(verbatim: hit.title).bold()
                        Text(verbatim: hit.snippet.replacing(HistorySearch.matchStart, with: "").replacing(HistorySearch.matchEnd, with: ""))
                            .textSelection(.enabled)
                    }
                }
            }
            .task(id: query) {
                hits = []
                guard !query.isEmpty, let store = workspace.store else { return }
                let text = query, id = task.id, project = task.projectID
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    let found = try await Task.detached {
                        try store.relatedTasks(text, projectID: project, excluding: id)
                    }.value
                    try Task.checkCancellation()
                    hits = found
                } catch is CancellationError {} catch { self.error = error.localizedDescription }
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
                        for session in workspace.sessions.values { session.loadedMemory = nil }
                        note = ""
                        reload()
                    } catch { self.error = error.localizedDescription }
                }
                .buttonStyle(.glassProminent)
                .disabled(MemoryBook.store == nil || note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 720, height: 620)
        .onAppear { reload() }
    }

    private func reload() {
        do {
            notes = try MemoryBook.store?.notes(for: workspace.project.id).filter { $0.projectID == workspace.project.id } ?? []
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
