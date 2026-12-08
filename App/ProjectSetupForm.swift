import AgentKit
import BuiltinTools
import Environments
import Observation
import Secrets
import Store
import StudioArt
import SwiftUI

/// A project's settings while the New Project or Edit Project window has them: its repositories, where it
/// runs, who works on it and which MCP servers they may use.
@MainActor
@Observable
final class ProjectDraft {
    var name = ""
    var repositories: [ProjectRepository] = []
    var environment = ProjectEnvironment.Kind.local
    /// Where repositories from git URLs are cloned on this Mac, each into a folder named after it.
    var cloneParent = "~/Sources"
    var sshHost = ""
    var sshUser = ""
    var sshPort = ""
    var sshMethod = SSHLogin.Method.password
    var sshKeyFile = "~/.ssh/id_ed25519"
    /// Typed here, saved to the keychain with the project; empty keeps the saved one.
    var sshPassword = ""
    /// Where repositories go on the SSH host, each into a folder named after it, unless given its own path.
    var sshBase = "~/src"
    var sandboxKit = ""
    /// An Apple container's image; empty for AI Studio's own.
    var containerImage = ""
    var agentIDs: Set<String> = Set(AgentProfile.builtIn.map(\.id))
    var mcpServers: [MCPServerConfig] = []
    var taskSources: [TaskSourceConfig] = []
    /// The project's own agents; empty keeps the built-in ones above.
    var team: [ProjectAgent] = []
    var hooks: [ToolHook] = []

    init() {}

    init(_ project: Project) {
        name = project.name
        repositories = project.repositories
        environment = project.environment.kind
        switch project.environment {
        case .local: break
        case .ssh(let host, let login):
            sshHost = host
            sshUser = login?.user ?? ""
            sshPort = login?.port.map(String.init) ?? ""
            sshMethod = login?.method ?? .agent
            if let file = login?.keyFile { sshKeyFile = file }
        case .sandbox(let kit): sandboxKit = kit
        case .container(let image): containerImage = image
        }
        agentIDs = Set(project.agentIDs.map(ExternalAgents.current))
        mcpServers = project.mcpServers
        taskSources = project.taskSources
        team = project.team
        hooks = project.hooks
    }

    /// The environment as chosen; nil while SSH has no host.
    var projectEnvironment: ProjectEnvironment? {
        switch environment {
        case .local: return .local
        case .ssh:
            let host = sshHost.trimmingCharacters(in: .whitespaces)
            return host.isEmpty ? nil : .ssh(host: host, login: sshLogin)
        case .sandbox: return .sandbox(kit: sandboxKit.trimmingCharacters(in: .whitespaces))
        case .container: return .container(image: containerImage.trimmingCharacters(in: .whitespaces))
        }
    }

    var sshLogin: SSHLogin {
        let user = sshUser.trimmingCharacters(in: .whitespaces)
        let file = sshKeyFile.trimmingCharacters(in: .whitespaces)
        return SSHLogin(
            user: user.isEmpty ? nil : user,
            port: Int(sshPort.trimmingCharacters(in: .whitespaces)),
            method: sshMethod,
            keyFile: sshMethod == .key && !file.isEmpty ? file : nil
        )
    }

    /// The SSH host as typed, with the typed password or else the saved one.
    var sshTarget: SSHHost {
        let host = sshHost.trimmingCharacters(in: .whitespaces)
        if sshMethod == .password, !sshPassword.isEmpty {
            return SSHHost(host: host, login: sshLogin, password: sshPassword)
        }
        return SSHHost(host: host, login: sshLogin, vault: KeychainVault())
    }

    /// Keeps a typed SSH password in the keychain, under the connection it is for.
    func saveSSHPassword() throws {
        guard environment == .ssh, sshMethod == .password, !sshPassword.isEmpty else { return }
        try KeychainVault().save(sshPassword, as: sshLogin.passwordAccount(host: sshHost.trimmingCharacters(in: .whitespaces)))
    }

