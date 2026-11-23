import AgentKit
import BuiltinTools
import Store
import StudioArt
import SwiftUI

/// The New Project window: first where the code comes from — a folder on this Mac or a git repository —
/// then where the project runs, which agents work on it and which MCP servers they may use.
struct NewProjectSheet: View {
    let projects: ProjectList
    let finish: (Project?) -> Void

    private enum Step { case source, setup }
    private enum SourceKind: Hashable { case folder, repository }

    @State private var step = Step.source
    @State private var sourceKind = SourceKind.folder
    @State private var folderPath = ""
    @State private var repositoryText = ""
    @State private var draft = ProjectDraft()
    @State private var isCreating = false
    @State private var errorMessage: String?

    init(projects: ProjectList, finish: @escaping (Project?) -> Void) {
        self.projects = projects
        self.finish = finish
        #if DEBUG
        // `-StudioShowNewProject setup` opens the second step with a repository filled in, for screenshots.
        if UserDefaults.standard.string(forKey: "StudioShowNewProject") == "setup" {
            _step = State(initialValue: .setup)
            _sourceKind = State(initialValue: .repository)
            _repositoryText = State(initialValue: "ai-da-tech/ai-studio")
        }
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: "New Project",
                subtitle: step == .source ? "Step 1 of 2 · Where the code comes from" : "Step 2 of 2 · Where it runs and who works on it"
            )
            Divider()
            Group {
                switch step {
                case .source: sourceStep
                case .setup: setupStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Divider()
            footer
        }
        .frame(width: 580, height: 640)
        .disabled(isCreating)
    }

    private var sourceStep: some View {
        Form {
            Section {
                Picker("Source", selection: $sourceKind) {
                    Text("Folder on this Mac").tag(SourceKind.folder)
                    Text("Git repository").tag(SourceKind.repository)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                switch sourceKind {
                case .folder:
                    FolderField(title: "Folder", path: $folderPath, projects: projects)
                case .repository:
                    TextField("Repository", text: $repositoryText, prompt: Text(verbatim: "ai-da-tech/ai-studio"))
                    note("GitHub’s owner/repo, or any git URL. Cloning uses your git and its credentials.")
                }
                TextField("Name", text: $draft.name, prompt: Text(verbatim: suggestedName.isEmpty ? "my-app" : suggestedName))
            }
        }
        .formStyle(.grouped)
    }

    private var setupStep: some View {
        Form {
            EnvironmentSection(draft: draft, projects: projects, localMode: sourceKind == .repository ? .clone : .existingFolder, projectName: projectName)
            AgentsSection(draft: draft)
            MCPSection(draft: draft, projectFolder: folderURL)
        }
        .formStyle(.grouped)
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
            if isCreating {
                ProgressView().controlSize(.small)
                Text(sourceKind == .repository && draft.environment == .local ? "Cloning…" : "Creating…")
                    .foregroundStyle(.secondary)
            }
            Button("Cancel", role: .cancel) { finish(nil) }
                .keyboardShortcut(.cancelAction)
            switch step {
            case .source:
                Button("Next") {
                    errorMessage = nil
                    step = .setup
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!sourceIsValid)
            case .setup:
                Button("Back") { step = .source }
                Button("Create Project") { Task { await create() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.agentIDs.isEmpty)
            }
        }
        .padding(16)
    }

    // MARK: Values

    private var folderURL: URL? {
        sourceKind == .folder ? ProjectDraft.folderURL(folderPath) : nil
    }

    private var repository: RepositoryAddress? {
        sourceKind == .repository ? RepositoryAddress(repositoryText) : nil
    }

    private var suggestedName: String {
        switch sourceKind {
        case .folder: folderURL?.lastPathComponent ?? ""
        case .repository: repository?.name ?? ""
        }
    }

    private var projectName: String {
        let typed = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? suggestedName : typed
    }

    private var sourceIsValid: Bool {
        guard !projectName.isEmpty else { return false }
        switch sourceKind {
        case .folder:
            var isFolder: ObjCBool = false
            return folderURL.map { FileManager.default.fileExists(atPath: $0.path, isDirectory: &isFolder) && isFolder.boolValue } ?? false
        case .repository:
            return repository != nil
        }
    }

    // MARK: Creating

    private func create() async {
        errorMessage = nil
        isCreating = true
        defer { isCreating = false }
        let source: ProjectSource
        var localFolder = folderURL
        switch sourceKind {
        case .folder:
            guard let folderURL else { return }
            source = .folder(path: ProjectStore.path(of: folderURL))
        case .repository:
            guard let repository else { return }
            source = .repository(url: repository.url)
            if draft.environment == .local {
                guard let parent = ProjectDraft.folderURL(draft.cloneParent) else { return }
                let destination = parent.appending(path: projectName)
                if FileManager.default.fileExists(atPath: destination.path) {
                    let shown = (ProjectStore.path(of: destination) as NSString).abbreviatingWithTildeInPath
                    errorMessage = String(localized: "\(shown) already exists. Choose another folder or name.")
                    return
                }
                do {
                    try await GitClone.clone(repository.url, into: destination)
                } catch {
                    errorMessage = error.localizedDescription
                    return
                }
                localFolder = destination
            }
        }
        guard let environment = draft.projectEnvironment(localFolder: localFolder, defaultName: projectName) else { return }
        let project = Project(name: projectName, source: source, environment: environment, agentIDs: draft.chosenAgentIDs, mcpServers: draft.mcpServers)
        if let added = projects.add(project) {
            finish(added)
        } else {
            errorMessage = projects.errorMessage
        }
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
        .padding(20)
    }
}
