import Store
import StudioArt
import SwiftUI

/// Where agents' memory lives in the app.
enum MemoryBook {
    @MainActor static var store: MemoryStore?
}

/// Rules, Skills & Templates → Memory: every note agents keep between conversations, for everywhere and per project — read,
/// corrected, deleted, or added by hand.
struct MemorySettings: View {
    @State private var notes: [MemoryNote] = []
    @State private var adding = ""
    @State private var problem: String?

    private var projects: [Project] { AppDelegate.current?.projects.projects ?? [] }

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("A note for every conversation", text: $adding, prompt: Text("Such as: I prefer short answers in Russian"))
                        .onSubmit(add)
                    Button("Add", action: add).disabled(adding.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } footer: {
                Text("Agents read these before every conversation and keep new ones with remember, which asks first. Project notes are seen only in that project’s tasks.")
            }
            ForEach(groups, id: \.title) { group in
                Section(group.title) {
                    ForEach(group.notes) { note in
                        MemoryRow(note: note) { text in
                            var changed = note
                            changed.text = text
                            perform { try $0.save(changed) }
                        } delete: {
                            perform { try $0.delete(note.id) }
                        }
                    }
                }
            }
            if notes.isEmpty {
                Text("Nothing remembered yet.")
                    .foregroundStyle(.secondary)
            }
            if let problem {
                Text(verbatim: problem).foregroundStyle(StudioColor.failure)
            }
        }
        .formStyle(.grouped)
        .task {
            guard let store = MemoryBook.store else { return }
            do {
                for try await notes in store.changes() { self.notes = notes }
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private var groups: [(title: String, notes: [MemoryNote])] {
        let everywhere = notes.filter { $0.projectID == nil }
        var groups: [(String, [MemoryNote])] = everywhere.isEmpty ? [] : [(String(localized: "Everywhere"), everywhere)]
        for (id, items) in Dictionary(grouping: notes.filter { $0.projectID != nil }, by: { $0.projectID! }) {
            groups.append((projects.first { $0.id == id }?.name ?? String(localized: "A removed project"), items))
        }
        return groups
    }

    private func add() {
        let text = adding.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        perform { try $0.save(MemoryNote(text: text, author: "user")) }
        adding = ""
    }

    private func perform(_ change: (MemoryStore) throws -> Void) {
        guard let store = MemoryBook.store else { return }
        do { try change(store) } catch { problem = error.localizedDescription }
    }
}

private struct MemoryRow: View {
    let note: MemoryNote
    let save: (String) -> Void
    let delete: () -> Void
    @State private var text = ""

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                TextField("Note", text: $text, axis: .vertical)
                    .labelsHidden()
                    .onSubmit { if text != note.text, !text.isEmpty { save(text) } }
                Text(verbatim: (note.author == "user" ? String(localized: "You") : "@" + note.author) + " · "
                     + note.updatedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button(role: .destructive, action: delete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Forget this note")
            .accessibilityLabel("Forget this note")
        }
        .onAppear { text = note.text }
        .onChange(of: note.text) { text = note.text }
    }
}
