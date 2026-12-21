import AgentKit
import BuiltinTools
import Debugging
import Environments
import Store
import StudioArt
import SwiftUI

/// A group of tools as an agent gets them: the Mac's own, a project's files and shell, its runs, its debugger, one
/// MCP server's.
struct ToolCatalogGroup: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let specs: [ToolSpec]
}

extension TaskWorkspace {
    /// The tools the project's agents get, grouped by where they come from.
    var toolCatalog: [ToolCatalogGroup] {
        let builtinNames = Set(BuiltinTools.all().map(\.spec.name))
        let appNames = Set(MacAppTools.all.map(\.spec.name))
        let specs = hostTools().map(\.spec)
        let place = switch project.environment {
        case .local: String(localized: "on this Mac")
        case .ssh(let host, _): String(localized: "on \(host) over SSH")
        case .sandbox: String(localized: "inside the Docker Sandbox")
        }
        var groups = [
            ToolCatalogGroup(id: "files", title: String(localized: "Files and shell"), subtitle: place,
                             specs: specs.filter { HostTools.names.contains($0.name) }),
            ToolCatalogGroup(id: "runs", title: String(localized: "Runs"), subtitle: String(localized: "the project’s run configurations"),
                             specs: specs.filter { !HostTools.names.contains($0.name) && !builtinNames.contains($0.name) && !DebugTools.names.contains($0.name) && !appNames.contains($0.name) }),
            ToolCatalogGroup(id: "debug", title: String(localized: "Debugging"), subtitle: String(localized: "launch.json and breakpoints"),
                             specs: specs.filter { DebugTools.names.contains($0.name) }),
            ToolCatalogGroup(id: "mac", title: String(localized: "This Mac"), subtitle: String(localized: "clipboard, screen, calendar, reminders"),
                             specs: specs.filter { builtinNames.contains($0.name) && !HostTools.names.contains($0.name) }),
            ToolCatalogGroup(id: "apps", title: String(localized: "Apps on this Mac"), subtitle: String(localized: "windows, their controls and keys"),
                             specs: specs.filter { appNames.contains($0.name) }),
        ]
        // An MCP tool's description starts with its server's name in brackets.
        var servers: [String: [ToolSpec]] = [:]
        for spec in mcp.tools.map(\.spec) {
            let server = spec.description.hasPrefix("[") ? String(spec.description.dropFirst().prefix { $0 != "]" }) : "MCP"
            servers[server, default: []].append(spec)
        }
        for (server, specs) in servers.sorted(by: { $0.key < $1.key }) {
            groups.append(ToolCatalogGroup(id: "mcp-\(server)", title: server, subtitle: String(localized: "MCP server"), specs: specs))
        }
        return groups.filter { !$0.specs.isEmpty }
    }
}

extension AgentGrants {
    /// Every agent with tools allowed without asking, by agent.
    static func everyone() -> [(agent: String, tools: Set<String>)] {
        UserDefaults.standard.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("grants.") }
            .map { key in (String(key.dropFirst("grants.".count)), tools(for: String(key.dropFirst("grants.".count)))) }
            .filter { !$0.1.isEmpty }
            .sorted { $0.0 < $1.0 }
            .map { (agent: $0.0, tools: $0.1) }
    }
}

/// What agents can do, where: the tools of chats on this Mac or of one project, with their risk and the agents
/// allowed to run each without asking.
struct ToolsPage: View {
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    @State private var place: Project.ID?
    /// Bumped when a permission is taken back, so the rows show it.
    @State private var grantsVersion = 0
    @State private var editingSharedMCP = false

    /// `@lead`'s tools, described here: their real specs name the project's agents.
    private let leadTools: [ToolSpec] = [
        ToolSpec(name: "list_tasks", description: String(localized: "Lists the goal’s tasks, their status and agents."), risk: .read),
        ToolSpec(name: "create_task", description: String(localized: "Adds a task to the goal, and can give it to an agent at once."), risk: .write),
        ToolSpec(name: "hand_off_task", description: String(localized: "Gives a task with its history to another agent, with a note."), risk: .write),
        ToolSpec(name: "set_status", description: String(localized: "Changes a subtask’s status and saves the lead’s report for work it completed."), risk: .write),
    ]

