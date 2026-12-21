import AppKit
import AgentKit
import BuiltinTools
import Environments
import Kube
import Observation
import Secrets
import Store
import StudioArt
import StudioServers
import SwiftUI

/// The agents working on the project.
struct AgentsSection: View {
    @Bindable var draft: ProjectDraft

    var body: some View {
        Section {
            ForEach(StudioAgents.available) { agent in
                let enabled = draft.agentIDs.contains(agent.id)
                let external = agent.model.hasPrefix("cli:") || agent.model.hasPrefix("acp:")
                HStack(alignment: .top, spacing: 10) {
                    AgentAvatar(agentID: agent.id, size: 30)
                        .opacity(enabled ? 1 : 0.5)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(verbatim: "@\(agent.id)").font(.body.weight(.semibold))
                            if !external { AgentResponsibilities(agent).badge }
                            Spacer(minLength: 4)
                            Toggle(isOn: Binding(
                                get: { draft.agentIDs.contains(agent.id) },
                                set: { isOn in if isOn { draft.agentIDs.insert(agent.id) } else { draft.agentIDs.remove(agent.id) } }
                            )) { Text(verbatim: "@\(agent.id)") }
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        }
                        Group {
                            if agent.model.hasPrefix("cli:") {
                                switch draft.environment {
                                case .sandbox: Text("\(agent.displayName), in its own sandbox of the “\(agent.id)” kit")
                                case .local, .ssh: Text("\(agent.displayName), installed on the host; asks before it changes anything")
                                }
                            } else if agent.model.hasPrefix("acp:") {
                                Text("\(agent.displayName), an external agent")
                            } else {
                                Text(Self.summary(agent.id))
                            }
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        if enabled { ProjectAgentInstructions(handle: agent.id, rules: $draft.rules) }
                    }
                }
            }
        } header: {
            Text("Agents")
        } footer: {
            if draft.chosenAgentIDs == ["lead"] {
                Label("Select another agent so the lead can delegate tasks.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(StudioColor.waiting)
            } else {
                Text("Only the lead can create and assign subtasks. You choose which ones appear on the Kanban.")
            }
        }
    }

    /// What an agent does, for other agents' instructions; not translated.
    nonisolated static func modelSummary(_ id: String) -> String {
        switch id {
        case "lead": "plans work, assigns subtasks and checks results"
        case "default": "answers questions and handles small jobs"
        case "dev": "writes code and runs the tests"
        case "review": "checks a change — its diff, the code and the design; only reads"
        case "architect": "works out designs and tangled bugs; only reads"
        case "devops": "CI, containers and Kubernetes clusters"
        case "designer": "builds screens to match the design and checks them against it"
        default: CustomAgents.summary(id)
        }
    }

    static func summary(_ id: String) -> String {
        switch id {
        case "default": String(localized: "Answers questions and handles small jobs")
        case "lead": String(localized: "Plans work, assigns subtasks and checks results")
        case "dev": String(localized: "Writes code and runs the tests")
        case "review": String(localized: "Reviews changes for bugs, missing tests and design issues")
        case "architect": String(localized: "Designs solutions and finds the causes of complex bugs")
        case "devops": String(localized: "CI, containers and Kubernetes clusters")
        case "designer": String(localized: "Builds screens to match the design (Figma) and checks them against it")
        default: CustomAgents.summary(id)
        }
    }
}

/// The project's MCP servers, as VS Code lists them: each over stdio, HTTP or SSE, added by hand or
/// imported from the project's, Claude Code's and VS Code's configs.
struct MCPSection: View {
    @Bindable var draft: ProjectDraft
    let projectFolders: [URL]

    var body: some View {
        Section {
            MCPServerList(servers: $draft.mcpServers, projectFolders: projectFolders,
                          prefill: ["atlassian": AtlassianSetup.presetValues(from: draft.taskSources)],
                          agents: draft.chosenAgentIDs)
        } header: {
            Text("MCP servers")
        } footer: {
            Text("The project’s agents get these servers’ tools, and the servers for all projects on the Tools page; the Tools page lists them once the project is open.")
        }
    }
}

