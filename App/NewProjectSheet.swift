import AgentKit
import Store
import StudioArt
import SwiftUI

/// The New Project window: first its repositories — folders on this Mac and git repositories — then where the
/// project runs and which agents work on it, then its integrations: where tasks come from (GitHub, GitLab, Jira,
/// Linear — those the repositories are on found and offered) and which MCP servers the agents may use.
struct NewProjectSheet: View {
    let projects: ProjectList
    let finish: (Project?) -> Void

    private enum Step { case repositories, setup, integrations }

    @State private var step = Step.repositories
    @State private var draft = ProjectDraft()
    @State private var progress: String?
    @State private var droppingFolders = false
    @State private var errorMessage: String?

    init(projects: ProjectList, finish: @escaping (Project?) -> Void) {
        self.projects = projects
        self.finish = finish
        #if DEBUG
        // `-StudioShowNewProject setup` opens the second step with two repositories, for screenshots.
        let shown = UserDefaults.standard.string(forKey: "StudioShowNewProject")
        // `integrations` opens the third step.
        if shown == "setup" || shown == "integrations" {
            let draft = ProjectDraft()
            draft.repositories = [
                ProjectRepository(name: "ai-studio", source: .repository(url: "https://github.com/ai-da-tech/ai-studio"), path: ""),
                ProjectRepository(name: "ai-editor", source: .repository(url: "https://github.com/ai-da-tech/ai-editor"), path: ""),
            ]
            // With `-StudioDemoSSH user@host`, the SSH environment with that host.
            if let host = UserDefaults.standard.string(forKey: "StudioDemoSSH") {
                draft.environment = .ssh
                let parts = host.split(separator: "@", maxSplits: 1).map(String.init)
                draft.sshHost = parts.last ?? host
                if parts.count == 2 { draft.sshUser = parts[0] }
            }
            _draft = State(initialValue: draft)
            _step = State(initialValue: shown == "integrations" ? .integrations : .setup)
        }
        #endif
    }

    /// Folders dropped on the first step join as Add Folder… adds them: a folder of several repositories adds each.
    private func addDropped(_ urls: [URL]) -> Bool {
        let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        for folder in folders {
            for repository in ProjectStore.repositories(in: folder)
            where !draft.repositories.contains(where: { $0.source == repository.source }) {
                draft.repositories.append(repository)
            }
        }
        return !folders.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: "New Project",
                subtitle: subtitle
            )
            Divider()
            Group {
                switch step {
                case .repositories:
                    Form {
                        RepositoriesSection(draft: draft, projects: projects)
                        Section {
                            TextField("Name", text: $draft.name, prompt: Text(verbatim: suggestedName.isEmpty ? "my-app" : suggestedName))
                        } footer: {
                            Text("Named after the main repository unless you name it.")
                        }
                        // The step's room below, while there's nothing yet, as a place to drop folders.
                        if draft.repositories.isEmpty {
                            FolderDropZone(isTargeted: droppingFolders)
                        }
                    }
                    .dropDestination(for: URL.self) { urls, _ in
                        addDropped(urls)
                    } isTargeted: { droppingFolders = $0 }
                case .setup:
                    Form {
                        EnvironmentSection(draft: draft, projects: projects)
                        #if !EDITOR_ONLY
                        AgentsSection(draft: draft)
                        ProjectRulesSection(draft: draft, isCompact: true)
                        #endif
                    }
                case .integrations:
                    #if !EDITOR_ONLY
                    Form {
                        FoundIntegrationsSection(draft: draft)
                        TaskSourcesSection(draft: draft)
                        MCPSection(draft: draft, projectFolders: mainFolder.map { [$0] } ?? [])
                    }
                    #endif
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Divider()
            footer
        }
        .frame(minWidth: 780, idealWidth: 820, minHeight: 700, idealHeight: 760)
        .disabled(progress != nil)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let errorMessage {
                Text(verbatim: errorMessage)
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            Spacer()
            if let progress {
                ProgressView().controlSize(.small)
                Text(verbatim: progress).foregroundStyle(.secondary)
            }
            Button("Cancel", role: .cancel) { finish(nil) }
                .buttonStyle(.glass)
                .keyboardShortcut(.cancelAction)
            switch step {
            case .repositories:
                Button("Next") {
                    errorMessage = nil
                    step = .setup
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(draft.repositories.isEmpty || projectName.isEmpty)
            case .setup:
                Button("Back") { step = .repositories }
                #if EDITOR_ONLY
                // The editor's projects have no agents or integrations: they're made here.
                Button("Create Project") { Task { await create() } }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.projectEnvironment == nil)
                #else
                Button("Next") { step = .integrations }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.agentIDs.isEmpty || draft.projectEnvironment == nil)
                #endif
            case .integrations:
                Button("Back") { step = .setup }
                Button("Create Project") { Task { await create() } }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.agentIDs.isEmpty || draft.projectEnvironment == nil)
            }
        }
        .padding(16)
    }

    private var subtitle: LocalizedStringKey {
        #if EDITOR_ONLY
        switch step {
        case .repositories: "Step 1 of 2 · Its repositories"
        case .setup, .integrations: "Step 2 of 2 · Where it runs"
        }
        #else
        switch step {
        case .repositories: "Step 1 of 3 · Its repositories"
        case .setup: "Step 2 of 3 · Where it runs and who works on it"
        case .integrations: "Step 3 of 3 · Where tasks come from and the tools agents use"
        }
        #endif
    }

    private var suggestedName: String {
        draft.repositories.first?.name ?? ""
    }

    private var projectName: String {
        let typed = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? suggestedName : typed
    }

    /// The main repository's folder on this Mac, where its own MCP configs may be.
    private var mainFolder: URL? {
        if case .folder(let path)? = draft.repositories.first?.source { URL(filePath: path) } else { nil }
    }

    private func create() async {
        errorMessage = nil
        guard let environment = draft.projectEnvironment else { return }
        progress = String(localized: "Creating…")
        defer { progress = nil }
        do {
            try draft.saveSSHPassword()
            let repositories = try await draft.checkedOutRepositories { progress = $0 }
            var project = Project(name: projectName, repositories: repositories, environment: environment, agentIDs: draft.chosenAgentIDs, mcpServers: draft.mcpServers)
            project.taskSources = draft.taskSources
            project.rules = draft.rules
            if let added = projects.add(project) {
                finish(added)
            } else {
                errorMessage = projects.errorMessage
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Room to drop a project's folders in, on New Project's first step while it has none.
private struct FolderDropZone: View {
    let isTargeted: Bool

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(isTargeted ? StudioColor.accent : .secondary)
            Text("Drop project folders here")
                .font(.headline)
            Text("A folder of several repositories adds each of them.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 220)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                .foregroundStyle(isTargeted ? StudioColor.accent : Color.secondary.opacity(0.5))
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
    }
}

/// The halo, a title and what the window is for.
struct SheetHeader: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        HStack(spacing: 12) {
            HaloMark().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.title3.weight(.semibold))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        // From the left, as other sheets' titles: in a sheet's VStack it would sit in the middle.
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }
}
