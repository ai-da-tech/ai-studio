import AgentKit
import AgentClients
import Foundation
import MCPKit

/// What an agent is told of AI Studio and of the tools it brings, with the first message: agents looked for Docker,
/// kubectl or psql on the machine and installed them, when AI Studio had the project's containers, clusters and
/// databases at hand already (the user, 2026-12-14).
enum AgentProductNote {
    /// The note for `tools`, the AI Studio tools the agent has; `external` when they come to the agent's own program
    /// as an MCP server.
    static func note(tools: [any AgentKit.Tool], external: Bool, preferMCP: Bool) -> String {
        var groups: [(title: String, names: [String])] = []
        func add(_ title: String, _ name: String) {
            if let index = groups.firstIndex(where: { $0.title == title }) { groups[index].names.append(name) } else { groups.append((title, [name])) }
        }
        for tool in tools {
            let name = tool.spec.name
            let source = (tool as? MCPTool)?.server
            if source == nil, name == "docker_engine_status" {
                add("For container-dependent tests only, use AI Studio’s built-in engine", name)
                continue
            }
            guard !ToolLoading.isService(server: source ?? "", tool: name) else { continue }
            if let server = source {
                add("The project's MCP server “\(server)”" + (what(server: server, tool: name).map { " — " + $0 } ?? ""), name)
            } else if let title = builtIn(name) {
                add(title, name)
            }
        }
        var text = """
        About AI Studio: you work inside AI Studio, a macOS app where agents take a project's tasks and the user follows \
        and approves their work. Use its project tools\(external ? " (MCP server “\(StudioToolsServer.name)”)" : "") \
        with the connections and permissions the user chose.
        """
        if external { text += "\n" + ToolLoading.serviceScope }
        // Measured on a task of 155 steps: files read through the shell and rewritten by Python scripts were 60% of what
        // its steps read again (the user, 2026-12-14).
        text += external
            ? "\nKeep the conversation small: every line in it is read again at every later step. Read files with your Read tool — the lines you need of a long one — and change them with Edit, not with cat, sed or scripts that rewrite them; hand wide searches and reading through many files to an Explore subagent, which brings back only what it found."
            : "\nKeep the conversation small: every line in it is read again at every later step. Read the lines you need of a long file, and change files with the edit tool, not with scripts that rewrite them."
        // Self-check before the final reply: an answer that skips one of several asks costs a whole extra turn.
        text += "\nBefore your final reply, check the result against each thing the user asked for in this request; finish what is missing or say plainly what was left out and why."
        if !groups.isEmpty {
            let mcpTitle = "The project's MCP server"
            let ordered = preferMCP ? groups.filter { $0.title.hasPrefix(mcpTitle) } + groups.filter { !$0.title.hasPrefix(mcpTitle) } : groups
            text += "\nAI Studio's tools you have here:\n" + ordered.map { group in
                if group.title.hasPrefix(mcpTitle) {
                    return "- \(group.title): \(ToolLoading.catalogHint(group.names, preferMCP: preferMCP))"
                }
                return "- \(group.title): \(group.names.joined(separator: ", "))"
            }.joined(separator: "\n")
        }
        return text
    }

    /// What a project MCP server is for, by its tools' names.
    private static func what(server: String, tool: String) -> String? {
        let name = (server + " " + tool).lowercased()
        let kinds: [(String, String)] = [
            ("k8s", "Kubernetes"), ("kube", "Kubernetes"), ("helm", "Kubernetes"), ("vault", "Vault secrets, without their values"),
            ("mongo", "MongoDB"), ("redis", "Redis"), ("kafka", "Kafka"), ("rabbit", "RabbitMQ"), ("sql", "SQL database"),
            ("postgres", "PostgreSQL"), ("mysql", "MySQL"), ("clickhouse", "ClickHouse"), ("gitlab", "GitLab"), ("github", "GitHub"),
            ("jira", "Jira"), ("youtrack", "YouTrack"), ("redmine", "Redmine"), ("openproject", "OpenProject"), ("linear", "Linear"),
            ("figma", "Figma"), ("apm", "traces and errors"), ("s3", "S3"),
        ]
        return kinds.first { name.contains($0.0) }?.1
    }

    /// AI Studio's own groups of tools, by name.
    private static func builtIn(_ name: String) -> String? {
        let groups: [(String, String)] = [
            ("browser_", "A browser AI Studio opens for you"),
            ("android_", "Android emulators"), ("device", "Devices and simulators"), ("simulator", "Devices and simulators"),
            ("run_", "The project's run configurations"), ("debug_", "The debugger"), ("start_debugging", "The debugger"),
            ("find_symbol", "The code graph, from the language servers"), ("find_references", "The code graph, from the language servers"),
            ("code_outline", "The code graph, from the language servers"),
            ("schedule_server_job", "Only when the user explicitly requests a scheduled action or server job, never for ordinary SSH commands or diagnostics"),
            ("remember", "Your memory"), ("forget", "Your memory"),
            ("hand_off", "The project's other agents — pass the task on and ask them with these, never through Orca or other tools"),
            ("ask_agent", "The project's other agents — pass the task on and ask them with these, never through Orca or other tools"),
        ]
        return groups.first { name.hasPrefix($0.0) }?.1
    }
}