    /// Every task's agent has it when there is another project.
    private let taskTools: [ToolSpec] = [
        ToolSpec(name: "pass_to_project", description: String(localized: "Passes the task on to another project — the code done, to the project that deploys it — as a new task given to one of its agents."), risk: .write),
    ]

    private var groups: [ToolCatalogGroup] {
        if let place, let project = projects.project(place) {
            return workspaces.workspace(for: project).toolCatalog
                + [ToolCatalogGroup(id: "lead", title: "@lead", subtitle: String(localized: "splits a goal into tasks"), specs: leadTools),
                   ToolCatalogGroup(id: "tasks", title: String(localized: "Between projects"), subtitle: String(localized: "when there is another project"), specs: taskTools)]
        }
        return [ToolCatalogGroup(id: "mac", title: String(localized: "Chats on this Mac"), subtitle: String(localized: "files, shell, clipboard, screen, calendar"),
                                 specs: (BuiltinTools.all() + MacAppTools.all).map(\.spec))]
    }

    var body: some View {
        SectionPage(title: "Tools", subtitle: "What agents may do, and what asks you first") {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack {
                        Picker("Where", selection: $place) {
                            Text("Chats on this Mac").tag(Project.ID?.none)
                            ForEach(projects.projects) { project in
                                Text(verbatim: project.name).tag(Optional(project.id))
                            }
                        }
                        .pickerStyle(.menu)
                        .fixedSize()
                        Spacer()
                        // VS Code's user mcp.json: servers every project's agents get.
                        Button {
                            editingSharedMCP = true
                        } label: {
                            Label(SharedMCP.shared.servers.isEmpty ? "MCP Servers for All Projects…" : "MCP Servers for All Projects (\(SharedMCP.shared.servers.count))…",
                                  systemImage: "server.rack")
                        }
                    }
                    let grants = AgentGrants.everyone()
                    ForEach(groups) { group in
                        ToolGroup(title: group.title, subtitle: group.subtitle) {
                            ForEach(group.specs, id: \.name) { spec in
                                ToolRow(spec: spec, allowed: grants.filter { $0.tools.contains(spec.name) }.map(\.agent)) { agent in
                                    AgentGrants.revoke(spec.name, for: agent)
                                    grantsVersion += 1
                                }
                            }
                        }
                    }
                    .id(grantsVersion)
                    note
                }
                .pageWidth(.form, alignment: .leading)
                .padding(20)
            }
        }
        .sheet(isPresented: $editingSharedMCP) {
            SharedMCPSheet { editingSharedMCP = false }
        }
        #if DEBUG
        // `-StudioSharedMCP YES` opens MCP Servers for All Projects, for screenshots.
        .task { if UserDefaults.standard.bool(forKey: "StudioSharedMCP") { editingSharedMCP = true } }
        // `-StudioToolsProject <name>` shows that project's tools, its MCP servers' among them, for checks.
        .task {
            guard let name = UserDefaults.standard.string(forKey: "StudioToolsProject") else { return }
            for _ in 0..<40 where projects.projects.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            place = projects.projects.first { $0.name == name }?.id
            // `-StudioMCPReport <file>` connects the project's MCP servers and writes how each did, with its tools.
            guard let report = UserDefaults.standard.string(forKey: "StudioMCPReport"),
                  let project = projects.projects.first(where: { $0.name == name }) else { return }
            let mcp = workspaces.workspace(for: project).mcp
            mcp.connectIfNeeded()
            for _ in 0..<120 where mcp.statuses.values.contains(where: { if case .connecting = $0 { true } else { false } }) {
                try? await Task.sleep(for: .milliseconds(500))
            }
            let lines = mcp.statuses.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
                + mcp.tools.map { "tool \($0.spec.name) [\($0.spec.risk)]" }
                + (await readCalls(from: mcp.tools))
            try? lines.joined(separator: "\n").write(toFile: report, atomically: true, encoding: .utf8)
        }
        #endif
    }

    #if DEBUG
    /// `-StudioMCPCalls <file>`: lines of `<tool> <JSON arguments>`, each called and its result reported. Only tools
    /// that just read run; any other is reported as skipped, unless named by `-StudioMCPWrite <tool>` for a write
    /// the user agreed to.
    private func readCalls(from tools: [any AgentKit.Tool]) async -> [String] {
        guard let path = UserDefaults.standard.string(forKey: "StudioMCPCalls"),
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        var lines: [String] = []
        for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let name = String(line.prefix { $0 != " " })
            let json = line.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
            guard let tool = tools.first(where: { $0.spec.name == name }) else { lines.append("== \(name): no such tool"); continue }
            guard let arguments = try? JSONValue(json: Data((json.isEmpty ? "{}" : json).utf8)) else { lines.append("== \(name): bad JSON"); continue }
            guard tool.spec(for: arguments).risk == .read || UserDefaults.standard.string(forKey: "StudioMCPWrite") == name else { lines.append("== \(name): skipped, not read-only"); continue }
            do {
                let result = try await tool.call(arguments)
                lines.append("== \(name)\(result.isError ? " (error)" : "")\n\(result.content)")
            } catch {
                lines.append("== \(name) threw: \(error.localizedDescription)")
            }
        }
        return lines
    }
    #endif

    private var note: some View {
        Text("Reading the project runs on its own; reading past its folders or where secrets live (~/.ssh, .env…) asks. Changing things and reaching outside ask first, until you allow a tool for an agent; the shell and screenshots ask every time — but commands that only read (logs, git log, grep) run on their own, and they are all an agent that only reads, such as @architect, may run. “Allow Everything” under the message field lifts the questions for a project or the chats. An MCP server’s tools show once its project is open.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

private struct ToolGroup<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: title).font(.headline)
                Text(verbatim: subtitle).font(.callout).foregroundStyle(.secondary)
            }
            .padding(.bottom, 8)
            VStack(spacing: 0) { content() }
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

