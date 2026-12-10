import AppKit
import Store
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

/// The project's rules for its agents — the branch a task goes on, the commit subject, the team's rules in Markdown —
/// and the templates, Markdown files in ~/.ai-studio/rules, that give a project another's rules in one pick
/// (docs/SCREENS.md).
struct ProjectRulesSection: View {
    @Bindable var draft: ProjectDraft
    /// New Project shows only the template and the branch, its rules being set up later in full.
    var isCompact = false
    @State private var saved = ProjectRulesTemplate.saved()
    @State private var naming = false
    @State private var templateName = ""
    @State private var problem: String?

    var body: some View {
        Section {
            templateMenu
            LabeledContent("Branch") {
                TextField("Branch", text: $draft.rules.branch, prompt: Text(verbatim: "{type}/{key}"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .font(.body.monospaced())
            }
            if !isCompact {
                LabeledContent("Commit message") {
                    TextField("Commit message", text: $draft.rules.commit, prompt: Text(verbatim: "{type}: {key} {summary}"))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .font(.body.monospaced())
                }
            }
        } header: {
            Text("Rules")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Every agent gets these with a task and keeps to them, whatever model answers; Commit & Pull Request names the branch the same way. {key} is the tracker’s key (SHN-6476), {type} the kind of change the agent picks by the rules below (feat, fix…), {summary} what the commit does, {slug} the title, {id} the task’s id.")
                if let example {
                    Text("A task from SHN-6476 goes on \(example).")
                        .foregroundStyle(.secondary)
                }
                if let problem {
                    Text(verbatim: problem).foregroundStyle(StudioColor.failure)
                }
            }
        }
        if !isCompact {
            Section {
                TextEditor(text: $draft.rules.notes)
                    .font(.callout.monospaced())
                    .frame(minHeight: 220)
                    .scrollContentBackground(.hidden)
            } header: {
                Text("The Team’s Rules")
            } footer: {
                Text("Markdown, as written for people: commit types, reviews, tests, what never to do. Agents read it as it is.")
            }
        }
    }

    /// The branch a Jira task would go on, to see the template work.
    private var example: String? {
        draft.rules.branch(key: "SHN-6476", title: "Employee profile", id: UUID(uuidString: "6F0B1E2A-0000-4000-8000-000000000000")!, type: "feat")
    }

    private var templateMenu: some View {
        LabeledContent("Template") {
            Menu {
                if !saved.isEmpty {
                    Section("Saved") {
                        ForEach(saved) { template in
                            Button(template.name) { draft.rules = template.rules }
                        }
                    }
                }
                Section("AI Studio") {
                    ForEach(ProjectRulesTemplate.builtIn) { template in
                        Button(LocalizedStringKey(template.name)) { draft.rules = template.rules }
                    }
                }
                Divider()
                Button("Import from File…", systemImage: "doc.badge.plus") { importFile() }
                Button("Save as Template…", systemImage: "square.and.arrow.down") {
                    templateName = draft.name
                    naming = true
                }
                .disabled(draft.rules.isEmpty)
                Button("Show Templates in Finder", systemImage: "folder") { showFolder() }
                Divider()
                Button("No Rules") { draft.rules = ProjectRules() }
                    .disabled(draft.rules.isEmpty)
            } label: {
                Text(chosenName)
            }
            .fixedSize()
        }
        .alert("Save as Template", isPresented: $naming) {
            TextField("Name", text: $templateName)
            Button("Save") { saveTemplate() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It is kept as a Markdown file in ~/.ai-studio/rules, for new projects to take from the Template menu.")
        }
        .onAppear { saved = ProjectRulesTemplate.saved() }
    }

    /// The template the rules are now, by name; "Own" once they were changed by hand.
    private var chosenName: LocalizedStringKey {
        if draft.rules.isEmpty { return "None" }
        if let template = saved.first(where: { $0.rules == draft.rules }) { return LocalizedStringKey(template.name) }
        if let template = ProjectRulesTemplate.builtIn.first(where: { $0.rules == draft.rules }) { return LocalizedStringKey(template.name) }
        return "Own"
    }

    /// A Markdown file's rules, its front matter naming the branch and the commit, the rest the team's rules.
    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText, .plainText]
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a Markdown file with the rules")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            draft.rules = ProjectRules(markdown: try String(contentsOf: url, encoding: .utf8))
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func saveTemplate() {
        let name = templateName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        do {
            try ProjectRulesTemplate.save(draft.rules, named: name)
            saved = ProjectRulesTemplate.saved()
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func showFolder() {
        let folder = ProjectRulesTemplate.folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}
