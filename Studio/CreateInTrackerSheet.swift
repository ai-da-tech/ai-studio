import Store
import StudioArt
import SwiftUI
import TaskSources

/// Sending a task written here to a tracker: which of the project's sources, and for Jira the project, the issue type
/// and the person it goes to — all seen before anything is created. The task then follows the new item.
struct CreateInTrackerSheet: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    let finish: () -> Void

    @State private var sourceID: TaskSourceConfig.ID?
    @State private var choices: JiraChoices?
    @State private var projects: [TrackerProject] = []
    @State private var projectQuery = ""
    @State private var project: String?
    @State private var types: [TrackerIssueType] = []
    @State private var type: TrackerIssueType?
    @State private var people: [TrackerPerson] = []
    @State private var personQuery = ""
    @State private var assignee: TrackerPerson?
    @State private var loading = false
    @State private var creating = false
    @State private var errorMessage: String?

    private var source: TaskSourceConfig? { workspace.creatingSources.first { $0.id == sourceID } }
    private var isJira: Bool { if case .jira = source?.kind { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Create in Tracker", subtitle: "An item for “\(task.title)” in the tracker; the task follows it from then on — its status, comments and who it is given to")
            Divider()
            Form {
                Section {
                    Picker("Source", selection: $sourceID) {
                        ForEach(workspace.creatingSources) { source in
                            Text(verbatim: source.place).tag(Optional(source.id))
                        }
                    }
                }
                if isJira {
                    Section("Jira") {
                        Picker("Jira project", selection: $project) {
                            if let project, !projects.contains(where: { $0.id == project }) {
                                Text(verbatim: project).tag(Optional(project))
                            }
                            ForEach(projects) { project in
                                Text(verbatim: "\(project.name) · \(project.id)").tag(Optional(project.id))
                            }
                        }
                        TextField("Find a project", text: $projectQuery, prompt: Text("Name or key"))
                        Picker("Type", selection: $type) {
                            if types.isEmpty { Text("Task").tag(TrackerIssueType?.none) }
                            ForEach(types) { type in
                                Text(verbatim: type.name).tag(Optional(type))
                            }
                        }
                        .disabled(project == nil)
                    }
                    .task(id: projectQuery) { await findProjects() }
                    .task(id: project) { await loadProject() }
                    Section("Assignee") {
                        Picker("Give to", selection: $assignee) {
                            Text("Nobody").tag(TrackerPerson?.none)
                            if let assignee, !people.contains(assignee) {
                                Text(verbatim: assignee.name).tag(Optional(assignee))
                            }
                            ForEach(people) { person in
                                Text(verbatim: person.email.map { "\(person.name) · \($0)" } ?? person.name).tag(Optional(person))
                            }
                        }
                        .disabled(project == nil)
                        TextField("Find a person", text: $personQuery, prompt: Text("Name or email"))
                            .disabled(project == nil)
                    }
                    .task(id: personQuery) { await findPeople() }
                }
                Section("What goes there") {
                    LabeledContent("Title") { Text(verbatim: task.title).lineLimit(2) }
                    if !task.details.isEmpty {
                        // Lines from the left, under the label: beside it, several lines read right-aligned.
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Description")
                            Text(verbatim: task.details).lineLimit(4).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let errorMessage {
                    Text(verbatim: errorMessage)
                        .font(.caption)
                        .foregroundStyle(StudioColor.failure)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
                Spacer()
                if creating || loading { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { finish() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Create") { Task { await create() } }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(source == nil || creating || (isJira && project == nil))
            }
            .padding(16)
        }
        .frame(width: 560, height: isJira ? 600 : 400)
        .disabled(creating)
        .onAppear {
            if sourceID == nil { sourceID = workspace.creatingSources.first?.id }
            #if DEBUG
            // `-StudioCreateInTracker jira` picks the Jira source, for screenshots.
            if UserDefaults.standard.string(forKey: "StudioCreateInTracker") == "jira" {
                sourceID = workspace.creatingSources.first { if case .jira = $0.kind { true } else { false } }?.id ?? sourceID
            }
            #endif
        }
        .onChange(of: sourceID, initial: true) { prepare() }
    }

    /// A Jira source's choices, its JQL's project picked first; other trackers need none.
    private func prepare() {
        choices = nil
        projects = []
        types = []
        type = nil
        people = []
        assignee = nil
        errorMessage = nil
        guard let source, isJira else { return }
        project = source.jiraProject
        do {
            choices = try JiraChoices.for(source, vault: workspace.vault, mcpServers: workspace.project.mcpServers)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func findProjects() async {
        guard let choices else { return }
        if !projectQuery.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
        guard !Task.isCancelled else { return }
        do {
            projects = try await choices.projects(matching: projectQuery)
            if project == nil { project = projects.first?.id }
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    /// The project's issue types — a Task picked first — and the first people it can go to.
    private func loadProject() async {
        guard let choices, let project else { return }
        loading = true
        defer { loading = false }
        do {
            types = try await choices.issueTypes(in: project)
            type = types.first  // the plain type comes first
            people = try await choices.assignees(in: project, matching: personQuery)
            if let assignee, !people.contains(assignee) { self.assignee = nil }
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func findPeople() async {
        guard let choices, let project else { return }
        if !personQuery.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
        guard !Task.isCancelled else { return }
        do {
            people = try await choices.assignees(in: project, matching: personQuery)
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func create() async {
        guard let source else { return }
        creating = true
        errorMessage = nil
        defer { creating = false }
        do {
            let chosen = isJira ? CreateChoices(project: project, type: type, assignee: assignee) : CreateChoices()
            try await workspace.createInTracker(task, source: source, choices: chosen)
            finish()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
