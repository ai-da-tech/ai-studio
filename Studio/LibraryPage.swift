import AgentKit
import AppKit
import Store
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

/// Agents → Library: one place to make what agents work by and give it to projects — rules templates,
/// skills, team templates and engine presets — and the notes they keep in memory, which were Settings → Memory. They were spread over Edit Project → Rules and Skills, Settings → Skills,
/// the Agents page's Preset menu and Edit Project → Agents (the user, 2026-12-13). Edit Project keeps its own Rules and
/// Skills for one project.
struct LibraryPage: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces

    enum Part: String, CaseIterable {
        case packs, rules, skills, templates, memory
    }

    static let partKey = "library.part"
    @AppStorage(LibraryPage.partKey) private var part = Part.rules

    var body: some View {
        SectionPage(title: "Library", subtitle: "Packs, rules, skills, templates and memory: made once, given to projects") {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Picker("Section", selection: $part) {
                        Text("Packs").tag(Part.packs)
                        Text("Rules").tag(Part.rules)
                        Text("Skills").tag(Part.skills)
                        Text("Templates").tag(Part.templates)
                        Text("Memory").tag(Part.memory)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                }
                .font(.callout)
                .controlSize(.small)
                .padding(.horizontal, 12)
                .frame(height: 40)
                .studioGlassBar()
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                switch part {
                case .packs: PacksLibrary(projects: projects, workspaces: workspaces)
                case .rules: RulesLibrary(projects: projects, workspaces: workspaces)
                case .skills: SkillsLibrary(projects: projects, workspaces: workspaces)
                case .templates: TemplatesLibrary(projects: projects, workspaces: workspaces)
                case .memory: MemorySettings()
                }
            }
        }
        #if DEBUG
        // `-StudioLibraryPart packs|rules|skills|templates|memory` opens that part, for screenshots.
        .onAppear { if let shown = UserDefaults.standard.string(forKey: "StudioLibraryPart").flatMap(Part.init(rawValue:)) { part = shown } }
        #endif
    }
}

// MARK: Pieces

/// A group's title in the list, and what it is in a sentence — as the Agents page has them.
struct LibraryHeading: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.title3.weight(.semibold))
            Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A row of the list, as an agent's: a symbol, the name and a line of what it is, and on the right where it is used.
/// The picked one is lit; its panel is on the right.
struct LibraryRow<Badge: View>: View {
    let symbol: String
    let title: Text
    let detail: Text
    let trailing: Text
    let isPicked: Bool
    let pick: () -> Void
    @ViewBuilder var badge: Badge

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 15))
                    .foregroundStyle(StudioColor.accent)
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        title.font(.body.weight(.semibold)).lineLimit(1)
                        badge
                    }
                    detail.font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 12)
                trailing.font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(isPicked ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }
}

/// A small grey capsule beside a row's name: AI Studio, Off.
struct LibraryBadge: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text).font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal, 5).background(Capsule().fill(Color.primary.opacity(0.08)))
            .fixedSize()
    }
}

/// The head of a panel: what is picked.
struct LibraryInspectorHead: View {
    let symbol: String
    let title: Text
    let detail: Text

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 20))
                .foregroundStyle(StudioColor.accent)
                .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                title.font(.headline)
                detail.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }
}

/// "Apply to Project…": a menu of the projects, disabled while there are none.
private struct ApplyToProjectMenu: View {
    let projects: [Project]
    var disabled = false
    let apply: (Project) -> Void

    var body: some View {
        Menu("Apply to Project…") {
            ForEach(projects) { project in
                Button { apply(project) } label: { Label(project.name, systemImage: project.environment.symbol) }
            }
        }
        .fixedSize()
        .disabled(projects.isEmpty || disabled)
    }
}

// MARK: Rules

