import AgentKit
import Foundation

extension DockerTools {
    private static let readyGuidance = """
    Use only the selected built-in engine on this Mac for local containers. Never substitute a CLI, another \
    context, an SSH host or a sandbox. Respect the requested target. Check docker_containers before creating \
    anything. Prefer docker_compose or docker_build for local projects when available. For a new container \
    check docker_images, use docker_pull only if needed, then docker_run. Verify with docker_containers and \
    docker_logs. Use docker_diagnose for health and exit reasons. Use named volumes and user networks. \
    Never put secrets in tool arguments or bypass a denied operation.
    """

    /// Registration never probes or starts the VM. Only the explicit start tool may change its state.
    public func managedTools(engineName: String = "default", allowsStart: Bool = true, start: @escaping @Sendable () async throws -> Void) -> [any Tool] {
        var managed: [any Tool] = [Status(api: api, engineName: engineName, allowsStart: allowsStart)]
        if allowsStart { managed.append(Start(api: api, start: start, engineName: engineName)) }
        return managed + [Images(api: api), Pull(api: api), Run(api: api)] + tools + resourceTools
    }

    private struct Status: Tool {
        let api: DockerAPI
        let engineName: String
        let allowsStart: Bool
        var spec: ToolSpec { ToolSpec(name: "docker_engine_status",
                            description: "Check first for container-dependent operations, including isolation and recovery tests. Skip unrelated native tests, builds and releases. Read-only, no startup. Target: \(engineName).",
                            risk: .read) }

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            do {
                return ToolResult("AI Studio’s local Docker Engine (\(engineName)) is ready, version \(try await api.probe()).\n" + DockerTools.readyGuidance)
            } catch {
                try Task.checkCancellation()
                if !allowsStart {
                    return ToolResult("AI Studio’s Docker API (\(engineName)) is unavailable. Manual startup is enabled. Only if the requested operation requires local containers, ask the user to start it in Containers. Otherwise continue without Docker. Do not start it through the shell or switch engines.", isError: true)
                }
                return ToolResult("AI Studio’s Docker API (\(engineName)) is unavailable. Only for required local container work, use docker_engine_start if permitted. Otherwise continue without Docker. Never substitute a CLI or switch engines. \(error.localizedDescription)", isError: true)
            }
        }
    }

    private struct Start: Tool {
        let api: DockerAPI
        let start: @Sendable () async throws -> Void
        let engineName: String
        var spec: ToolSpec { ToolSpec(name: "docker_engine_start",
                            description: "Request one-time approval to start AI Studio’s \(engineName) engine, creating its VM on first use. Leaves automatic startup and terminal context unchanged.",
                            risk: .write, alwaysAsks: true) }

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            if let version = try? await api.probe() {
                return ToolResult("AI Studio’s Docker Engine is already running, version \(version).\n" + DockerTools.readyGuidance)
            }
            try Task.checkCancellation()
            try await start()
            let deadline = ContinuousClock.now + .seconds(30)
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                if let version = try? await api.probe(until: deadline) {
            return ToolResult("AI Studio’s Docker Engine is ready, version \(version).\n" + DockerTools.readyGuidance)
                }
                try await Task.sleep(until: min(deadline, .now + .seconds(1)), clock: .continuous)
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
                                "environment": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                                        "description": .string("Non-secret KEY=value entries only. Arguments appear in chat.")]),
                                "network": DockerTools.string("network", "Optional existing user-defined network."),
                                "volumes": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                                    "description": .string("Existing named volumes as name:/destination. No host paths.")]),
                                "command": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                                    "description": .string("Optional argument vector replacing the image CMD.")]),
                                "ports": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                                  "description": .string("Optional TCP mappings host:container, e.g. 8080:80. Binds only to 127.0.0.1.")])
                            ], required: ["image"]), risk: .external, alwaysAsks: true)

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            guard let object = arguments.objectValue, Set(object.keys).isSubset(of: ["image", "name", "command", "ports", "environment", "network", "volumes"]) else {
                return ToolResult("Unsupported docker_run option.", isError: true)
            }
            var run = DockerRun(image: try DockerTools.image(arguments))
            if let value = arguments["name"] {
                guard let name = value.stringValue, name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_.-]+/) != nil else {
                    return ToolResult("Omit name or give at least two characters. Start with a letter or digit and use ASCII letters, digits, _, . or -.", isError: true)
                }
                run.name = name
            }
            var keys = Set<String>()
            for entry in try strings(arguments["environment"]) {
                guard let separator = entry.firstIndex(of: "="), !entry.utf8.contains(0),
                      entry[..<separator].wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil,
                      keys.insert(String(entry[..<separator])).inserted else {
                    throw EngineError("Expected distinct KEY=value entries.")
                }
                run.environment.append(entry)
            }
            if let network = arguments["network"] {
                let name = try DockerTools.resourceName(network)
                guard !["host", "none", "bridge"].contains(name) else { throw EngineError("Choose a user-defined network.") }
                run.network = name
            }
            for binding in try strings(arguments["volumes"]) {
                let parts = binding.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2, parts[1].hasPrefix("/"), parts[1].count > 1 else { throw EngineError("Expected volume:/path.") }
                let volume = try DockerTools.resourceName(.string(String(parts[0])))
                run.mounts.append((volume, String(parts[1])))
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
            if !run.mounts.isEmpty {
                let names = Set(try await api.volumes().map(\.name))
                guard run.mounts.allSatisfy({ names.contains($0.source) }) else { throw EngineError("Create the named volume first.") }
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

extension DockerAPI {
    func probe(until deadline: ContinuousClock.Instant = .now + .seconds(2)) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await self.version() }
            group.addTask {
                try await Task.sleep(until: min(deadline, .now + .seconds(2)), clock: .continuous)
                throw EngineError("Docker did not respond.", timedOut: true)
            }
            defer { group.cancelAll() }
            guard let version = try await group.next() else { throw CancellationError() }
            return version
        }
    }
}
