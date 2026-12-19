import AgentKit
import Foundation

extension DockerTools {
    /// Only local projects can offer their directory as a build context.
    public func projectTools(directory: URL, socket: URL, compose: URL?, buildx: URL?) -> [any Tool] {
        var tools: [any Tool] = []
        if let compose { tools.append(Project(directory: directory, socket: socket, program: compose, build: false)) }
        if let buildx { tools.append(Project(directory: directory, socket: socket, program: buildx, build: true)) }
        return tools
    }

    private struct Project: Tool {
        let directory: URL
        let socket: URL
        let program: URL
        let build: Bool
        var spec: ToolSpec {
            let file = DockerTools.string("file", "Optional relative project file.")
            if build {
                return ToolSpec(name: "docker_build", description: "Build and load an image using the local project as context and its Dockerfile. Executes build steps.",
                                inputSchema: DockerTools.schema(["file": file, "tag": DockerTools.string("tag", "Local image tag")], required: ["tag"]),
                                risk: .external, alwaysAsks: true)
            }
            return ToolSpec(name: "docker_compose", description: "Run the local project's Compose file. Services may mount host paths, expose ports and run code. Down keeps named volumes.",
                            inputSchema: DockerTools.schema(["file": file, "action": DockerTools.string("action", "up, down, start, stop, restart, build, pull, ps or logs"),
                                                            "service": DockerTools.string("service", "Optional single service except for down")], required: ["action"]),
                            risk: .external, alwaysAsks: true)
        }

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            let root = directory.standardizedFileURL.resolvingSymlinksInPath()
            guard root.path != "/" else { throw EngineError("Select a project folder.") }
            let defaults = build ? ["Dockerfile"] : ["compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml"]
            let file: String
            if let value = arguments["file"] {
                guard let path = value.stringValue, !path.hasPrefix("/"), !path.utf8.contains(0) else { throw EngineError("Expected a relative file.") }
                file = path
            } else {
                file = defaults.first { FileManager.default.fileExists(atPath: root.appending(path: $0).path) } ?? defaults[0]
            }
            let url = root.appending(path: file).standardizedFileURL.resolvingSymlinksInPath()
            guard url.path.hasPrefix(root.path + "/"), try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw EngineError("Choose a file inside the local project.")
            }
            let path = url.path(percentEncoded: false)
            var args: [String]
            if build {
                guard let tag = arguments["tag"]?.stringValue, tag.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_.\/:\-]*/) != nil else {
                    throw EngineError("Expected an image tag.")
                }
                args = ["build", "--builder", "default", "--load", "--progress=plain", "-t", tag, "-f", path, "."]
            } else {
                guard let action = arguments["action"]?.stringValue,
                      ["up", "down", "start", "stop", "restart", "build", "pull", "ps", "logs"].contains(action) else { throw EngineError("Unknown Compose action.") }
                args = ["-f", path, action]
                if action == "up" { args.append("-d") }
                if action == "logs" { args += ["--tail", "100"] }
                if let service = arguments["service"] {
                    guard action != "down" else { throw EngineError("Down affects the whole project. Use stop for a service.") }
                    args.append(try DockerTools.resourceName(service))
                }
            }
            let env = ["DOCKER_HOST": "unix://" + socket.path(percentEncoded: false), "HOME": NSHomeDirectory(),
                       "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "COMPOSE_ANSI": "never"]
            let report = ToolProgress.report
            let result = try await ProcessCommandRunner(directory: root, inheritEnvironment: false)
                .run(program, args, environment: env) { report?($0 + "\n") }
            try Task.checkCancellation()
            return ToolResult("[exit \(result.status)]\n" + result.output.suffix(16000), isError: result.status != 0)
        }
    }
}