private struct ToolRow: View {
    let spec: ToolSpec
    /// Agents allowed to run it without asking.
    let allowed: [String]
    let revoke: (String) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: spec.name)
                .font(.code().weight(.medium))
                .frame(width: 190, alignment: .leading)
                .textSelection(.enabled)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: Self.summary(spec))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if !allowed.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(allowed, id: \.self) { agent in
                            Menu {
                                Button("Ask Again Before Running", systemImage: "hand.raised") { revoke(agent) }
                            } label: {
                                Label { Text("@\(agent) without asking") } icon: { Image(systemName: "checkmark") }
                                    .font(.caption)
                            }
                            .menuStyle(.button)
                            .buttonStyle(.plain)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(.quaternary.opacity(0.5), in: Capsule())
                            .fixedSize()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if spec.alwaysAsks {
                Label(spec.grantable ? "asks until allowed for an agent" : "asks every time", systemImage: "hand.raised")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            RiskPill(risk: spec.risk)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.hairline).frame(height: 1).padding(.leading, 14) }
    }

    /// The description without an MCP tool's `[server]` prefix, which its group already says.
    static func summary(_ spec: ToolSpec) -> String {
        guard spec.description.hasPrefix("["), let end = spec.description.firstIndex(of: "]") else { return spec.description }
        return spec.description[spec.description.index(after: end)...].trimmingCharacters(in: .whitespaces)
    }
}

/// A tool's risk: reading in grey, changing things in the accent, reaching outside in red.
private struct RiskPill: View {
    let risk: ToolRisk

    var body: some View {
        Text(verbatim: risk.rawValue)
            .font(.code(-2))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .frame(width: 76, alignment: .trailing)
            .help(help)
    }

    private var color: Color {
        switch risk {
        case .read: StudioColor.identifier
        case .write: StudioColor.accent
        case .external: StudioColor.failure
        }
    }

    private var help: LocalizedStringKey {
        switch risk {
        case .read: "Only reads: runs without asking"
        case .write: "Changes something: asks first, unless allowed for the agent"
        case .external: "Reaches outside — the network, other apps, a shell: asks first"
        }
    }
}