    /// The repositories with their working copies in place for the chosen environment: on this Mac, git ones
    /// without a folder yet are cloned into `cloneParent`; on an SSH host they get a path under `sshBase`.
    /// Sandbox repositories keep theirs, and the sandbox clones what it needs when created.
    func checkedOutRepositories(progress: (String) -> Void) async throws -> [ProjectRepository] {
        var result: [ProjectRepository] = []
        for var repository in repositories {
            switch (environment, repository.source) {
            case (.local, .folder(let path)):
                repository.path = path
            case (.local, .repository(let url)) where repository.path.isEmpty || !FileManager.default.fileExists(atPath: repository.path):
                guard let parent = Self.folderURL(cloneParent) else { throw DraftError.noCloneFolder }
                let destination = parent.appending(path: repository.name)
                if FileManager.default.fileExists(atPath: destination.path) {
                    throw DraftError.exists((ProjectStore.path(of: destination) as NSString).abbreviatingWithTildeInPath)
                }
                progress(String(localized: "Cloning \(repository.name)…"))
                try await GitClone.clone(url, into: destination)
                repository.path = ProjectStore.path(of: destination)
            case (.ssh, _) where repository.path.isEmpty || repository.path.hasPrefix("/Users/"):
                let base = sshBase.trimmingCharacters(in: .whitespaces)
                repository.path = ((base.isEmpty ? "~/src" : base) as NSString).appendingPathComponent(repository.name)
                // The copy on the host: cloned there, or pushed from the folder on this Mac.
                let host = sshTarget
                progress(String(localized: "Putting \(repository.name) on \(host.host)…"))
                try await RemoteCheckout.prepare(repository, at: repository.path, on: host) { _ in }
            default:
                break
            }
            result.append(repository)
        }
        return result
    }

    enum DraftError: LocalizedError {
        case noCloneFolder
        case exists(String)

        var errorDescription: String? {
            switch self {
            case .noCloneFolder: String(localized: "Choose where to clone the repositories.")
            case .exists(let path): String(localized: "\(path) already exists. Choose another folder or rename the repository.")
            }
        }
    }

    var hasGitRepositories: Bool {
        repositories.contains { if case .repository = $0.source { true } else { false } }
    }

    var chosenAgentIDs: [String] {
        if !team.isEmpty { return team.map(\.handle) }
        return (AgentProfile.builtIn + ExternalAgents.shared.profiles).map(\.id).filter(agentIDs.contains)
    }

    static func folderURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : URL(filePath: (trimmed as NSString).expandingTildeInPath, directoryHint: .isDirectory)
    }
}

/// The project's repositories: folders on this Mac and git repositories, the first one being the main one.
struct RepositoriesSection: View {
    @Bindable var draft: ProjectDraft
    let projects: ProjectList
    @State private var addingGit = false
    @State private var gitAddress = ""