/// A list of MCP servers to edit — a project's, or those for every project — with the ways to add one: the
/// catalog, by hand, JSON pasted as VS Code's mcp.json has it, or imported from the configs found here.
struct MCPServerList: View {
    @Binding var servers: [MCPServerConfig]
    var projectFolders: [URL] = []
    var prefill: [String: [String: String]] = [:]
    /// The project's agents, to choose which get each server's tools; none for the servers of every project.
    var agents: [String] = []
    @State private var editing: EditedServer?
    /// A server added from the catalog, edited in the catalog's form.
    @State private var editingPreset: EditedServer?
    /// A Kubernetes server being removed whose contexts no other server uses: asked whether they leave the kubeconfig.
    @State private var removingKube: (index: Int, contexts: [String], kubeconfig: URL)?
    @State private var kubeNote: String?
    @State private var browsingCatalog = false
    @State private var pasteProblem: LocalizedStringKey?

    private struct EditedServer: Identifiable {
        let id = UUID()
        /// The server's position in the list, or nil for a new one.
        let index: Int?
        let config: MCPServerConfig
    }

    /// Which agents get the server's tools: every one, or those ticked. Each tool's description goes with every step
    /// an agent takes, so one that doesn't use the server is spared it.
    private func agentsMenu(_ index: Int) -> some View {
        let server = servers[index]
        return Menu {
            Button { servers[index].agents = nil } label: {
                if server.agents == nil { Label("Every Agent", systemImage: "checkmark") } else { Text("Every Agent") }
            }
            Divider()
            ForEach(agents, id: \.self) { agent in
                Button {
                    var chosen = server.agents ?? agents
                    if chosen.contains(agent) { chosen.removeAll { $0 == agent } } else { chosen.append(agent) }
                    servers[index].agents = Set(chosen) == Set(agents) ? nil : chosen
                } label: {
                    if server.serves(agent) { Label("@\(agent)", systemImage: "checkmark") } else { Text(verbatim: "@\(agent)") }
                }
            }
        } label: {
            Text(server.agents.map { $0.isEmpty ? String(localized: "No Agent") : $0.map { "@" + $0 }.joined(separator: ", ") } ?? String(localized: "Every Agent"))
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Which agents get this server’s tools. Each tool’s description is sent with every step an agent takes, so leaving a server out of agents that don’t use it saves tokens.")
    }

    var body: some View {
        if servers.isEmpty {
            Text("No MCP servers yet.")
                .foregroundStyle(.secondary)
        }
        ForEach(Array(servers.enumerated()), id: \.element.name) { index, server in
            HStack(spacing: 10) {
                Text(server.transport.kind.title)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.quaternary.opacity(0.6), in: Capsule())
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: server.name)
                    Text(verbatim: server.transport.summary.isEmpty ? "—" : server.transport.summary)
                        .font(.code(-2))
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
                if server.isComplete {
                    MCPCheckButton(config: server, workingDirectory: projectFolders.first)
                }
                if !agents.isEmpty { agentsMenu(index) }
                Button("Edit…") {
                    let edited = EditedServer(index: index, config: server)
                    if MCPCatalog.preset(of: server) != nil { editingPreset = edited } else { editing = edited }
                }
                Button {
                    remove(at: index)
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
            Button {
                paste()
            } label: {
                Label("Paste JSON", systemImage: "doc.on.clipboard")
            }
            .help("Adds the servers in JSON copied from a README or an mcp.json — VS Code’s “servers”, Claude’s “mcpServers”, or the entries alone")
            let found = ProjectSetupCatalog.mcpServers(projectFolders: projectFolders)
                .filter { entry in !servers.contains { $0.name == entry.config.name } }
            Menu("Import") {
                ForEach(found) { entry in
                    Button {
                        servers.append(entry.config)
                    } label: {
                        Text(verbatim: entry.config.name)
                        switch entry.origin {
                        case .project: Text("From the project’s config")
                        case .claudeCode: Text("From Claude Code")
                        case .vsCode: Text("From VS Code")
                        }
                    }
                }
            }
            .fixedSize()
            .disabled(found.isEmpty)
            .help(found.isEmpty ? "No other servers in the project’s .mcp.json and .vscode/mcp.json, Claude Code’s settings or VS Code’s mcp.json" : "Servers from the project’s .mcp.json and .vscode/mcp.json, Claude Code’s settings and VS Code’s mcp.json")
        }
        #if DEBUG
        // `-StudioSheet mcpCatalog|mcpServer` opens the catalog or a new server's form, for screenshots.
        .onAppear {
            if DebugSheet.wants("mcpCatalog") { browsingCatalog = true }
            if DebugSheet.wants("mcpServer") {
                editing = servers.indices.first.map { EditedServer(index: $0, config: servers[$0]) }
                    ?? EditedServer(index: nil, config: MCPServerConfig(name: "", transport: .stdio(command: "", args: [], env: [:])))
            }
        }
        #endif
        .sheet(isPresented: $browsingCatalog) {
            MCPCatalogSheet(takenNames: Set(servers.map(\.name)), prefill: prefill, workingDirectory: projectFolders.first) { server in
                browsingCatalog = false
                if let server { servers.append(server) }
            }
        }
        .sheet(item: $editingPreset) { edited in
            if let found = MCPCatalog.preset(of: edited.config) {
                MCPCatalogSheet(
                    takenNames: Set(servers.map(\.name)).subtracting([edited.config.name]),
                    editing: (edited.config, found.preset, found.values),
                    editAsCommand: {
                        editingPreset = nil
                        Task { @MainActor in editing = edited }
                    },
                    workingDirectory: projectFolders.first
                ) { saved in
                    if var saved, let index = edited.index {
                        // The form knows the server's settings, not which agents it was given to: they stay.
                        saved.agents = edited.config.agents
                        servers[index] = saved
                    }
                    editingPreset = nil
                }
            }
        }
        .sheet(item: $editing) { edited in
            MCPServerEditor(config: edited.config, takenNames: Set(servers.map(\.name)).subtracting([edited.config.name])) { saved in
                if let saved {
                    if let index = edited.index { servers[index] = saved } else { servers.append(saved) }
                }
                editing = nil
            }
        }
        if let pasteProblem {
            Text(pasteProblem).font(.caption).foregroundStyle(StudioColor.failure)
        }
        if let kubeNote {
            Text(verbatim: kubeNote).font(.caption).foregroundStyle(.secondary)
        }
        Color.clear.frame(height: 0)
            .confirmationDialog(
                Text("Also remove \(removingKube?.contexts.joined(separator: ", ") ?? "") from the kubeconfig?"),
                isPresented: Binding(get: { removingKube != nil }, set: { if !$0 { removingKube = nil } })
            ) {
                if let removing = removingKube {
                    Button("Remove the Server and Its Contexts", role: .destructive) {
                        servers.remove(at: removing.index)
                        Task {
                            do {
                                let gone = try await KubeConfigImport.remove(contexts: removing.contexts, from: removing.kubeconfig)
                                kubeNote = gone.isEmpty ? nil : String(localized: "Removed from \(removing.kubeconfig.path(percentEncoded: false)): \(gone.joined(separator: ", ")); a copy of the old file is beside it.")
                            } catch {
                                kubeNote = error.localizedDescription
                            }
                        }
                    }
                    Button("Remove Only the Server") { servers.remove(at: removing.index) }
                }
            } message: {
                Text("No other server of the project uses them. Their clusters and users go too where no other context uses them; the old kubeconfig is kept beside it. The kubeconfig changes at once, even if the project isn’t saved.")
            }
    }

    /// Removes a server; a Kubernetes one first asks whether its own contexts leave the kubeconfig too.
    private func remove(at index: Int) {
        let server = servers[index]
        guard server.readsKubernetes, case .stdio(_, _, let env) = server.transport else {
            servers.remove(at: index)
            return
        }
        func contexts(_ env: [String: String]) -> [String] {
            (env["KUBE_CONTEXTS_ALLOWED"] ?? "").split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
        }
        let others = servers.indices.filter { $0 != index }.flatMap { other -> [String] in
            if case .stdio(_, _, let env) = servers[other].transport { return contexts(env) + [env["KUBE_CONTEXT"] ?? ""] }
            return []
        }
        // Another Kubernetes server with no list shows every context: they all stay in the kubeconfig.
        let showsAll = servers.indices.contains { other in
            guard other != index, servers[other].readsKubernetes, case .stdio(_, _, let env) = servers[other].transport else { return false }
            return contexts(env).isEmpty
        }
        let own = showsAll ? [] : contexts(env).filter { !others.contains($0) }
        guard !own.isEmpty else {
            servers.remove(at: index)
            return
        }
        let path = (env["KUBECONFIG"] ?? "").split(separator: ":").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        let kubeconfig = path.isEmpty ? KubeConfigImport.defaultTarget : URL(filePath: (path as NSString).expandingTildeInPath)
        removingKube = (index, own, kubeconfig)
    }

    /// The servers in the clipboard's JSON, each opened in the editor when it is one, added together when several;
    /// a name already taken gets a number after it.
    private func paste() {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        let pasted = MCPServerConfig.servers(inSnippet: text)
        guard !pasted.isEmpty else {
            pasteProblem = "The clipboard has no MCP server’s JSON: copy one from a README or an mcp.json."
            return
        }
        pasteProblem = nil
        var taken = Set(servers.map(\.name))
        let named = pasted.map { server in
            var server = server
            var name = server.name
            var number = 2
            while taken.contains(name) { name = "\(server.name)-\(number)"; number += 1 }
            server.name = name
            taken.insert(name)
            return server
        }
        if named.count == 1 {
            editing = EditedServer(index: nil, config: named[0])
        } else {
            servers += named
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

    /// The Figma server's own OAuth app, as the variables say now: the secret from the Keychain when it is kept there.
    private var figmaApp: (() throws -> (id: String, secret: String))? {
        let values = unmasked(KeyValueLines.parse(environment, separator: "="))
        guard let id = values["FIGMA_CLIENT_ID"], !id.isEmpty else { return nil }
        let secret = values["FIGMA_CLIENT_SECRET"] ?? ""
        return {
            let server = MCPServerConfig(name: name, transport: .stdio(command: "", args: [], env: ["FIGMA_CLIENT_SECRET": secret]))
            guard case .stdio(_, _, let env) = try MCPSecrets.resolve(server, from: KeychainVault()).transport else { return (id, secret) }
            return (id, env["FIGMA_CLIENT_SECRET"] ?? "")
        }
    }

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
                            .font(.code())
                        keyValueEditor("Environment variables", text: $environment, placeholder: "GITHUB_TOKEN=…")
                        if let figma = figmaApp {
                            FigmaSignIn(credentials: figma)
                        } else if FigmaOAuth.builtIn != nil, commandLine.contains("mcp figma"), !environment.contains("FIGMA_TOKEN=") {
                            FigmaSignIn()
                        }
                    } footer: {
                        Text("AI Studio starts the program and talks to it over standard input and output.")
                    }
                case .http, .sse:
                    Section {
                        TextField("URL", text: $url, prompt: Text(verbatim: "https://api.githubcopilot.com/mcp/"))
                            .font(.code())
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
                } else {
                    MCPCheckButton(config: config)
                }
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil) }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { finish(config) }
                    .buttonStyle(.glassProminent)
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
                .font(.code())
                .frame(height: 72)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topLeading) {
                    if text.wrappedValue.isEmpty {
                        Text(verbatim: placeholder)
                            .font(.code())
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
        if takenNames.contains(config.name) { return "Another server of the project has this name: give this one its own." }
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

