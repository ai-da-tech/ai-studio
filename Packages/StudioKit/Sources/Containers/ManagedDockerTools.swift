import AgentKit
import Foundation

extension DockerTools {
    /// Registration never probes or starts the VM. Only the explicit start tool may change its state.
    public func managedTools(start: @escaping @Sendable () async throws -> Void) -> [any Tool] {
        [Status(api: api), Start(api: api, start: start), Images(api: api), Pull(api: api), Run(api: api)] + tools
    }

    private struct Status: Tool {
        let api: DockerAPI
        let spec = ToolSpec(name: "docker_engine_status",
                            description: "First check for local container work. Tests AI Studio’s built-in Docker API on this Mac without starting it or using a CLI.",
                            risk: .read)

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            do {
                return ToolResult("AI Studio’s local Docker Engine is ready, version \(try await api.version()).")
            } catch {
                try Task.checkCancellation()
                return ToolResult("AI Studio’s Docker API is unavailable. Use docker_engine_start if permitted or open Containers in AI Studio. \(error.localizedDescription)", isError: true)
            }
        }
    }

    private struct Start: Tool {
        let api: DockerAPI
        let start: @Sendable () async throws -> Void
        let spec = ToolSpec(name: "docker_engine_start",
                            description: "Starts AI Studio’s Docker Engine on this Mac, creating its local VM on first use. Waits for the API without changing the terminal’s Docker context.",
                            risk: .write, alwaysAsks: true)

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            if let version = try? await api.version() {
                return ToolResult("AI Studio’s Docker Engine is already running, version \(version).")
            }
            try Task.checkCancellation()
            try await start()
            for attempt in 0...30 {
                try Task.checkCancellation()
                if let version = try? await api.version() {
                    return ToolResult("AI Studio’s Docker Engine is ready, version \(version). Continue with docker_containers.")
                }
                if attempt < 30 { try await Task.sleep(for: .seconds(1)) }
            }
            return ToolResult("AI Studio’s Docker API is still unavailable. Check Containers → Engine in AI Studio.", isError: true)
        }
    }

    private struct Images: Tool {
        let api: DockerAPI
        let spec = ToolSpec(name: "docker_images", description: "Lists images available for docker_run in AI Studio’s local engine.", risk: .read)

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            let images = try await api.images()
            let names = images.map { $0.tags.isEmpty ? $0.id : $0.tags.joined(separator: ", ") }
            return ToolResult(names.isEmpty ? "No local images." : names.joined(separator: "\n"))
        }
    }

    private static func image(_ arguments: JSONValue) throws -> String {
        guard let image = arguments["image"]?.stringValue, !image.isEmpty,
              !image.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw EngineError("Give an image reference such as redis:7.")
        }
        return image
    }

    private struct Pull: Tool {
        let api: DockerAPI
        let spec = ToolSpec(name: "docker_pull", description: "Downloads an image to AI Studio’s local engine from its registry. Check docker_images first.",
                            inputSchema: DockerTools.schema(["image": DockerTools.string("image", "Image reference including the tag.")], required: ["image"]),
                            risk: .external, alwaysAsks: true)

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            let image = try DockerTools.image(arguments)
            try await api.pull(image)
            return ToolResult("Downloaded \(image) to AI Studio’s engine.")
        }
    }

    private struct Run: Tool {
        let api: DockerAPI
        let spec = ToolSpec(name: "docker_run",
                            description: "Creates and starts a detached container from a local image on this Mac in AI Studio. No automatic pull or host mounts. For an existing container use docker_control.",
                            inputSchema: DockerTools.schema([
                                "image": DockerTools.string("image", "Local image from docker_images."),
                                "name": DockerTools.string("name", "Optional container name."),
                                "command": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                                    "description": .string("Optional argument vector replacing the image CMD.")]),
                                "ports": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                                  "description": .string("Optional TCP mappings host:container, e.g. 8080:80. Binds only to 127.0.0.1.")])
                            ], required: ["image"]), risk: .external, alwaysAsks: true)

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            guard let object = arguments.objectValue, Set(object.keys).isSubset(of: ["image", "name", "command", "ports"]) else {
                return ToolResult("Use image, name, command and ports only.", isError: true)
            }
            var run = DockerRun(image: try DockerTools.image(arguments))
            if let value = arguments["name"] {
                guard let name = value.stringValue, name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_.-]+/) != nil else {
                    return ToolResult("Omit name or give at least two characters. Start with a letter or digit and use ASCII letters, digits, _, . or -.", isError: true)
                }
                run.name = name
            }
            run.loopbackOnly = true
            run.command = try strings(arguments["command"])
            var hosts = Set<UInt16>()
            for pair in try strings(arguments["ports"]) {
                let parts = pair.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2, let host = UInt16(parts[0]), host > 0,
                      let container = UInt16(parts[1]), container > 0 else {
                    return ToolResult("Expected TCP ports as host:container, each in 1...65535.", isError: true)
                }
                guard hosts.insert(host).inserted else {
                    return ToolResult("Host port \(host) is mapped more than once.", isError: true)
                }
                run.ports.append(DockerPort(host: Int(host), container: Int(container)))
            }
            let id = try await api.run(run)
            return ToolResult("Started \(id) in AI Studio. Verify its state with docker_containers and inspect docker_logs.")
        }

        private func strings(_ value: JSONValue?) throws -> [String] {
            guard let value, value != .null else { return [] }
            guard let items = value.arrayValue, items.allSatisfy({ $0.stringValue != nil }) else {
                throw EngineError("Expected an array of strings.")
            }
            return items.compactMap(\.stringValue)
        }
    }
}