    var body: some View {
        Section {
            if draft.repositories.isEmpty {
                Text("Add a folder on this Mac or a git repository.")
                    .foregroundStyle(.secondary)
            }
            ForEach($draft.repositories) { $repository in
                HStack(spacing: 10) {
                    Image(systemName: repository.source.symbol)
                        .foregroundStyle(StudioColor.accent)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("Name", text: $repository.name)
                            .labelsHidden()
                            .textFieldStyle(.plain)
                        Text(verbatim: repository.source.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if repository.id == draft.repositories.first?.id, draft.repositories.count > 1 {
                        Text("Main")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    Button {
                        draft.repositories.removeAll { $0.id == repository.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(repository.name)")
                }
            }
            .onMove { draft.repositories.move(fromOffsets: $0, toOffset: $1) }
            HStack {
                Button {
                    if let folder = projects.chooseFolder(prompt: String(localized: "Add")) {
                        // A folder of several repositories adds each of them.
                        for repository in ProjectStore.repositories(in: folder)
                        where !draft.repositories.contains(where: { $0.source == repository.source }) {
                            draft.repositories.append(repository)
                        }
                    }
                } label: {
                    Label("Add Folder…", systemImage: "folder.badge.plus")
                }
                Button {
                    gitAddress = ""
                    addingGit = true
                } label: {
                    Label("Add Git Repository…", systemImage: "plus")
                }
                .popover(isPresented: $addingGit, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Git repository").font(.headline)
                        TextField("Repository", text: $gitAddress, prompt: Text(verbatim: "ai-da-tech/ai-studio"))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 320)
                            .onSubmit(addGit)
                        note("GitHub’s owner/repo, or any git URL. Cloning uses your git and its credentials.")
                        HStack {
                            Spacer()
                            Button("Add", action: addGit)
                                .keyboardShortcut(.defaultAction)
                                .disabled(RepositoryAddress(gitAddress) == nil)
                        }
                    }
                    .padding(14)
                }
            }
        } header: {
            Text("Repositories")
        } footer: {
            Text("Agents work across all of them. Drag to reorder; the first is the main one.")
        }
    }

    private func addGit() {
        guard let address = RepositoryAddress(gitAddress) else { return }
        addingGit = false
        guard !draft.repositories.contains(where: { $0.source == .repository(url: address.url) }) else { return }
        draft.repositories.append(ProjectRepository(name: address.name, source: .repository(url: address.url), path: ""))
    }
}

/// Where the project runs: this Mac, an SSH host or a Docker sandbox, with what each needs.
struct EnvironmentSection: View {
    @Bindable var draft: ProjectDraft
    let projects: ProjectList

    private let sshHosts = ProjectSetupCatalog.sshHosts()
    @State private var hostCheck: Result<String, any Error>?
    @State private var checkingHost = false

    var body: some View {
        Section("Where it runs") {
            Picker("Environment", selection: $draft.environment) {
                Text("This Mac").tag(ProjectEnvironment.Kind.local)
                Text("SSH").tag(ProjectEnvironment.Kind.ssh)
                Text("Docker Sandbox").tag(ProjectEnvironment.Kind.sandbox)
                Text("Apple Container").tag(ProjectEnvironment.Kind.container)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch draft.environment {
            case .local: local
            case .ssh: ssh
            case .sandbox: sandbox
            case .container: container
            }
        }
    }

    @ViewBuilder private var local: some View {
        if draft.repositories.contains(where: { if case .repository = $0.source { $0.path.isEmpty } else { false } }) {
            FolderField(title: "Clone into", path: $draft.cloneParent, projects: projects)
            note("Git repositories are cloned there, each into a folder named after it. Agents work in the folders, and every write and command asks first.")
        } else {
            note("Agents work in the folders themselves, and every write and command asks first.")
        }
    }

    @ViewBuilder private var ssh: some View {
        LabeledContent("Host") {
            HStack(spacing: 6) {
                TextField("Host", text: $draft.sshHost, prompt: Text(verbatim: "host.local"))
                    .labelsHidden()
                if !sshHosts.isEmpty {
                    Menu {
                        ForEach(sshHosts, id: \.self) { host in
                            Button { draft.sshHost = host; draft.sshMethod = .agent } label: { Text(verbatim: host) }
                        }
                    } label: {
                        Image(systemName: "list.bullet")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Hosts from ~/.ssh/config")
                }
            }
        }
        TextField("Port", text: $draft.sshPort, prompt: Text(verbatim: "22"))
        TextField("User", text: $draft.sshUser, prompt: Text(verbatim: "administrator"))
        Picker("Log in with", selection: $draft.sshMethod) {
            Text("Password").tag(SSHLogin.Method.password)
            Text("Key file").tag(SSHLogin.Method.key)
            Text("SSH agent and ~/.ssh/config").tag(SSHLogin.Method.agent)
        }
        switch draft.sshMethod {
        case .password:
            SecureField("Password", text: $draft.sshPassword, prompt: Text(passwordSaved ? "Saved in the keychain" : ""))
        case .key:
            LabeledContent("Key file") {
                HStack(spacing: 6) {
                    TextField("Key file", text: $draft.sshKeyFile, prompt: Text(verbatim: "~/.ssh/id_ed25519"))
                        .labelsHidden()
                    Button("Choose…") { chooseKeyFile() }
                }
            }
        case .agent:
            EmptyView()
        }
        LabeledContent {
            Button("Check Connection") { Task { await checkHost() } }
                .disabled(draft.sshHost.trimmingCharacters(in: .whitespaces).isEmpty || checkingHost)
        } label: {
            Group {
                if checkingHost {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Connecting…").foregroundStyle(.secondary)
                    }
                } else if let hostCheck {
                    switch hostCheck {
                    case .success(let system):
                        Label { Text("Connected: \(system)") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success) }
                    case .failure(let error):
                        Label { Text(verbatim: error.localizedDescription).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.failure) }
                            .lineLimit(4)
                    }
                }
            }
            .font(.caption)
        }
        .onChange(of: connectionKey) { hostCheck = nil }
        TextField("Folder on the host", text: $draft.sshBase, prompt: Text(verbatim: "~/src"))
        note("Each repository goes into a folder named after it there: a git link is cloned on the host, a folder on this Mac is pushed there with git. The password stays in the keychain; a new host's key is remembered the first time.")
    }

    /// What the connection check depends on; a change clears the last result.
    private var connectionKey: String {
        [draft.sshHost, draft.sshPort, draft.sshUser, draft.sshMethod.rawValue, draft.sshKeyFile, draft.sshPassword].joined(separator: "\u{1}")
    }

    private var passwordSaved: Bool {
        let host = draft.sshHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return false }
        return KeychainSecret(account: draft.sshLogin.passwordAccount(host: host)).isSavedForView == true
    }