/// Rules templates: AI Studio's own and the user's Markdown files in ~/.ai-studio/rules, each with the projects that
/// use it.
private struct RulesLibrary: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    @State private var saved = ProjectRulesTemplate.saved()
    @State private var picked: String?
    @State private var problem: String?

    private var templates: [RulesTemplateChoice] { RulesTemplateChoice.all(saved: saved) }
    private var shown: RulesTemplateChoice? { templates.first { $0.id == picked } ?? templates.first }

    var body: some View {
        // The rules are text to read: the chosen template takes the page's width, the list of templates a column on
        // its left — in a 320-point panel they couldn't be read (the user, 2026-12-13).
        RememberedSplit(storageKey: "LibraryList", minLeading: 340, minTrailing: 360, panel: .resizableLeading) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 12) {
                        LibraryHeading(title: "AI Studio’s", detail: "The branch a task goes on and how commits are written, as teams usually have them. Duplicate one to change it.")
                        AgentList {
                            ForEach(templates.filter(\.isBuiltIn)) { row($0) }
                        }
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        // The words across the column, the buttons under them: beside the buttons they were a narrow
                        // strip. And "rules", not "template": Templates is the next tab, about teams and presets.
                        LibraryHeading(title: "Yours", detail: "Markdown files in ~/.ai-studio/rules — to share with the team or keep in a repository: the branch and the commit in front matter, the team’s rules below.")
                        HStack {
                            Button { create(ProjectRules(), named: String(localized: "New Rules")) } label: { Label("New Rules…", systemImage: "plus") }
                            Menu {
                                Button("Import from File…", systemImage: "doc.badge.plus") { importFile() }
                                Button("Show in Finder", systemImage: "folder") {
                                    try? FileManager.default.createDirectory(at: ProjectRulesTemplate.folder, withIntermediateDirectories: true)
                                    NSWorkspace.shared.open(ProjectRulesTemplate.folder)
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .accessibilityLabel("More")
                        }
                        let mine = templates.filter { !$0.isBuiltIn }
                        if mine.isEmpty {
                            note("None yet: make one here, or save a project’s rules as one in Edit Project → Rules.")
                        } else {
                            AgentList {
                                ForEach(mine) { row($0) }
                            }
                        }
                        if let problem {
                            Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure)
                        }
                    }
                }
                .padding(16)
            }
        } trailing: {
            if let shown {
                RulesTemplateInspector(template: shown, projects: projects, workspaces: workspaces, saved: saved,
                                       duplicate: { create($0.rules, named: String(localized: "Copy of \($0.name)")) },
                                       changed: { file in
                                           saved = ProjectRulesTemplate.saved()
                                           picked = file.flatMap { file in templates.first { $0.file == file }?.id }
                                       })
                    .id(shown.id)
                    .frame(maxWidth: .infinity)
            }
        }
        .onAppear { saved = ProjectRulesTemplate.saved() }
    }

    private func row(_ template: RulesTemplateChoice) -> some View {
        let users = projects.projects.filter { template.use(in: $0.rules) != nil }.count
        let preview = RulesTemplateChoice.preview(template.rules)
        return LibraryRow(symbol: "list.bullet.clipboard", title: Text(verbatim: template.name),
                          detail: preview.isEmpty ? Text("No rules yet") : Text(verbatim: preview),
                          trailing: users == 0 ? Text("Not used") : Text("\(users) projects"),
                          isPicked: shown?.id == template.id) {
            picked = template.id
        } badge: {
            if template.isBuiltIn { LibraryBadge("AI Studio") }
        }
    }

    /// A new file of the user's, under a name no other has.
    private func create(_ rules: ProjectRules, named base: String) {
        let taken = Set(saved.map(\.name))
        var name = base
        var number = 2
        while taken.contains(name) { name = "\(base) \(number)"; number += 1 }
        do {
            let file = try ProjectRulesTemplate.save(rules, named: name)
            saved = ProjectRulesTemplate.saved()
            picked = templates.first { $0.file == file }?.id
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    /// A Markdown file's rules, kept as a template of the file's name.
    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText, .plainText]
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a Markdown file with the rules")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            create(ProjectRules(markdown: try String(contentsOf: url, encoding: .utf8)), named: url.deletingPathExtension().lastPathComponent)
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// A rules template's panel: its name and rules, changed and saved into its file (AI Studio's own only read), the
/// projects that use it, and giving it to one.
private struct RulesTemplateInspector: View {
    let template: RulesTemplateChoice
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let saved: [ProjectRulesTemplate]
    let duplicate: (RulesTemplateChoice) -> Void
    /// The files changed: read them again, and pick this file.
    let changed: (URL?) -> Void
    @State private var name: String
    @State private var rules: ProjectRules
    @State private var replacing: Project?
    @State private var deleting = false
    @State private var problem: String?

    init(template: RulesTemplateChoice, projects: ProjectList, workspaces: TaskWorkspaces, saved: [ProjectRulesTemplate],
         duplicate: @escaping (RulesTemplateChoice) -> Void, changed: @escaping (URL?) -> Void) {
        self.template = template
        self.projects = projects
        self.workspaces = workspaces
        self.saved = saved
        self.duplicate = duplicate
        self.changed = changed
        _name = State(initialValue: template.name)
        _rules = State(initialValue: template.rules)
    }

    private var isEdited: Bool { name != template.name || rules != template.rules }

    var body: some View {
        VStack(spacing: 0) {
            LibraryInspectorHead(symbol: "list.bullet.clipboard", title: Text(verbatim: template.name),
                                 detail: template.isBuiltIn ? Text("AI Studio’s own; duplicate it to change it")
                                     : Text(verbatim: (template.file?.path(percentEncoded: false) as NSString?)?.abbreviatingWithTildeInPath ?? ""))
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Form {
                Section {
                    if !template.isBuiltIn {
                        TextField("Name", text: $name)
                    }
                    LabeledContent("Branch") {
                        if template.isBuiltIn {
                            Text(verbatim: rules.branch).font(.code()).textSelection(.enabled)
                        } else {
                            TextField("Branch", text: $rules.branch, prompt: Text("Not set"))
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .font(.code())
                        }
                    }
                    LabeledContent("Commit message") {
                        if template.isBuiltIn {
                            Text(verbatim: rules.commit).font(.code()).textSelection(.enabled)
                        } else {
                            TextField("Commit message", text: $rules.commit, prompt: Text("Not set"))
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .font(.code())
                        }
                    }
                } header: {
                    Text("Rules")
                } footer: {
                    Text("{key} is the tracker’s key, {type} the kind of change, {summary} what the commit does, {slug} the title, {id} the task’s id.")
                }
                Section("The Team’s Rules") {
                    // Read at the size of the page's text, whole: AI Studio's own as text that can be selected, not a
                    // dimmed field.
                    if template.isBuiltIn {
                        readable(rules.notes)
                    } else {
                        TextEditor(text: $rules.notes)
                            .font(.body)
                            .frame(minHeight: 280)
                            .scrollContentBackground(.hidden)
                    }
                }
                if template.isBuiltIn {
                    Section("Rules for Each Agent") {
                        let agents = rules.ruleHandles.sorted().filter { !rules.instructions(for: $0).isEmpty }
                        if agents.isEmpty {
                            Text("None: every agent follows the team’s rules.").foregroundStyle(.secondary)
                        }
                        ForEach(agents, id: \.self) { handle in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: "@" + handle).font(.headline)
                                readable(rules.instructions(for: handle))
                            }
                        }
                    }
                } else {
                    AgentRulesSection(rules: $rules, agents: ProjectRoles.handles(team: [], agentIDs: StudioAgents.own.map(\.id), extra: rules.ruleHandles))
                }
                Section {
                    if template.isBuiltIn {
                        Button("Duplicate to Edit") { duplicate(template) }
                    } else {
                        HStack {
                            Button("Save", action: save).disabled(!isEdited || name.trimmingCharacters(in: .whitespaces).isEmpty)
                            Button("Revert") {
                                name = template.name
                                rules = template.rules
                            }
                            .disabled(!isEdited)
                            Spacer()
                            Menu {
                                Button("Duplicate") { duplicate(template) }
                                if let file = template.file {
                                    Button("Open in Editor") { NSWorkspace.shared.open(file) }
                                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                                }
                                Divider()
                                Button("Move to Trash…", role: .destructive) { deleting = true }
                            } label: {
                                Image(systemName: "ellipsis")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .accessibilityLabel("More")
                        }
                    }
                    if let problem {
                        Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure)
                    }
                }
                usedInSection
            }
            .formStyle(.grouped)
        }
        .confirmationDialog(replacing.map { String(localized: "Replace \($0.name)’s rules with “\(template.name)”?") } ?? "",
                            isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }), presenting: replacing) { project in
            Button("Replace") { apply(to: project) }
        } message: { _ in
            Text("The branch, the commit message and the team’s rules written there give way to the template’s.")
        }
        .confirmationDialog("Move “\(template.name)” to the Trash?", isPresented: $deleting) {
            Button("Move to Trash", role: .destructive, action: trash)
        } message: {
            Text("Projects keep the rules they took from it.")
        }
    }

    /// Rules as text to read and select, at the page's size.
    private func readable(_ text: String) -> some View {
        Text(verbatim: text.isEmpty ? String(localized: "None") : text)
            .font(.body)
            .foregroundStyle(text.isEmpty ? .secondary : .primary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var usedInSection: some View {
        Section {
            let users = projects.projects.compactMap { project in template.use(in: project.rules).map { (project, $0) } }
            if users.isEmpty {
                Text("No project uses it.").foregroundStyle(.secondary)
            }
            ForEach(users, id: \.0.id) { project, use in
                LabeledContent {
                    Text(use == .same ? "As in the template" : "Changed since").foregroundStyle(use == .same ? AnyShapeStyle(.secondary) : AnyShapeStyle(StudioColor.waiting))
                } label: {
                    Label(project.name, systemImage: project.environment.symbol)
                }
            }
            ApplyToProjectMenu(projects: projects.projects, disabled: isEdited || template.rules.isEmpty) { project in
                if RulesTemplateChoice.isHandWritten(project.rules, saved: saved) { replacing = project } else { apply(to: project) }
            }
            .help(isEdited ? "Save the template first" : "The project’s rules become the template’s")
        } header: {
            Text("Used in")
        } footer: {
            Text("A project that changed its rules after taking them is listed as changed. Edit Project → Rules changes one project’s.")
        }
    }

    private func apply(to project: Project) {
        workspaces.workspace(for: project).changeProject { $0.rules = template.rules }
    }

    /// Writes the rules into the file, renamed when the name changed.
    private func save() {
        guard let file = template.file else { return }
        do {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            if trimmed != template.name {
                let renamed = try ProjectRulesTemplate.save(rules, named: trimmed)
                if renamed != file { try FileManager.default.trashItem(at: file, resultingItemURL: nil) }
                changed(renamed)
            } else {
                try rules.markdown.write(to: file, atomically: true, encoding: .utf8)
                changed(file)
            }
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func trash() {
        guard let file = template.file else { return }
        do {
            try FileManager.default.trashItem(at: file, resultingItemURL: nil)
            changed(nil)
        } catch {
            problem = error.localizedDescription
        }
    }
}

// MARK: Templates

/// Team templates for a project — a lead and the agents it calls — and the engine presets that set every built-in
/// agent's model at once.
private struct TemplatesLibrary: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces

    enum Pick: Hashable {
        case team(TeamTemplate)
        case preset(AgentPreset)
    }

    @State private var picked = Pick.team(.trio)
    /// Bumped when a preset is applied: the agents' engines are in user defaults, which views don't watch.
    @State private var version = 0

    var body: some View {
        let _ = version
        RememberedSplit(storageKey: "TemplateInspector", minLeading: 360, minTrailing: 300, panel: .trailing) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 12) {
                        LibraryHeading(title: "Project Teams", detail: "A project’s own agents: a lead that holds every task’s conversation, plans first and calls the others. Applying one replaces the project’s team; Edit Project → Agents changes it after.")
                        AgentList {
                            ForEach(TeamTemplate.allCases) { template in
                                let users = projects.projects.filter { TemplatesLibrary.uses(template, $0) }.count
                                LibraryRow(symbol: "person.3", title: Text(template.title), detail: Text(template.summary),
                                           trailing: users == 0 ? Text("\(template.agents.count) agents") : Text("\(users) projects"),
                                           isPicked: picked == .team(template)) {
                                    picked = .team(template)
                                } badge: {
                                    EmptyView()
                                }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        LibraryHeading(title: "Engine Presets", detail: "Every built-in agent’s model and effort at once: strong where thinking pays, cheap for routine — everywhere or in one project.")
                        AgentList {
                            ForEach(AgentPreset.allCases) { preset in
                                let use = PresetUse(workspaces: workspaces)
                                let users = projects.projects.filter { use.isInUse(preset, in: $0) }.count
                                LibraryRow(symbol: "gauge.with.dots.needle.50percent", title: Text(preset.title), detail: Text(preset.summary),
                                           trailing: use.isInUse(preset, in: nil) ? Text("Everywhere") : users == 0 ? Text("Not used") : Text("\(users) projects"),
                                           isPicked: picked == .preset(preset)) {
                                    picked = .preset(preset)
                                } badge: {
                                    EmptyView()
                                }
                            }
                        }
                    }
                }
                .pageWidth(.reading)
                .padding(20)
            }
        } trailing: {
            Group {
                switch picked {
                case .team(let template):
                    TeamTemplateInspector(template: template, projects: projects, workspaces: workspaces)
                case .preset(let preset):
                    PresetInspector(preset: preset, projects: projects, workspaces: workspaces) { version += 1 }
                }
            }
            .id(picked)
        }
    }

    /// Whether the project's team is the template's: the same handles.
    static func uses(_ template: TeamTemplate, _ project: Project) -> Bool {
        !project.team.isEmpty && Set(project.team.map(\.handle)) == Set(template.agents.map(\.handle))
    }
}

