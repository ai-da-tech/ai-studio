import Store
import StudioArt
import SwiftUI

/// The Edit Project window: the project's name and repositories, where it runs, its agents and MCP servers.
struct ProjectSettingsSheet: View {
    let project: Project
    let projects: ProjectList
    let finish: () -> Void
    @State private var draft: ProjectDraft
    @State private var progress: String?
    @State private var errorMessage: String?

    init(project: Project, projects: ProjectList, finish: @escaping () -> Void) {
        self.project = project
        self.projects = projects
        self.finish = finish
        _draft = State(initialValue: ProjectDraft(project))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Edit Project", subtitle: "Its repositories, where it runs, who works on it, which MCP servers they use and where tasks come from")
            Divider()
            ScrollViewReader { proxy in
                Form {
                    Section {
                        TextField("Name", text: $draft.name)
                    }
                    RepositoriesSection(draft: draft, projects: projects)
                    EnvironmentSection(draft: draft, projects: projects)
                    AgentsSection(draft: draft)
                    MCPSection(draft: draft, projectFolder: project.localFolders.first)
                    TaskSourcesSection(draft: draft)
                        .id("sources")
                }
                .formStyle(.grouped)
                #if DEBUG
                // `-StudioEditSources YES` scrolls to the task sources, for screenshots.
                .task {
                    guard UserDefaults.standard.bool(forKey: "StudioEditSources") else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    proxy.scrollTo("sources", anchor: .top)
                }
                #endif
            }
            Divider()
            HStack {
                if let message = errorMessage ?? projects.errorMessage {
                    Text(verbatim: message)
                        .font(.caption)
                        .foregroundStyle(StudioColor.failure)
                        .lineLimit(3)
                }
                Spacer()
                if let progress {
                    ProgressView().controlSize(.small)
                    Text(verbatim: progress).foregroundStyle(.secondary)
                }
                Button("Cancel", role: .cancel, action: finish)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(16)
        }
        .frame(width: 600, height: 700)
        .disabled(progress != nil)
    }

    private var canSave: Bool {
        !draft.name.trimmingCharacters(in: .whitespaces).isEmpty && !draft.repositories.isEmpty
            && !draft.agentIDs.isEmpty && draft.projectEnvironment != nil
    }

    private func save() async {
        guard let environment = draft.projectEnvironment else { return }
        errorMessage = nil
        progress = String(localized: "Saving…")
        defer { progress = nil }
        do {
            var edited = project
            edited.name = draft.name
            try draft.saveSSHPassword()
            edited.repositories = try await draft.checkedOutRepositories { progress = $0 }
            edited.environment = environment
            edited.agentIDs = draft.chosenAgentIDs
            edited.mcpServers = draft.mcpServers
            edited.taskSources = draft.taskSources
            if projects.update(edited) { finish() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