    private func chooseKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL.homeDirectory.appending(path: ".ssh")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        draft.sshKeyFile = (url.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
    }

    private func checkHost() async {
        checkingHost = true
        defer { checkingHost = false }
        do {
            hostCheck = .success(try await RemoteCheckout.check(draft.sshTarget))
        } catch {
            hostCheck = .failure(error)
        }
    }

    @ViewBuilder private var sandbox: some View {
        TextField("Kit", text: $draft.sandboxKit, prompt: Text(verbatim: "shell"))
        SandboxesStatusRow()
        note("A Docker Sandbox (sbx): a microVM with private clones of the repositories, so agents may run anything inside; their commits come back through the sandbox’s git remote. Create it from the project’s page.")
    }

    @ViewBuilder private var container: some View {
        TextField("Image", text: $draft.containerImage, prompt: Text("AI Studio’s, with the project’s languages"))
        ContainersStatusRow()
        note("An Apple container: a lightweight Linux VM of its own with private clones of the repositories, so agents may run anything inside; their commits come back when you publish. Create it from the project’s page.")
    }
}

/// Whether Docker Sandboxes is installed and its daemon runs, with a button to start it.
struct SandboxesStatusRow: View {
    @State private var status: DockerSandboxes.Status?
    @State private var isStarting = false
    @State private var error: String?

    var body: some View {
        HStack(spacing: 8) {
            switch status {
            case nil:
                ProgressView().controlSize(.small)
                Text("Checking Docker Sandboxes…").foregroundStyle(.secondary)
            case .running:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success)
                Text("Docker Sandboxes is running")
            case .notInstalled:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.waiting)
                Text("Docker Sandboxes (sbx) isn’t installed.")
                Spacer()
                Link("How to install", destination: URL(string: "https://docs.docker.com/ai/sandboxes/")!)
            case .stopped:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.waiting)
                Text("The sandboxd daemon isn’t running.")
                Spacer()
                if isStarting { ProgressView().controlSize(.small) }
                Button("Start") { Task { await start() } }
                    .disabled(isStarting)
            }
        }
        .task { status = await DockerSandboxes.status() }
        if let error {
            Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled)
        }
    }

    private func start() async {
        isStarting = true
        defer { isStarting = false }
        do {
            try await DockerSandboxes.startDaemon()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        status = await DockerSandboxes.status()
    }
}

