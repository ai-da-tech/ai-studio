import Store
import StudioArt
import SwiftUI

/// The Edit Project window: the project's name, where it runs, its agents and MCP servers.
/// Where its code came from stays as it was added.
struct ProjectSettingsSheet: View {
    let project: Project
    let projects: ProjectList
    let finish: () -> Void
    @State private var draft: ProjectDraft

    init(project: Project, projects: ProjectList, finish: @escaping () -> Void) {
        self.project = project
        self.projects = projects
        self.finish = finish
        _draft = State(initialValue: ProjectDraft(project))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Edit Project", subtitle: "Where it runs, who works on it and which MCP servers they use")
            Divider()
            Form {
                Section {
                    TextField("Name", text: $draft.name)
                    LabeledContent("Source") {
                        Text(verbatim: project.source.summary)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                EnvironmentSection(draft: draft, projects: projects, localMode: .editFolder, projectName: project.name)
                AgentsSection(draft: draft)
                MCPSection(draft: draft, projectFolder: projects.localFolder(of: project))
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let errorMessage = projects.errorMessage {
                    Text(verbatim: errorMessage)
                        .font(.caption)
                        .foregroundStyle(StudioColor.failure)
                }
                Spacer()
                Button("Cancel", role: .cancel, action: finish)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    if save() { finish() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding(16)
        }
        .frame(width: 580, height: 640)
    }

    private var localFolder: URL? {
        ProjectDraft.folderURL(draft.localPath)
    }

    private var canSave: Bool {
        guard !draft.name.trimmingCharacters(in: .whitespaces).isEmpty, !draft.agentIDs.isEmpty else { return false }
        if draft.environment == .local {
            var isFolder: ObjCBool = false
            return localFolder.map { FileManager.default.fileExists(atPath: $0.path, isDirectory: &isFolder) && isFolder.boolValue } ?? false
        }
        return draft.projectEnvironment(localFolder: nil, defaultName: project.name) != nil
    }

    private func save() -> Bool {
        guard let environment = draft.projectEnvironment(localFolder: localFolder, defaultName: project.name) else { return false }
        var edited = project
        edited.name = draft.name
        edited.environment = environment
        edited.agentIDs = draft.chosenAgentIDs
        edited.mcpServers = draft.mcpServers
        return projects.update(edited)
    }
}
