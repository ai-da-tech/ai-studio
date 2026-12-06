import AgentKit
import Foundation

/// Agents' tools for the Docker Engine AI Studio runs: what containers there are, their logs, starting and
/// stopping them, and running a command inside one. Looking is `read`; starting and stopping change this Mac and
/// are `write`; removing a container and running commands in one ask every time, as the shell does.
public struct DockerTools: Sendable {
    let api: DockerAPI

    public init(api: DockerAPI) { self.api = api }

    public var tools: [any Tool] { [Containers(api: api), Logs(api: api), Control(api: api), Exec(api: api)] }

    static func string(_ name: String, _ description: String) -> JSONValue {
        .object(["type": .string("string"), "description": .string(description)])
    }

    static func schema(_ properties: [String: JSONValue], required: [String]) -> JSONValue {
        .object(["type": .string("object"), "properties": .object(properties), "required": .array(required.map { .string($0) })])
    }

    struct Containers: Tool {
        let api: DockerAPI
        var spec: ToolSpec {
            ToolSpec(
                name: "docker_containers",
                description: "Lists the containers of the Docker Engine on this Mac (AI Studio's), running or not: name, image, state, status, compose project and service, published ports (host→container).",
                risk: .read
            )
        }

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            let containers = try await api.containers()
            guard !containers.isEmpty else { return ToolResult("No containers.") }
            return ToolResult(containers.map { container in
                var line = "\(container.name) — \(container.image) — \(container.state) (\(container.status))"
                if let project = container.project { line += " — compose \(project)/\(container.service ?? "?")" }
                if !container.ports.isEmpty { line += " — ports \(container.ports.joined(separator: ", "))" }
                return line
            }.joined(separator: "\n"))
        }
    }

    struct Logs: Tool {
        let api: DockerAPI
        var spec: ToolSpec {
            ToolSpec(
                name: "docker_logs",
                description: "A container's last lines of output, stdout and stderr together, to see why it failed or what it does.",
                inputSchema: DockerTools.schema([
                    "container": DockerTools.string("container", "The container's name or id."),
                    "lines": .object(["type": .string("integer"), "description": .string("How many of the last lines; 200 by default, at most 2000.")]),
                ], required: ["container"]),
                risk: .read
            )
        }

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            guard let container = arguments["container"]?.stringValue, !container.isEmpty else { return ToolResult("Name the container.", isError: true) }
            let lines = min(max(arguments["lines"]?.intValue ?? 200, 1), 2000)
            let text = try await api.logs(container, tail: lines)
            return ToolResult(text.isEmpty ? "No output." : text)
        }
    }

    struct Control: Tool {
        let api: DockerAPI
        var spec: ToolSpec {
            ToolSpec(
                name: "docker_control",
                description: "Starts, stops or restarts a container, or removes one (with its anonymous volumes kept). Removing asks the user every time.",
                inputSchema: DockerTools.schema([
                    "container": DockerTools.string("container", "The container's name or id."),
                    "action": .object(["type": .string("string"), "enum": .array(["start", "stop", "restart", "remove"].map { .string($0) })]),
                ], required: ["container", "action"]),
                risk: .write
            )
        }

        func spec(for arguments: JSONValue) -> ToolSpec {
            guard arguments["action"]?.stringValue == "remove" else { return spec }
            return ToolSpec(name: spec.name, description: spec.description, inputSchema: spec.inputSchema, risk: .write, alwaysAsks: true)
        }

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            guard let container = arguments["container"]?.stringValue, !container.isEmpty else { return ToolResult("Name the container.", isError: true) }
            switch arguments["action"]?.stringValue {
            case "start": try await api.start(container)
            case "stop": try await api.stop(container)
            case "restart": try await api.restart(container)
            case "remove": try await api.removeContainer(container)
            default: return ToolResult("The action is start, stop, restart or remove.", isError: true)
            }
            return ToolResult("Done: \(arguments["action"]?.stringValue ?? "") \(container).")
        }
    }

    struct Exec: Tool {
        let api: DockerAPI
        var spec: ToolSpec {
            ToolSpec(
                name: "docker_exec",
                description: "Runs a shell command inside a running container (sh -c), as docker exec does, and returns its output and exit code. For short commands: checking files, a database's CLI, a migration. Asks the user every time.",
                inputSchema: DockerTools.schema([
                    "container": DockerTools.string("container", "The container's name or id."),
                    "command": DockerTools.string("command", "The command, run by sh -c."),
                    "workdir": DockerTools.string("workdir", "The folder inside the container to run it in; the image's own by default."),
                ], required: ["container", "command"]),
                risk: .external,
                alwaysAsks: true
            )
        }

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            guard let container = arguments["container"]?.stringValue, !container.isEmpty else { return ToolResult("Name the container.", isError: true) }
            guard let command = arguments["command"]?.stringValue, !command.isEmpty else { return ToolResult("Give the command.", isError: true) }
            let (output, code) = try await api.exec(container, command: command, workingDirectory: arguments["workdir"]?.stringValue)
            let limited = output.count > 60_000 ? "…\n" + String(output.suffix(60_000)) : output
            return ToolResult("\(limited)\(limited.hasSuffix("\n") || limited.isEmpty ? "" : "\n")[exit code \(code.map(String.init) ?? "unknown")]", isError: (code ?? 0) != 0)
        }
    }
}