/// Whether Apple's container tool is installed and its services run, with a button to start them.
struct ContainersStatusRow: View {
    @State private var status: AppleContainers.Status?
    @State private var isStarting = false
    @State private var error: String?

    var body: some View {
        HStack(spacing: 8) {
            switch status {
            case nil:
                ProgressView().controlSize(.small)
                Text("Checking Apple’s containers…").foregroundStyle(.secondary)
            case .running:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success)
                Text("Apple’s containers are running")
            case .notInstalled:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.waiting)
                Text("Apple’s container tool isn’t installed.")
                Spacer()
                Link("How to install", destination: URL(string: "https://github.com/apple/container/releases")!)
            case .stopped:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.waiting)
                Text("Apple’s container services aren’t running.")
                Spacer()
                if isStarting { ProgressView().controlSize(.small) }
                Button("Start") { Task { await start() } }
                    .disabled(isStarting)
            }
        }
        .task { status = await AppleContainers.status() }
        if let error {
            Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled)
        }
    }

    private func start() async {
        isStarting = true
        defer { isStarting = false }
        do {
            try await AppleContainers.startSystem()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        status = await AppleContainers.status()
    }
}

/// A folder path with a Choose… button.
struct FolderField: View {
    let title: LocalizedStringKey
    @Binding var path: String
    let projects: ProjectList

    var body: some View {
        HStack {
            TextField(title, text: $path, prompt: Text(verbatim: "~/Sources/my-app"))
            Button("Choose…") {
                if let folder = projects.chooseFolder(prompt: String(localized: "Choose")) {
                    path = (ProjectStore.path(of: folder) as NSString).abbreviatingWithTildeInPath
                }
            }
        }
    }
}

/// The agents working on the project.
struct AgentsSection: View {
    @Bindable var draft: ProjectDraft

    var body: some View {
        Section("Agents") {
            ForEach(AgentProfile.builtIn + ExternalAgents.shared.profiles) { agent in
                Toggle(isOn: Binding(
                    get: { draft.agentIDs.contains(agent.id) },
                    set: { isOn in if isOn { draft.agentIDs.insert(agent.id) } else { draft.agentIDs.remove(agent.id) } }
                )) {
                    Text(verbatim: "@\(agent.id)").font(.body.monospaced())
                    if agent.model.hasPrefix("cli:") {
                        switch draft.environment {
                        case .sandbox: Text("\(agent.displayName), in its own sandbox of the “\(agent.id)” kit")
                        case .container: Text("\(agent.displayName), installed in the container; asks before it changes anything")
                        case .local, .ssh: Text("\(agent.displayName), installed on the host; asks before it changes anything")
                        }
                    } else if agent.model.hasPrefix("acp:") {
                        Text("\(agent.displayName), an external agent")
                    } else {
                        Text(Self.summary(agent.id))
                    }
                }
            }
        }
    }

    /// What an agent does, for other agents' instructions; not translated.
    nonisolated static func modelSummary(_ id: String) -> String {
        switch id {
        case "default": "answers questions and handles small jobs"
        case "dev": "writes code and runs the tests"
        case "review": "reviews diffs and code"
        case "architect": "works out designs and tangled bugs; only reads"
        case "devops": "CI, containers and Kubernetes clusters"
        default: ""
        }
    }

    static func summary(_ id: String) -> LocalizedStringKey {
        switch id {
        case "default": "Answers questions and handles small jobs"
        case "lead": "Turns a goal into tasks and hands them out"
        case "dev": "Writes code and runs the tests"
        case "review": "Reviews diffs; cheap, no tools"
        case "architect": "Works out designs and tangled bugs; only reads"
        case "devops": "CI, containers and Kubernetes clusters"
        default: ""
        }
    }
}

/// The project's MCP servers, as VS Code lists them: each over stdio, HTTP or SSE, added by hand or
/// imported from VS Code's and the project's configs.
struct MCPSection: View {
    @Bindable var draft: ProjectDraft
    let projectFolder: URL?
    @State private var editing: EditedServer?
    @State private var browsingCatalog = false

