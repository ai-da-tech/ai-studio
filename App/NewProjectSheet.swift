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
    @State private var name = ""
    @State private var environment = ProjectEnvironment.Kind.local
    @State private var cloneParent = "~/Sources"
    @State private var sshHost = ""
    @State private var sshPath = ""
    @State private var sandboxImage = ""
    @State private var agentIDs: Set<String> = Set(AgentProfile.builtIn.map(\.id))
    @State private var mcpServers: Set<String> = []
    @State private var isCreating = false
    @State private var errorMessage: String?

    private let sshHosts = ProjectSetupCatalog.sshHosts()

    init(projects: ProjectList, finish: @escaping (Project?) -> Void) {
        self.projects = projects
        self.finish = finish
        #if DEBUG
        // `-StudioShowNewProject setup` opens the second step with a repository filled in, for screenshots.
        if UserDefaults.standard.string(forKey: "StudioShowNewProject") == "setup" {
            _step = State(initialValue: .setup)
            _sourceKind = State(initialValue: .repository)
            _repositoryText = State(initialValue: "ai-da-tech/ai-studio")
            _sshHost = State(initialValue: ProjectSetupCatalog.sshHosts().first ?? "")
        }
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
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
        .frame(width: 560, height: 600)
        .disabled(isCreating)
    }

    // MARK: Steps

    private var header: some View {
        HStack(spacing: 12) {
            HaloMark().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text("New Project")
                    .font(.title3.weight(.semibold))
                Text(step == .source ? "Step 1 of 2 · Where the code comes from" : "Step 2 of 2 · Where it runs and who works on it")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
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
                    HStack {
                        TextField("Folder", text: $folderPath, prompt: Text(verbatim: "~/Sources/my-app"))
                        Button("Choose…") {
                            if let folder = projects.chooseFolder(prompt: String(localized: "Choose")) {
                                folderPath = (ProjectStore.path(of: folder) as NSString).abbreviatingWithTildeInPath
                            }
                        }
                    }
                case .repository:
                    TextField("Repository", text: $repositoryText, prompt: Text(verbatim: "ai-da-tech/ai-studio"))
                    Text("GitHub’s owner/repo, or any git URL. Cloning uses your git and its credentials.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                TextField("Name", text: $name, prompt: Text(verbatim: suggestedName.isEmpty ? "my-app" : suggestedName))
            }
        }
        .formStyle(.grouped)
    }

    private var setupStep: some View {
        Form {
            Section("Where it runs") {
                Picker("Environment", selection: $environment) {
                    Text("This Mac").tag(ProjectEnvironment.Kind.local)
                    Text("SSH").tag(ProjectEnvironment.Kind.ssh)
                    Text("Sandbox").tag(ProjectEnvironment.Kind.sandbox)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                environmentDetails
            }
            Section {
                ForEach(AgentProfile.builtIn) { agent in
                    Toggle(isOn: membership(agent.id, in: $agentIDs)) {
                        Text(verbatim: "@\(agent.id)").font(.body.monospaced())
                        Text(agentSummary(agent.id))
                    }
                }
            } header: {
                Text("Agents")
            }
            Section {
                let servers = ProjectSetupCatalog.mcpServers(projectFolder: folderURL)
                if servers.isEmpty {
                    Text("No MCP servers found in Claude Desktop’s config or the project’s .mcp.json.")
                        .foregroundStyle(.secondary)
                }
                ForEach(servers) { server in
                    Toggle(isOn: membership(server.name, in: $mcpServers)) {
                        Text(verbatim: server.name)
                        Text(server.origin == .claudeDesktop ? "From Claude Desktop" : "From the project’s .mcp.json")
                    }
                }
            } header: {
                Text("MCP servers")
            } footer: {
                Text("Agents use the chosen servers once MCP support arrives (stage 2).")
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var environmentDetails: some View {
        switch environment {
        case .local:
            if sourceKind == .repository {
                HStack {
                    TextField("Clone into", text: $cloneParent)
                    Button("Choose…") {
                        if let folder = projects.chooseFolder(prompt: String(localized: "Choose")) {
                            cloneParent = (ProjectStore.path(of: folder) as NSString).abbreviatingWithTildeInPath
                        }
                    }
                }
                note("Cloned to \(cloneDestinationDisplay). Agents work there, and every write and command asks first.")
            } else {
                note("Agents work in the folder itself, and every write and command asks first.")
            }
        case .ssh:
            if sshHosts.isEmpty {
                TextField("Host", text: $sshHost, prompt: Text(verbatim: "build-mac"))
            } else {
                Picker("Host", selection: $sshHost) {
                    ForEach(sshHosts, id: \.self) { Text(verbatim: $0).tag($0) }
                }
            }
            TextField("Folder on the host", text: $sshPath, prompt: Text(verbatim: "~/src/\(projectName)"))
            note("Files and commands go over SSH with your keys. Works from stage 3.5.")
        case .sandbox:
            TextField("Image", text: $sandboxImage, prompt: Text("Detected from the project"))
            if !Self.dockerInstalled {
                Label("Docker isn’t installed on this Mac.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(StudioColor.waiting)
            }
            note("A Docker container with a private clone: agents may run anything inside, and changes reach the Mac only when you take them. Works from stage 3.5.")
        }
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
                Text(sourceKind == .repository && environment == .local ? "Cloning…" : "Creating…")
                    .foregroundStyle(.secondary)
            }
            Button("Cancel", role: .cancel) { finish(nil) }
                .keyboardShortcut(.cancelAction)
            switch step {
            case .source:
                Button("Next") {
                    errorMessage = nil
                    if sshHost.isEmpty { sshHost = sshHosts.first ?? "" }
                    step = .setup
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!sourceIsValid)
            case .setup:
                Button("Back") { step = .source }
                Button("Create Project") { Task { await create() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!setupIsValid)
            }
        }
        .padding(16)
    }

    // MARK: Values

    private var folderURL: URL? {
        guard sourceKind == .folder, !folderPath.isEmpty else { return nil }
        return URL(filePath: (folderPath as NSString).expandingTildeInPath, directoryHint: .isDirectory)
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
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? suggestedName : typed
    }

    private var cloneDestination: URL {
        URL(filePath: (cloneParent as NSString).expandingTildeInPath, directoryHint: .isDirectory).appending(path: projectName)
    }

    private var cloneDestinationDisplay: String {
        (ProjectStore.path(of: cloneDestination) as NSString).abbreviatingWithTildeInPath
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

    private var setupIsValid: Bool {
        guard !agentIDs.isEmpty else { return false }
        switch environment {
        case .local: return sourceKind == .folder || !cloneParent.isEmpty
        case .ssh: return !sshHost.trimmingCharacters(in: .whitespaces).isEmpty
        case .sandbox: return true
        }
    }

    private static var dockerInstalled: Bool {
        ["/opt/homebrew/bin/docker", "/usr/local/bin/docker", "/Applications/Docker.app"].contains { FileManager.default.fileExists(atPath: $0) }
    }

    private func agentSummary(_ id: String) -> LocalizedStringKey {
        switch id {
        case "default": "Answers questions and handles small jobs"
        case "lead": "Turns a goal into tasks and hands them out"
        case "dev": "Writes code and runs the tests"
        case "review": "Reviews diffs; cheap, no tools"
        default: ""
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func membership(_ id: String, in set: Binding<Set<String>>) -> Binding<Bool> {
        Binding(
            get: { set.wrappedValue.contains(id) },
            set: { isOn in
                if isOn { set.wrappedValue.insert(id) } else { set.wrappedValue.remove(id) }
            }
        )
    }

    // MARK: Creating

    private func create() async {
        errorMessage = nil
        isCreating = true
        defer { isCreating = false }
        let source: ProjectSource
        switch sourceKind {
        case .folder:
            guard let folderURL else { return }
            source = .folder(path: ProjectStore.path(of: folderURL))
        case .repository:
            guard let repository else { return }
            source = .repository(url: repository.url)
        }
        let projectEnvironment: ProjectEnvironment
        switch (environment, source) {
        case (.local, .folder(let path)):
            projectEnvironment = .local(path: path)
        case (.local, .repository(let url)):
            let destination = cloneDestination
            if FileManager.default.fileExists(atPath: destination.path) {
                errorMessage = String(localized: "\(cloneDestinationDisplay) already exists. Choose another folder or name.")
                return
            }
            do {
                try await GitClone.clone(url, into: destination)
            } catch {
                errorMessage = error.localizedDescription
                return
            }
            projectEnvironment = .local(path: ProjectStore.path(of: destination))
        case (.ssh, _):
            let path = sshPath.trimmingCharacters(in: .whitespaces)
            projectEnvironment = .ssh(host: sshHost.trimmingCharacters(in: .whitespaces), path: path.isEmpty ? "~/src/\(projectName)" : path)
        case (.sandbox, _):
            projectEnvironment = .sandbox(image: sandboxImage.trimmingCharacters(in: .whitespaces))
        }
        let project = Project(
            name: projectName,
            source: source,
            environment: projectEnvironment,
            agentIDs: AgentProfile.builtIn.map(\.id).filter(agentIDs.contains),
            mcpServers: mcpServers.sorted()
        )
        if let added = projects.add(project) {
            finish(added)
        } else {
            errorMessage = projects.errorMessage
        }
    }
}
