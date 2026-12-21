import AgentKit
import AgentClients
import Foundation
import MCPKit

/// What an agent is told of AI Studio and of the tools it brings, with the first message: agents looked for Docker,
/// kubectl or psql on the machine and installed them, when AI Studio had the project's containers, clusters and
/// databases at hand already (the user, 2026-12-14).
enum AgentProductNote {
    static let containers = """
    For local containers use AI Studio’s built-in Docker engine on this Mac via the available docker_* tools. \
    If that status reports an external engine or changed selection, stop and ask the user to choose a built-in engine. \
    Do not substitute shell commands or another Docker context. \
    Check docker_engine_status first, even if a previous turn said Docker was unavailable. If stopped, use \
    docker_engine_start only if offered and permitted. In manual mode ask the user to start it in Containers. Check docker_containers before creating anything. For a new container \
    use docker_images, docker_pull only if needed, then docker_run. Verify with docker_containers and docker_logs. \
    Use docker_diagnose for health and exit reasons. For local projects prefer docker_compose or docker_build \
    when available. Use named volumes and user networks, and never put secrets in tool arguments. \
    Do not probe for a CLI, switch contexts, install another engine or bypass an unavailable or denied tool. \
    These tools target this Mac, never an SSH host or a project sandbox. Respect an explicitly chosen target.
    """

    /// The note for `tools`, the AI Studio tools the agent has; `external` when they come to the agent's own program
    /// as an MCP server.
    static func note(tools: [any AgentKit.Tool], external: Bool) -> String {
        var groups: [(title: String, names: [String])] = []
        func add(_ title: String, _ name: String) {
            if let index = groups.firstIndex(where: { $0.title == title }) { groups[index].names.append(name) } else { groups.append((title, [name])) }
        }
        for tool in tools {
            let name = tool.spec.name
            if let server = (tool as? MCPTool)?.server {
                add("The project's MCP server “\(server)”" + (what(server: server, tool: name).map { " — " + $0 } ?? ""), name)
            } else if let title = builtIn(name) {
                add(title, name)
            }
        }
        var text = """
        About AI Studio: you work inside AI Studio, a macOS app where agents take a project's tasks and the user follows \
        and approves their work. The project is set up there with what it uses — its databases, Kubernetes clusters, \
        secrets, containers, trackers, browsers and devices — and AI Studio gives you tools for them\
        \(external ? " (its MCP server “\(StudioToolsServer.name)”)" : ""), with the connections and permissions the user chose. \
        Use them first: don't look for or install docker, kubectl, helm, psql, mysql, mongosh, redis-cli, vault, gh, glab \
        or the like on the machine, and don't go after credentials or kubeconfigs to do what a tool here does. When AI \
        Studio has no tool for something the task needs, say so and ask, instead of setting one up.
        """
        if external, tools.contains(where: { $0.spec.name == "docker_engine_status" }) {
            text += "\n" + containers
        }
        // Measured on a task of 155 steps: files read through the shell and rewritten by Python scripts were 60% of what
        // its steps read again (the user, 2026-12-14).
        text += external
            ? "\nKeep the conversation small: every line in it is read again at every later step. Read files with your Read tool — the lines you need of a long one — and change them with Edit, not with cat, sed or scripts that rewrite them; hand wide searches and reading through many files to an Explore subagent, which brings back only what it found."
            : "\nKeep the conversation small: every line in it is read again at every later step. Read the lines you need of a long file, and change files with the edit tool, not with scripts that rewrite them."
        if !groups.isEmpty {
            text += "\nAI Studio's tools you have here:\n" + groups.map { group in
                if group.names.count > 12, group.title.hasPrefix("The project's MCP server") {
                    return "- \(group.title) (\(group.names.count) tools, see the tool catalog)"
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
            ("docker_", "Containers in AI Studio's own container engine — use these, not the docker command"),
            ("browser_", "A browser AI Studio opens for you"),
            ("android_", "Android emulators"), ("device", "Devices and simulators"), ("simulator", "Devices and simulators"),
            ("run_", "The project's run configurations"), ("debug_", "The debugger"), ("start_debugging", "The debugger"),
            ("find_symbol", "The code graph, from the language servers"), ("find_references", "The code graph, from the language servers"),
            ("code_outline", "The code graph, from the language servers"),
            ("schedule_server_job", "Jobs on the project's servers"), ("remember", "Your memory"), ("forget", "Your memory"),
            ("hand_off", "The project's other agents — pass the task on and ask them with these, never through Orca or other tools"),
            ("ask_agent", "The project's other agents — pass the task on and ask them with these, never through Orca or other tools"),
        ]
        return groups.first { name.hasPrefix($0.0) }?.1
    }
}