    private struct EditedServer: Identifiable {
        let id = UUID()
        /// The server's position in the list, or nil for a new one.
        let index: Int?
        let config: MCPServerConfig
    }

    var body: some View {
        Section {
            if draft.mcpServers.isEmpty {
                Text("No MCP servers yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(draft.mcpServers.enumerated()), id: \.element.name) { index, server in
                HStack(spacing: 10) {
                    Text(server.transport.kind.title)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: server.name)
                        Text(verbatim: server.transport.summary.isEmpty ? "—" : server.transport.summary)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if !server.isComplete {
                        Label("Incomplete", systemImage: "exclamationmark.triangle")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(StudioColor.waiting)
                            .help("Add a command or a URL")
                    }
                    Button("Edit…") { editing = EditedServer(index: index, config: server) }
                    Button {
                        draft.mcpServers.remove(at: index)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(server.name)")
                }
            }
            HStack {
                Button {
                    browsingCatalog = true
                } label: {
                    Label("Add from Catalog…", systemImage: "square.grid.2x2")
                }
                Button {
                    editing = EditedServer(index: nil, config: MCPServerConfig(name: "", transport: .stdio(command: "", args: [], env: [:])))
                } label: {
                    Label("Add Server…", systemImage: "plus")
                }
                let found = ProjectSetupCatalog.mcpServers(projectFolder: projectFolder)
                    .filter { entry in !draft.mcpServers.contains { $0.name == entry.config.name } }
                Menu("Import") {
                    ForEach(found) { entry in
                        Button {
                            draft.mcpServers.append(entry.config)
                        } label: {
                            Text(verbatim: entry.config.name)
                            Text(entry.origin == .project ? "From the project’s config" : "From VS Code")
                        }
                    }
                }
                .fixedSize()
                .disabled(found.isEmpty)
                .help(found.isEmpty ? "No other servers in VS Code’s mcp.json or the project’s .mcp.json and .vscode/mcp.json" : "Servers from VS Code’s mcp.json and the project’s .mcp.json and .vscode/mcp.json")
            }
        } header: {
            Text("MCP servers")
        } footer: {
            Text("The project’s agents get these servers’ tools; the Tools page lists them once the project is open.")
        }
        .sheet(isPresented: $browsingCatalog) {
            MCPCatalogSheet(takenNames: Set(draft.mcpServers.map(\.name)), prefill: ["atlassian": AtlassianSetup.presetValues(from: draft.taskSources)]) { server in
                browsingCatalog = false
                if let server { draft.mcpServers.append(server) }
            }
        }
        .sheet(item: $editing) { edited in
            MCPServerEditor(config: edited.config, takenNames: Set(draft.mcpServers.map(\.name)).subtracting([edited.config.name])) { saved in
                if let saved {
                    if let index = edited.index { draft.mcpServers[index] = saved } else { draft.mcpServers.append(saved) }
                }
                editing = nil
            }
        }
    }
}

/// One MCP server: its name and how to reach it — a command over stdio, or a URL over HTTP or SSE.
struct MCPServerEditor: View {
    let takenNames: Set<String>
    let finish: (MCPServerConfig?) -> Void

    @State private var name: String
    @State private var kind: MCPTransport.Kind
    @State private var commandLine: String
    @State private var environment: String
    @State private var url: String
    @State private var headers: String

    /// The keychain references the server held, by variable or header name: a masked value left as it is keeps its.
    private let references: [String: String]

    /// How a secret kept in the keychain shows in the editor.
    static let maskedSecret = "•••• (in Keychain)"

    static func masked(_ value: String) -> String {
        MCPSecrets.isReference(value) ? maskedSecret : value
    }

    /// The edited values with masked secrets turned back into their references.
    private func unmasked(_ values: [String: String]) -> [String: String] {
        var result = values
        for (name, value) in values where value == Self.maskedSecret {
            result[name] = references[name]
        }
        return result
    }