/// A team template's panel: its members, the projects with it, and giving it to one.
private struct TeamTemplateInspector: View {
    let template: TeamTemplate
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    @State private var replacing: Project?

    var body: some View {
        VStack(spacing: 0) {
            LibraryInspectorHead(symbol: "person.3", title: Text(template.title), detail: Text(template.summary))
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Form {
                Section("Members") {
                    ForEach(template.agents) { member in
                        HStack(alignment: .top, spacing: 8) {
                            AgentAvatar(agentID: member.handle, size: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(verbatim: "@\(member.handle)").fontWeight(.semibold)
                                    if member.isCoordinator {
                                        Label("Lead", systemImage: "star.fill").labelStyle(.iconOnly).font(.caption).foregroundStyle(StudioColor.accent)
                                    }
                                }
                                Text(verbatim: member.whenToCall).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                HStack(spacing: 4) {
                                    Text(member.tools.title)
                                    Text(verbatim: "·")
                                    Text(member.tier.title)
                                }
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
                Section {
                    let users = projects.projects.filter { TemplatesLibrary.uses(template, $0) }
                    if users.isEmpty {
                        Text("No project has this team.").foregroundStyle(.secondary)
                    }
                    ForEach(users) { project in
                        Label(project.name, systemImage: project.environment.symbol)
                    }
                    ApplyToProjectMenu(projects: projects.projects) { project in
                        if project.team.isEmpty { apply(to: project) } else { replacing = project }
                    }
                } header: {
                    Text("Used in")
                } footer: {
                    Text("Each member runs on the default model until given its own, on the Agents tab or in Edit Project → Agents.")
                }
            }
            .formStyle(.grouped)
        }
        .confirmationDialog(replacing.map { String(localized: "Replace \($0.name)’s team?") } ?? "",
                            isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }), presenting: replacing) { project in
            Button("Replace") { apply(to: project) }
        } message: { _ in
            Text("Its members and their settings give way to the template’s.")
        }
    }

    private func apply(to project: Project) {
        workspaces.workspace(for: project).changeProject { $0.team = template.agents }
    }
}

/// An engine preset's panel: what each built-in agent gets, where it is in use, and using it everywhere or in one
/// project.
private struct PresetInspector: View {
    let preset: AgentPreset
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    let changed: () -> Void
    @State private var version = 0

