import AgentKit
import Foundation

extension DockerTools {
    var resourceTools: [any Tool] {
        [Diagnostics(api: api), Resources(api: api, volume: true), Resources(api: api, volume: false),
         Change(api: api, volume: true), Change(api: api, volume: false)]
    }

    static func resourceName(_ value: JSONValue?) throws -> String {
        guard let name = value?.stringValue, name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_.-]*/) != nil else {
            throw EngineError("Expected a resource name without a path.")
        }
        return name
    }

    private struct Diagnostics: Tool {
        let api: DockerAPI
        let spec = ToolSpec(name: "docker_diagnose", description: "Check state, health, exit reason and restarts without exposing environment values.",
                            inputSchema: DockerTools.schema(["container": DockerTools.string("container", "Name or ID")], required: ["container"]), risk: .read)
        func call(_ arguments: JSONValue) async throws -> ToolResult {
            let name = try DockerTools.resourceName(arguments["container"])
            guard let info = try await api.json("GET", "/containers/\(name)/json") as? [String: Any],
                  let state = info["State"] as? [String: Any] else { throw EngineError("Missing container state.") }
            var report = state.filter { ["Status", "ExitCode", "Error", "OOMKilled", "FinishedAt", "StartedAt"].contains($0.key) }
            report["Health"] = (state["Health"] as? [String: Any])?["Status"]
            report["RestartCount"] = info["RestartCount"]
            return ToolResult(String(decoding: try JSONSerialization.data(withJSONObject: report, options: .sortedKeys), as: UTF8.self))
        }
    }

    private struct Resources: Tool {
        let api: DockerAPI
        let volume: Bool
        var spec: ToolSpec {
            ToolSpec(name: volume ? "docker_volumes" : "docker_networks",
                     description: volume ? "List local Docker volumes." : "List Docker networks.", risk: .read)
        }
        func call(_ arguments: JSONValue) async throws -> ToolResult {
            let names: [String]
            if volume {
                names = try await api.volumes().map(\.name)
            } else {
                let networks = try await api.json("GET", "/networks") as? [[String: Any]] ?? []
                names = networks.compactMap { $0["Name"] as? String }
            }
            return ToolResult(names.isEmpty ? "None." : names.sorted().joined(separator: "\n"))
        }
    }

    private struct Change: Tool {
        let api: DockerAPI
        let volume: Bool
        var spec: ToolSpec {
            let actions = volume ? "create or remove" : "create, remove, connect or disconnect"
            var fields = ["action": DockerTools.string("action", actions), "name": DockerTools.string("name", "Resource name")]
            if !volume { fields["container"] = DockerTools.string("container", "Required for connect and disconnect") }
            return ToolSpec(name: volume ? "docker_volume" : "docker_network",
                            description: volume ? "Create or permanently remove a named Docker volume and its data." : "Manage a user-defined network and its container connections.",
                            inputSchema: DockerTools.schema(fields, required: ["action", "name"]), risk: .write, alwaysAsks: true)
        }
        func call(_ arguments: JSONValue) async throws -> ToolResult {
            let name = try DockerTools.resourceName(arguments["name"])
            guard volume || !["host", "bridge", "none"].contains(name) else { throw EngineError("Choose a user-defined network.") }
            let path = volume ? "/volumes" : "/networks"
            switch arguments["action"]?.stringValue {
            case "create":
                _ = try await api.call("POST", path + "/create", body: JSONEncoder().encode(["Name": name]))
            case "remove":
                _ = try await api.call("DELETE", path + "/" + name)
            case let action? where !volume && ["connect", "disconnect"].contains(action):
                let container = try DockerTools.resourceName(arguments["container"])
                _ = try await api.call("POST", path + "/" + name + "/" + action, body: JSONEncoder().encode(["Container": container]))
            default: throw EngineError("Unknown resource action.")
            }
            return ToolResult("Updated \(name).")
        }
    }
}