    init(config: MCPServerConfig, takenNames: Set<String>, finish: @escaping (MCPServerConfig?) -> Void) {
        self.takenNames = takenNames
        self.finish = finish
        let values: [String: String] = switch config.transport {
        case .stdio(_, _, let env): env
        case .http(_, let headers), .sse(_, let headers): headers
        }
        references = values.filter { MCPSecrets.isReference($0.value) }
        _name = State(initialValue: config.name)
        _kind = State(initialValue: config.transport.kind)
        switch config.transport {
        case .stdio(let command, let args, let env):
            _commandLine = State(initialValue: command.isEmpty && args.isEmpty ? "" : ShellWords.join([command] + args))
            _environment = State(initialValue: KeyValueLines.format(env.mapValues(Self.masked), separator: "="))
            _url = State(initialValue: "")
            _headers = State(initialValue: "")
        case .http(let url, let headers), .sse(let url, let headers):
            _commandLine = State(initialValue: "")
            _environment = State(initialValue: "")
            _url = State(initialValue: url)
            _headers = State(initialValue: KeyValueLines.format(headers.mapValues(Self.masked), separator: ": "))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text(verbatim: "github"))
                    Picker("Type", selection: $kind) {
                        ForEach(MCPTransport.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                switch kind {
                case .stdio:
                    Section {
                        TextField("Command", text: $commandLine, prompt: Text(verbatim: "npx -y @modelcontextprotocol/server-filesystem ~/Sources"))
                            .font(.body.monospaced())
                        keyValueEditor("Environment variables", text: $environment, placeholder: "GITHUB_TOKEN=…")
                    } footer: {
                        Text("AI Studio starts the program and talks to it over standard input and output.")
                    }
                case .http, .sse:
                    Section {
                        TextField("URL", text: $url, prompt: Text(verbatim: "https://api.githubcopilot.com/mcp/"))
                            .font(.body.monospaced())
                        keyValueEditor("Headers", text: $headers, placeholder: "Authorization: Bearer …")
                    } footer: {
                        Text(kind == .http ? "A remote server over streamable HTTP." : "A remote server over server-sent events, the older remote transport.")
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let problem {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { finish(config) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
            .padding(16)
        }
        .frame(width: 520, height: 440)
    }

    private func keyValueEditor(_ title: LocalizedStringKey, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            TextEditor(text: text)
                .font(.callout.monospaced())
                .frame(height: 72)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topLeading) {
                    if text.wrappedValue.isEmpty {
                        Text(verbatim: placeholder)
                            .font(.callout.monospaced())
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    private var config: MCPServerConfig {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        switch kind {
        case .stdio:
            let words = ShellWords.split(commandLine)
            return MCPServerConfig(name: trimmedName, transport: .stdio(
                command: words.first ?? "",
                args: Array(words.dropFirst()),
                env: unmasked(KeyValueLines.parse(environment, separator: "="))
            ))
        case .http:
            return MCPServerConfig(name: trimmedName, transport: .http(url: url.trimmingCharacters(in: .whitespaces), headers: unmasked(KeyValueLines.parse(headers, separator: ":"))))
        case .sse:
            return MCPServerConfig(name: trimmedName, transport: .sse(url: url.trimmingCharacters(in: .whitespaces), headers: unmasked(KeyValueLines.parse(headers, separator: ":"))))
        }
    }

    private var problem: LocalizedStringKey? {
        if config.name.isEmpty { return "Give the server a name." }
        if takenNames.contains(config.name) { return "The project already has a server with this name." }
        if !config.isComplete { return kind == .stdio ? "Enter the command to start." : "Enter the server’s URL." }
        return nil
    }
}

extension MCPTransport.Kind {
    var title: LocalizedStringKey {
        switch self {
        case .stdio: "stdio"
        case .http: "HTTP"
        case .sse: "SSE"
        }
    }
}

func note(_ text: LocalizedStringKey) -> some View {
    Text(text)
        .font(.caption)
        .foregroundStyle(.secondary)
}