    private var use: PresetUse { PresetUse(workspaces: workspaces) }

    var body: some View {
        let _ = version
        let engines = use.engines(preset, in: nil)
        VStack(spacing: 0) {
            LibraryInspectorHead(symbol: "gauge.with.dots.needle.50percent", title: Text(preset.title), detail: Text(preset.summary))
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Form {
                Section {
                    ForEach(AgentProfile.builtIn) { agent in
                        LabeledContent {
                            Text(verbatim: engines[agent.id].map(AgentCard.describe) ?? "—").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        } label: {
                            HStack(spacing: 6) {
                                AgentAvatar(agentID: agent.id, size: 18)
                                Text(verbatim: "@\(agent.id)")
                            }
                        }
                    }
                } header: {
                    Text("Each agent gets")
                } footer: {
                    Text("On the provider each agent runs on now; where AI Studio doesn’t know the provider’s models by strength, only the effort changes.")
                }
                Section {
                    LabeledContent("Everywhere") {
                        if use.isInUse(preset, in: nil) {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark").foregroundStyle(StudioColor.success)
                                Button("Reset") { run(nil, in: nil) }
                                    .buttonStyle(.link)
                                    .help("Every built-in agent runs on the default model from Providers again")
                            }
                        } else {
                            Button("Use Everywhere") { run(preset, in: nil) }
                        }
                    }
                    ForEach(projects.projects.filter { use.isInUse(preset, in: $0) }) { project in
                        LabeledContent {
                            Button("Reset") { run(nil, in: project) }
                                .buttonStyle(.link)
                                .help("The project's agents run on their own engines again")
                        } label: {
                            Label(project.name, systemImage: project.environment.symbol)
                        }
                    }
                    ApplyToProjectMenu(projects: projects.projects) { run(preset, in: $0) }
                } header: {
                    Text("In use")
                } footer: {
                    Text("Everywhere sets each agent’s own engine; in a project, the project’s, over it.")
                }
            }
            .formStyle(.grouped)
        }
    }

    private func run(_ preset: AgentPreset?, in project: Project?) {
        use.apply(preset, in: project)
        version += 1
        changed()
    }
}
