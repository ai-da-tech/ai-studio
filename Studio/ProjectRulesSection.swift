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
    /// The template the rules came from, to tell what changed since and to put it back.
    @State private var base: Choice?
    /// The template waiting for a yes before it replaces rules written by hand.
    @State private var replacing: Choice?

    private typealias Choice = RulesTemplateChoice

    private var templates: [Choice] { Choice.all(saved: saved) }

    var body: some View {
        if !isCompact { templatesSection }
        Section {
            if isCompact { templateMenu }
            LabeledContent("Branch") {
                TextField("Branch", text: $draft.rules.branch, prompt: Text("Not set"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .font(.code())
            }
            if !isCompact {
                LabeledContent("Commit message") {
                    TextField("Commit message", text: $draft.rules.commit, prompt: Text("Not set"))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .font(.code())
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
                // Rules are prose for people and agents: the page's font, not code's.
                TextEditor(text: $draft.rules.notes)
                    .font(.body)
                    .frame(minHeight: 220)
                    .scrollContentBackground(.hidden)
            } header: {
                Text("The Team’s Rules")
            } footer: {
                Text("Markdown, as written for people: commit types, reviews, tests, what never to do. Agents read it as it is.")
            }
            agentRulesSection
        }
    }

    // MARK: Each agent's own

    /// The project's agents, in the order they are listed elsewhere, and any other that has rules here.
    private var ruleAgents: [String] {
        ProjectRoles.handles(team: draft.team, agentIDs: draft.agentIDs, extra: draft.rules.ruleHandles)
    }

    private var agentRulesSection: some View {
        AgentRulesSection(rules: $draft.rules, agents: ruleAgents)
    }

    // MARK: Templates, in full

    /// Every template in sight: what each sets, the one the rules came from checked, and what changed since.
    private var templatesSection: some View {
        Section {
            templateRow(Choice(name: String(localized: "None"), rules: ProjectRules(), file: nil, isBuiltIn: false),
                        detail: String(localized: "No branch or commit rules; agents name them themselves"))
            ForEach(templates) { template in templateRow(template, detail: Choice.preview(template.rules)) }
            if let base, base.rules != draft.rules {
                HStack(spacing: 8) {
                    Image(systemName: "pencil.circle").foregroundStyle(StudioColor.waiting)
                    Text("Changed from “\(base.name)”").foregroundStyle(.secondary)
                    Spacer()
                    Button("Revert") { draft.rules = base.rules }
                    if let file = base.file {
                        Button("Update Template") { update(file, named: base.name) }
                            .help("Writes these rules into the template, for the projects that take it next")
                    }
                }
            }
            FlowLayout(spacing: 8, centerVertically: true) {
                Button("Save as Template…", systemImage: "square.and.arrow.down") {
                    templateName = draft.name
                    naming = true
                }
                .disabled(draft.rules.isEmpty)
                Button("Import from File…", systemImage: "doc.badge.plus") { importFile() }
                Button("Show in Finder", systemImage: "folder") { showFolder() }
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Template")
        } footer: {
            Text("A template fills the rules below; change them after as this project needs. Your templates are Markdown files in ~/.ai-studio/rules — to share with the team or keep in a repository. Agents → Library makes them and gives them to several projects.")
        }
        .alert("Save as Template", isPresented: $naming) {
            TextField("Name", text: $templateName)
            Button("Save") { saveTemplate() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It is kept as a Markdown file in ~/.ai-studio/rules, for new projects to take from the Template menu.")
        }
        .confirmationDialog(replacing.map { String(localized: "Replace the project’s rules with “\($0.name)”?") } ?? "",
                            isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }), presenting: replacing) { template in
            Button("Replace") { apply(template) }
        } message: { _ in
            Text("The branch, the commit message and the team’s rules written here give way to the template’s.")
        }
        .onAppear {
            saved = ProjectRulesTemplate.saved()
            if base == nil, let match = templates.first(where: { $0.rules == draft.rules && !draft.rules.isEmpty }) { base = match }
        }
    }

    /// A template to pick: its name and what it sets, checked when the rules are it.
    private func templateRow(_ template: Choice, detail: String) -> some View {
        let current = template.rules == draft.rules
        return HStack(spacing: 10) {
            Image(systemName: current ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(current ? StudioColor.accent : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: template.name)
                    if template.isBuiltIn {
                        Text("AI Studio").font(.caption2).foregroundStyle(.secondary)
                            .padding(.horizontal, 5).background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                }
                Text(verbatim: detail).font(template.rules.isEmpty ? .caption : .code(-2)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Spacer()
            if let file = template.file {
                Menu {
                    Button("Open in Editor") { NSWorkspace.shared.open(file) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                    Divider()
                    Button("Move to Trash", role: .destructive) { trash(file) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if !current { pick(template) } }
    }

    /// Rules written by hand, which no template has, are replaced only after a yes.
    private func pick(_ template: Choice) {
        if Choice.isHandWritten(draft.rules, saved: saved) { replacing = template } else { apply(template) }
    }

    private func apply(_ template: Choice) {
        withAnimation(.snappy) { draft.rules = template.rules }
        base = template.rules.isEmpty ? nil : template
        problem = nil
    }

    /// Writes the rules as they are now into the template's file.
    private func update(_ file: URL, named name: String) {
        do {
            try draft.rules.markdown.write(to: file, atomically: true, encoding: .utf8)
            saved = ProjectRulesTemplate.saved()
            base = Choice(name: name, rules: draft.rules, file: file, isBuiltIn: false)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func trash(_ file: URL) {
        do {
            try FileManager.default.trashItem(at: file, resultingItemURL: nil)
            saved = ProjectRulesTemplate.saved()
            if base?.file == file { base = nil }
        } catch {
            problem = error.localizedDescription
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
            let file = try ProjectRulesTemplate.save(draft.rules, named: name)
            saved = ProjectRulesTemplate.saved()
            base = Choice(name: file.deletingPathExtension().lastPathComponent, rules: draft.rules, file: file, isBuiltIn: false)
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

/// A rules template as the lists offer it: AI Studio's own or one of the files in ~/.ai-studio/rules. Edit Project →
/// Rules picks one for its project; Library makes them and gives one to several projects.
struct RulesTemplateChoice: Identifiable, Equatable {
    let name: String
    let rules: ProjectRules
    let file: URL?
    let isBuiltIn: Bool
    var id: String { (file?.path(percentEncoded: false) ?? "built-in:") + name }

    /// AI Studio's own, then the user's files.
    static func all(saved: [ProjectRulesTemplate]) -> [RulesTemplateChoice] {
        ProjectRulesTemplate.builtIn.map { RulesTemplateChoice(name: String(localized: String.LocalizationValue($0.name)), rules: $0.rules, file: nil, isBuiltIn: true) }
            + saved.map { RulesTemplateChoice(name: $0.name, rules: $0.rules, file: $0.file, isBuiltIn: false) }
    }

    /// What a template sets, on one line: the branch and the commit, else the start of its rules.
    static func preview(_ rules: ProjectRules) -> String {
        let parts = [rules.branch, rules.commit].filter { !$0.isEmpty }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        return rules.notes.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }

    /// Rules written by hand, which no template has: replaced by a template only after a yes.
    static func isHandWritten(_ rules: ProjectRules, saved: [ProjectRulesTemplate]) -> Bool {
        !rules.isEmpty && !all(saved: saved).contains { $0.rules == rules }
    }

    /// How a project's rules stand to this template: taken as they are, or taken and changed since — the same branch
    /// and commit, other rules; nil when they have nothing to do with it.
    func use(in project: ProjectRules) -> TemplateUse? {
        if project == rules { return rules.isEmpty ? nil : .same }
        let names = !rules.branch.isEmpty || !rules.commit.isEmpty
        return names && project.branch == rules.branch && project.commit == rules.commit ? .changed : nil
    }

    enum TemplateUse { case same, changed }
}

/// Each agent's own rules, one agent at a time: the agent picked above, its rules under it. Edit Project → Rules has
/// them for its project, a rules template's panel for the template.
struct AgentRulesSection: View {
    @Binding var rules: ProjectRules
    let agents: [String]
    /// The agent whose own rules are shown.
    @State private var ruleAgent = "review"

    private func hasRules(_ agent: String) -> Bool {
        rules.instructionFiles[agent]?.isEmpty == false || !(rules.agents[agent] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let shown = agents.contains(ruleAgent) ? ruleAgent : (agents.first ?? ruleAgent)
        Section {
            Picker("Agent", selection: Binding(get: { shown }, set: { ruleAgent = $0 })) {
                ForEach(agents, id: \.self) { agent in
                    Text(verbatim: "@\(agent)" + (hasRules(agent) ? " ●" : "")).tag(agent)
                }
            }
            TextEditor(text: Binding(get: { rules.agents[shown] ?? "" },
                                     set: { rules.agents[shown] = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }))
                .font(.body)
                .frame(minHeight: 200)
                .scrollContentBackground(.hidden)
                .overlay(alignment: .topLeading) {
                    if !hasRules(shown) {
                        Text(shown == "review" ? Self.reviewExample : "What @\(shown) does first and always in this project, step by step.")
                            .font(.body)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 1)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
            InstructionFilesView(handle: shown, rules: $rules).id(shown)
        } header: {
            Text("Rules for Each Agent")
        } footer: {
            Text("Only that agent gets them, in its instructions, whatever engine it runs on — the others don't. ● marks the agents that have rules. They go into a template with the rest.")
        }
    }

    private static let reviewExample: LocalizedStringKey = """
    Before the review:
    1. Find the task (its key in the branch or the commits) and its description; none is a finding.
    2. Find the ADR the task follows (docs/adr) and check the change against it; a departure blocks.
    3. If the front end changed, open the task's Figma screens and compare spacing, colours and states.
    End with: blockers, remarks, fine.
    """
}
