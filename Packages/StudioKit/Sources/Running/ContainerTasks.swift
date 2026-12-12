import Foundation

/// A container to build and run, kept the way VS Code's container tools keep it: a `docker-build` and a
/// `docker-run` task in `.vscode/tasks.json`, the run depending on the build — so the same file runs in VS Code.
/// The CPU to build and run for goes into both tasks' `customOptions` as `--platform`, since VS Code's own
/// `platform` names a language (`node`, `netcore`), not a CPU.
public struct ContainerRun: Hashable, Sendable {
    public struct Port: Hashable, Sendable {
        public var host: Int?
        public var container: Int
        public var udp: Bool
        public init(host: Int?, container: Int, udp: Bool = false) { self.host = host; self.container = container; self.udp = udp }
    }

    public struct Volume: Hashable, Sendable {
        public var local: String
        public var container: String
        public var readOnly: Bool
        public init(local: String, container: String, readOnly: Bool = false) { self.local = local; self.container = container; self.readOnly = readOnly }
    }

    public struct Host: Hashable, Sendable {
        public var name: String
        public var ip: String
        public init(name: String, ip: String) { self.name = name; self.ip = ip }
    }

    /// The run task's label — the name in the Run menu; the build task is "<label>: build".
    public var label: String
    /// Build from a Dockerfile first; false runs `image` as it is.
    public var builds = true
    /// Paths as written in the file: relative to the workspace, or with `${workspaceFolder}`.
    public var dockerfile = "Dockerfile"
    public var context = "."
    public var buildArgs: [String: String] = [:]
    public var target = ""
    /// The image's name: the build tags it so, the run starts it.
    public var image = ""
    /// `linux/amd64`, `linux/arm64`, or empty for the engine's own.
    public var platform = ""
    public var containerName = ""
    public var ports: [Port] = []
    public var environment: [String: String] = [:]
    public var envFiles: [String] = []
    public var volumes: [Volume] = []
    public var extraHosts: [Host] = []
    public var network = ""
    public var command = ""
    public var remove = true
    /// `DOCKER_HOST` for both tasks — another engine than the one `docker` uses in Terminal; empty for that one.
    public var dockerHost = ""
    /// Options of the run task this editor doesn't show, kept as they were.
    public var runOptions = ""
    public var buildOptions = ""
    /// Tasks to start first, by label — other containers, a compose service — besides its own build. A container
    /// among them starts in the background and is waited for until its ports answer.
    public var dependsOn: [String] = []
    /// Debugging a Go program in the container with Delve; nil for none.
    public var debug: Debug?

    /// A debugger in the container: the language's, the program it starts, where its sources are on this Mac and
    /// in the image (for the debugger to map one to the other), and the port it listens on.
    public struct Debug: Hashable, Sendable {
        public struct Source: Hashable, Sendable {
            public var local: String
            public var remote: String
            public init(local: String, remote: String) { self.local = local; self.remote = remote }
        }

        /// The language and its debugger: Delve, debugpy, Node's inspector, netcoredbg.
        public enum Language: String, Hashable, Sendable, CaseIterable {
            case go, python, node, dotnet

            /// The port its debugger listens on unless told otherwise, as VS Code's guides have it.
            public var standardPort: Int {
                switch self {
                case .go: 2345
                case .python: 5678
                case .node: 9229
                case .dotnet: 4711
                }
            }

            /// Whether an amd64 program needs a real x86_64 machine to stop at breakpoints: Delve's and .NET's
            /// don't work under Rosetta; debugpy and Node's inspector do.
            public var needsX86Machine: Bool { self == .go || self == .dotnet }

            /// Whether this Mac's processor has SME but not SVE (Apple M4 and later): arm64 Linux then puts an SVE
            /// record in a signal's frame, and .NET 9's runtime, reading it under a debugger, runs an SVE instruction
            /// the processor hasn't and ends (SIGILL in `rdvl`); .NET 8 and 10 don't. Checked on an M4 Pro, 2026-12-12.
            public static var cpuHasSMEWithoutSVE: Bool {
                func has(_ name: String) -> Bool {
                    var value: Int32 = 0
                    var size = MemoryLayout<Int32>.size
                    return sysctlbyname(name, &value, &size, nil, 0) == 0 && value != 0
                }
                return has("hw.optional.arm.FEAT_SME") && !has("hw.optional.arm.FEAT_SVE")
            }

            /// The launch.json configuration type that attaches to it.
            var launchType: String {
                switch self {
                case .go: "go"
                case .python: "debugpy"
                case .node: "node"
                case .dotnet: "coreclr"
                }
            }

            init?(launchType: String) {
                switch launchType {
                case "go": self = .go
                case "debugpy", "python": self = .python
                case "node", "pwa-node": self = .node
                case "coreclr": self = .dotnet
                default: return nil
                }
            }
        }

        public var language: Language
        /// What the debugger starts: Go's program, Python's script or `-m module` and its arguments, Node's
        /// script and arguments, .NET's assembly (`/app/App.dll`).
        public var program: String
        public var sources: [Source]
        public var port: Int
        /// `DOCKER_HOST` of the engine it is debugged on, when not the run's own: an amd64 program goes to an
        /// x86_64 machine, as under Rosetta Delve's and .NET's breakpoints are passed by.
        public var dockerHost: String
        public init(language: Language = .go, program: String, sources: [Source], port: Int? = nil, dockerHost: String = "") {
            self.language = language; self.program = program; self.sources = sources
            self.port = port ?? language.standardPort; self.dockerHost = dockerHost
        }
    }

    public var debugLabel: String { "\(label): debug" }
    var debugContainerLabel: String { "\(label): debug container" }
    var delveLabel: String { "\(label): delve" }
    /// The task that gets the debugger onto this Mac, for the container to mount: Delve's keeps its old label.
    func debuggerLabel(_ language: Debug.Language) -> String { language == .go ? delveLabel : "\(label): debugger" }
    /// Every label a run's tasks may have, for replacing and removing them.
    static func taskLabels(_ label: String) -> [String] {
        [label] + [": build", ": debug", ": debug container", ": delve", ": debugger", ": debug build"].map { label + $0 }
    }
    var debugBuildLabel: String { "\(label): debug build" }
    /// The launch.json configuration that debugs it.
    public var debugName: String { "\(label) (debug)" }

    /// Where the debug tasks keep Delve, a build for each Linux CPU, made the first time a debug run needs it.
    public static let delveFolder = URL.homeDirectory.appending(path: ".ai-studio/delve")
    /// Where they keep the other debuggers: debugpy (one for every CPU) and netcoredbg (a build for each).
    public static let debuggersFolder = URL.homeDirectory.appending(path: ".ai-studio/debuggers")

    /// What a language's debugger is kept as on this Mac, by CPU where it has a build for each: the file whose
    /// date says when it came, and the folder removed to get it again.
    static func kept(_ language: Debug.Language, delve: URL, debuggers: URL) -> [(name: String, file: URL, folder: URL)] {
        switch language {
        case .go:
            return ["arm64", "amd64"].map { ("linux-\($0)", delve.appending(path: "linux-\($0)/dlv"), delve.appending(path: "linux-\($0)")) }
        case .python:
            return [("debugpy", debuggers.appending(path: "debugpy/debugpy/__main__.py"), debuggers.appending(path: "debugpy"))]
        case .dotnet:
            let folder = debuggers.appending(path: "netcoredbg-\(NetCoreDbgRelease.containerVersion)")
            return ["arm64", "amd64"].map { ("linux-\($0)", folder.appending(path: "linux-\($0)/netcoredbg/netcoredbg"), folder.appending(path: "linux-\($0)")) }
        case .node:
            return []
        }
    }

    /// The language's debugger builds kept, with when each came.
    public static func debuggerBuilds(_ language: Debug.Language, delve: URL = delveFolder, debuggers: URL = debuggersFolder) -> [(name: String, made: Date)] {
        kept(language, delve: delve, debuggers: debuggers).compactMap { item in
            guard let made = (try? FileManager.default.attributesOfItem(atPath: item.file.path(percentEncoded: false)))?[.modificationDate] as? Date else { return nil }
            return (item.name, made)
        }
    }

    /// Removes the language's debugger builds, so the next debug run gets the latest.
    public static func removeDebuggerBuilds(_ language: Debug.Language, delve: URL = delveFolder, debuggers: URL = debuggersFolder) throws {
        for item in kept(language, delve: delve, debuggers: debuggers) where FileManager.default.fileExists(atPath: item.folder.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: item.folder)
        }
    }
    var debugContainerName: String { (containerName.isEmpty ? label : containerName) + "-debug" }


    public init(label: String) { self.label = label }

    public var buildLabel: String { "\(label): build" }

    // MARK: Reading

    /// The container runs of a `tasks.json`: each `docker-run` task, with the `docker-build` it depends on.
    public static func all(in text: String, launch: String? = nil) -> [ContainerRun] {
        let tasks = taskList(text)
        let configurations = launch.map(LaunchFile.configurations) ?? []
        let builds = Dictionary(tasks.compactMap { task -> (String, [String: Any])? in
            guard task["type"] as? String == "docker-build", let label = task["label"] as? String else { return nil }
            return (label, task)
        }, uniquingKeysWith: { first, _ in first })
        return tasks.compactMap { task in
            guard task["type"] as? String == "docker-run", let label = task["label"] as? String else { return nil }
            guard !label.hasSuffix(": debug container") else { return nil }
            let build = dependencies(task).lazy.compactMap { builds[$0] }.first
            var run = ContainerRun(run: task, build: build, label: label)
            let helpers = [run.delveLabel, "\(label): debugger"]
            run.dependsOn.removeAll { helpers.contains($0) }
            if let container = tasks.first(where: { $0["label"] as? String == run.debugContainerLabel }),
               let options = container["dockerRun"] as? [String: Any] {
                let launch = configurations.first { $0["name"] as? String == run.debugName }
                let language = (launch?["type"] as? String).flatMap(Debug.Language.init(launchType:)) ?? .go
                let host = ((container["options"] as? [String: Any])?["env"] as? [String: Any])?["DOCKER_HOST"] as? String ?? ""
                if let program = debugProgram(language, command: options["command"] as? String ?? "", launch: launch) {
                    run.debug = Debug(language: language, program: program, sources: debugSources(language, launch: launch),
                                      port: number(launch?["port"]) ?? number((launch?["connect"] as? [String: Any])?["port"])
                                        ?? number(launch?["debugServer"]) ?? language.standardPort,
                                      dockerHost: host == run.dockerHost ? "" : host)
                }
            }
            return run
        }
    }

    /// The program a debug container starts, out of its command or (for .NET) its launch configuration.
    static func debugProgram(_ language: Debug.Language, command: String, launch: [String: Any]?) -> String? {
        switch language {
        case .go: command.range(of: " --continue ").map { String(command[$0.upperBound...]) }
        case .python: command.range(of: " --wait-for-client ").map { String(command[$0.upperBound...]) }
        case .node: command.range(of: "--inspect-brk=").flatMap { found in
            command[found.upperBound...].firstIndex(of: " ").map { String(command[command.index(after: $0)...]) } }
        case .dotnet: launch?["program"] as? String
        }
    }

    /// Where the sources are, as the launch configuration maps them for its debugger.
    static func debugSources(_ language: Debug.Language, launch: [String: Any]?) -> [Debug.Source] {
        switch language {
        case .go:
            return (launch?["substitutePath"] as? [[String: Any]] ?? []).compactMap { map in
                guard let from = map["from"] as? String, let to = map["to"] as? String else { return nil }
                return Debug.Source(local: from, remote: to)
            }
        case .python:
            return (launch?["pathMappings"] as? [[String: Any]] ?? []).compactMap { map in
                guard let local = map["localRoot"] as? String, let remote = map["remoteRoot"] as? String else { return nil }
                return Debug.Source(local: local, remote: remote)
            }
        case .node:
            guard let local = launch?["localRoot"] as? String, let remote = launch?["remoteRoot"] as? String else { return [] }
            return [Debug.Source(local: local, remote: remote)]
        case .dotnet:
            return (launch?["sourceFileMap"] as? [String: Any] ?? [:]).compactMap { remote, local in
                (local as? String).map { Debug.Source(local: $0, remote: remote) }
            }.sorted { $0.remote < $1.remote }
        }
    }

    init(run task: [String: Any], build: [String: Any]?, label: String) {
        self.label = label
        let run = task["dockerRun"] as? [String: Any] ?? [:]
        image = run["image"] as? String ?? ""
        containerName = run["containerName"] as? String ?? ""
        network = run["network"] as? String ?? ""
        command = run["command"] as? String ?? ""
        remove = run["remove"] as? Bool ?? false
        environment = Self.pairs(run["env"])
        envFiles = run["envFiles"] as? [String] ?? []
        ports = (run["ports"] as? [[String: Any]] ?? []).compactMap { port in
            guard let inside = Self.number(port["containerPort"]) else { return nil }
            return Port(host: Self.number(port["hostPort"]), container: inside, udp: port["protocol"] as? String == "udp")
        }
        volumes = (run["volumes"] as? [[String: Any]] ?? []).compactMap { volume in
            guard let local = volume["localPath"] as? String, let inside = volume["containerPath"] as? String else { return nil }
            return Volume(local: local, container: inside, readOnly: volume["permissions"] as? String == "ro")
        }
        extraHosts = (run["extraHosts"] as? [[String: Any]] ?? []).compactMap { host in
            guard let name = host["hostname"] as? String, let ip = host["ip"] as? String else { return nil }
            return Host(name: name, ip: ip)
        }
        (platform, runOptions) = Self.splitPlatform(run["customOptions"] as? String ?? "")
        dockerHost = ((task["options"] as? [String: Any])?["env"] as? [String: Any])?["DOCKER_HOST"] as? String ?? ""
        let buildName = build?["label"] as? String
        dependsOn = Self.dependencies(task).filter { $0 != buildName }
        if let build {
            builds = true
            let options = build["dockerBuild"] as? [String: Any] ?? [:]
            dockerfile = options["dockerfile"] as? String ?? "Dockerfile"
            context = options["context"] as? String ?? "."
            target = options["target"] as? String ?? ""
            buildArgs = Self.pairs(options["buildArgs"])
            let (built, rest) = Self.splitPlatform(options["customOptions"] as? String ?? "")
            buildOptions = rest
            if platform.isEmpty { platform = built }
            if image.isEmpty { image = options["tag"] as? String ?? "" }
        } else {
            builds = false
        }
    }

    // MARK: Writing

    /// The tasks this run is kept as: the build (when it builds) and the run.
    func tasks() -> [[String: Any]] {
        let platformOption = platform.isEmpty ? "" : "--platform \(platform)"
        func options(_ extra: String) -> String { [platformOption, extra].filter { !$0.isEmpty }.joined(separator: " ") }
        var env: [String: Any]? { dockerHost.isEmpty ? nil : ["env": ["DOCKER_HOST": dockerHost]] }
        var result: [[String: Any]] = []
        if let build = buildTask(env: env) { result.append(build) }
        var run: [String: Any] = ["image": image, "remove": remove]
        if !containerName.isEmpty { run["containerName"] = containerName }
        if !ports.isEmpty {
            run["ports"] = ports.map { port -> [String: Any] in
                var item: [String: Any] = ["containerPort": port.container]
                if let host = port.host { item["hostPort"] = host }
                if port.udp { item["protocol"] = "udp" }
                return item
            }
        }
        if !environment.isEmpty { run["env"] = environment }
        if !envFiles.isEmpty { run["envFiles"] = envFiles }
        if !volumes.isEmpty {
            run["volumes"] = volumes.map { ["localPath": $0.local, "containerPath": $0.container, "permissions": $0.readOnly ? "ro" : "rw"] }
        }
        if !extraHosts.isEmpty { run["extraHosts"] = extraHosts.map { ["hostname": $0.name, "ip": $0.ip] } }
        if !network.isEmpty { run["network"] = network }
        if !command.isEmpty { run["command"] = command }
        if !options(runOptions).isEmpty { run["customOptions"] = options(runOptions) }
        var task: [String: Any] = ["label": label, "type": "docker-run", "dockerRun": run]
        let first = (builds ? [buildLabel] : []) + dependsOn.filter { $0 != label && $0 != buildLabel }
        if !first.isEmpty { task["dependsOn"] = first }
        if let env { task["options"] = env }
        result.append(task)
        if let debug { result += debugTasks(debug, env: env) }
        return result
    }

    func buildTask(env: [String: Any]?) -> [String: Any]? {
        guard builds else { return nil }
        let platformOption = platform.isEmpty ? "" : "--platform \(platform)"
        let custom = [platformOption, buildOptions].filter { !$0.isEmpty }.joined(separator: " ")
        var build: [String: Any] = ["context": context, "dockerfile": dockerfile, "tag": image]
        if !buildArgs.isEmpty { build["buildArgs"] = buildArgs }
        if !target.isEmpty { build["target"] = target }
        if !custom.isEmpty { build["customOptions"] = custom }
        var task: [String: Any] = ["label": buildLabel, "type": "docker-build", "dockerBuild": build]
        if let env { task["options"] = env }
        return task
    }

    /// The debugger got onto this Mac if it isn't yet, the container started under it in the background, and a
    /// wait until it listens — the launch.json configuration's preLaunchTask, `debugLabel`.
    func debugTasks(_ debug: Debug, env runEnv: [String: Any]?) -> [[String: Any]] {
        // On an engine of its own, the image is built there too: each engine keeps its own images.
        let elsewhere = !debug.dockerHost.isEmpty && debug.dockerHost != dockerHost
        let env: [String: Any]? = elsewhere ? ["env": ["DOCKER_HOST": debug.dockerHost]] : runEnv
        let cpu = platform == "linux/amd64" ? "amd64" : "arm64"
        let tool = debuggerTask(debug.language, cpu: cpu, env: runEnv)
        var buildFirst = builds ? [buildLabel] : []
        var extra: [[String: Any]] = []
        if elsewhere && builds, let build = buildTask(env: nil) {
            var copy = build
            copy["label"] = debugBuildLabel
            copy["options"] = env
            extra.append(copy)
            buildFirst = [debugBuildLabel]
        }
        var run: [String: Any] = ["image": image, "remove": true, "containerName": debugContainerName]
        let published = ports.map { port -> [String: Any] in
            var item: [String: Any] = ["containerPort": port.container]
            if let host = port.host { item["hostPort"] = host }
            if port.udp { item["protocol"] = "udp" }
            return item
        } + [["containerPort": debug.port, "hostPort": debug.port]]
        run["ports"] = published
        if !environment.isEmpty { run["env"] = environment }
        if !envFiles.isEmpty { run["envFiles"] = envFiles }
        let mount: [[String: Any]] = switch debug.language {
        case .go: [["localPath": "${env:HOME}/.ai-studio/delve/linux-\(cpu)/dlv", "containerPath": "/dlv", "permissions": "ro"]]
        case .python: [["localPath": "${env:HOME}/.ai-studio/debuggers/debugpy", "containerPath": "/opt/ai-studio/debugpy", "permissions": "ro"]]
        case .dotnet: [["localPath": "${env:HOME}/.ai-studio/debuggers/netcoredbg-\(NetCoreDbgRelease.containerVersion)/linux-\(cpu)/netcoredbg",
                        "containerPath": "/opt/ai-studio/netcoredbg", "permissions": "ro"]]
        case .node: []
        }
        run["volumes"] = volumes.map { ["localPath": $0.local, "containerPath": $0.container, "permissions": $0.readOnly ? "ro" : "rw"] } + mount
        if !extraHosts.isEmpty { run["extraHosts"] = extraHosts.map { ["hostname": $0.name, "ip": $0.ip] } }
        if !network.isEmpty { run["network"] = network }
        let (entrypoint, command): (String, String) = switch debug.language {
        case .go: ("/dlv", "exec --headless --listen=:\(debug.port) --api-version=2 --accept-multiclient --continue \(debug.program)")
        // debugpy run as a folder, so the image's PYTHONPATH stays its own; the program waits for the debugger.
        case .python: ("python3", "/opt/ai-studio/debugpy/debugpy --listen 0.0.0.0:\(debug.port) --wait-for-client \(debug.program)")
        // Stopped before the first line until the debugger attaches, which then lets it go on.
        case .node: ("node", "--inspect-brk=0.0.0.0:\(debug.port) \(debug.program)")
        // netcoredbg serves the debugger, which tells it to start the program.
        case .dotnet: ("/opt/ai-studio/netcoredbg/netcoredbg", "--interpreter=vscode --server=\(debug.port)")
        }
        let tracing = debug.language == .go || debug.language == .dotnet ? "--cap-add SYS_PTRACE --security-opt seccomp=unconfined" : ""
        let options = ["-d", platform.isEmpty ? "" : "--platform \(platform)", tracing, "--entrypoint \(entrypoint)", runOptions]
        run["customOptions"] = options.filter { !$0.isEmpty }.joined(separator: " ")
        run["command"] = command
        var container: [String: Any] = ["label": debugContainerLabel, "type": "docker-run", "dockerRun": run,
                                        "dependsOn": buildFirst + (tool == nil ? [] : [debuggerLabel(debug.language)]) + dependsOn.filter { $0 != label }]
        if let env { container["options"] = env }
        var wait: [String: Any] = ["label": debugLabel, "type": "shell", "dependsOn": [debugContainerLabel],
                                   "command": waitForDebugger(debug)]
        if let env { wait["options"] = env }
        return extra + (tool.map { [$0] } ?? []) + [container, wait]
    }

    /// The task that gets the language's debugger onto this Mac once: Delve cross-compiled in the engine's own Go
    /// (fast even when the program runs on an emulated machine), debugpy's wheel for every CPU from PyPI, a pinned
    /// netcoredbg release checked against its SHA-256. Node's inspector comes with Node.
    func debuggerTask(_ language: Debug.Language, cpu: String, env: [String: Any]?) -> [String: Any]? {
        let command: String
        switch language {
        case .go:
            let folder = "$HOME/.ai-studio/delve/linux-\(cpu)"
            command = "test -x \"\(folder)/dlv\" || docker run --rm -e CGO_ENABLED=0 -e GOOS=linux -e GOARCH=\(cpu) -v \"$HOME/.ai-studio/delve:/out\" golang:1-alpine sh -c 'go install github.com/go-delve/delve/cmd/dlv@latest && mkdir -p /out/linux-\(cpu) && cp $(find /go/bin -name dlv -type f | head -n 1) /out/linux-\(cpu)/dlv'"
        case .python:
            command = "test -f \"$HOME/.ai-studio/debuggers/debugpy/debugpy/__main__.py\" || docker run --rm -v \"$HOME/.ai-studio/debuggers:/out\" python:3-alpine sh -c 'pip download -q --no-deps --only-binary=:all: --platform any -d /tmp/wheel debugpy && rm -rf /out/debugpy && mkdir -p /out/debugpy && python -m zipfile -e /tmp/wheel/debugpy-*.whl /out/debugpy'"
        case .dotnet:
            guard let archive = NetCoreDbgRelease.linux(cpu) else { return nil }
            let folder = "$HOME/.ai-studio/debuggers/netcoredbg-\(NetCoreDbgRelease.containerVersion)/linux-\(cpu)"
            let url = "https://github.com/Samsung/netcoredbg/releases/download/\(NetCoreDbgRelease.containerVersion)/\(archive.file)"
            command = "d=\"\(folder)\"; test -x \"$d/netcoredbg/netcoredbg\" || { mkdir -p \"$d\" && curl -fsSL \"\(url)\" -o \"$d.tar.gz\" && [ \"$(shasum -a 256 \"$d.tar.gz\" | cut -d' ' -f1)\" = \(archive.sha256) ] && tar -xzf \"$d.tar.gz\" -C \"$d\" && rm -f \"$d.tar.gz\"; } || { echo 'netcoredbg didn’t download or doesn’t match its SHA-256.' >&2; rm -rf \"$d\" \"$d.tar.gz\"; exit 1; }"
        case .node:
            return nil
        }
        var task: [String: Any] = ["label": debuggerLabel(language), "type": "shell", "command": command]
        if let env, language != .dotnet { task["options"] = env }
        return task
    }

    /// A wait until the debugger in the container listens: its line in the container's log where it writes one,
    /// else its port among the container's listening sockets — not a connection, which some take as the debugger's.
    func waitForDebugger(_ debug: Debug) -> String {
        let name = debugContainerName
        let check: String = switch debug.language {
        case .go: "docker logs \(name) 2>&1 | grep -q 'API server listening at'"
        case .node: "docker logs \(name) 2>&1 | grep -q 'Debugger listening on'"
        case .python, .dotnet: "docker exec \(name) cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | grep -qE ':\(String(format: "%04X", debug.port)) [0-9A-F]+:0000 0A'"
        }
        let debugger = switch debug.language {
        case .go: "Delve"
        case .python: "debugpy"
        case .node: "Node’s inspector"
        case .dotnet: "netcoredbg"
        }
        return "n=0; until \(check); do n=$((n+1)); [ $n -ge 120 ] && { docker logs \(name); exit 1; }; sleep 1; done; echo '\(debugger) listens on localhost:\(debug.port).'"
    }

    /// The launch.json configuration that attaches the debugger to the one in the container.
    public func debugConfiguration() -> [String: Any]? {
        guard let debug else { return nil }
        let sources = debug.sources.filter { !$0.local.isEmpty && !$0.remote.isEmpty }
        var configuration: [String: Any] = ["name": debugName, "type": debug.language.launchType, "preLaunchTask": debugLabel]
        switch debug.language {
        case .go:
            configuration.merge(["request": "attach", "mode": "remote", "host": "127.0.0.1", "port": debug.port]) { $1 }
            if !sources.isEmpty { configuration["substitutePath"] = sources.map { ["from": $0.local, "to": $0.remote] } }
        case .python:
            configuration.merge(["request": "attach", "connect": ["host": "127.0.0.1", "port": debug.port]]) { $1 }
            if !sources.isEmpty { configuration["pathMappings"] = sources.map { ["localRoot": $0.local, "remoteRoot": $0.remote] } }
        case .node:
            configuration.merge(["request": "attach", "address": "127.0.0.1", "port": debug.port, "continueOnAttach": true]) { $1 }
            if let source = sources.first { configuration["localRoot"] = source.local; configuration["remoteRoot"] = source.remote }
        case .dotnet:
            let folder = (debug.program as NSString).deletingLastPathComponent
            configuration.merge(["request": "launch", "program": debug.program, "cwd": folder.isEmpty ? "/" : folder, "debugServer": debug.port]) { $1 }
            if !sources.isEmpty { configuration["sourceFileMap"] = Dictionary(sources.map { ($0.remote, $0.local) }, uniquingKeysWith: { first, _ in first }) }
        }
        return configuration
    }

    /// `tasks.json` with this run in it: the tasks of `replacing` (its earlier label) or of this label taken
    /// out, this run's put where they were or at the end. Other tasks and settings stay; comments don't, since
    /// the file is written again as plain JSON.
    /// `composeServices` are compose services it depends on that `tasks.json` has no task for yet: each gets one.
    public func saved(into text: String?, replacing old: String? = nil, composeServices: [(label: String, file: String, service: String)] = []) throws -> String {
        var root: [String: Any] = ["version": "2.0.0", "tasks": [[String: Any]]()]
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let data = JSONC.plain(text).data(using: .utf8),
                  let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ContainerRunError("tasks.json isn't a JSON object.")
            }
            root = parsed
        }
        var tasks = root["tasks"] as? [[String: Any]] ?? []
        let labels = Set([old ?? label, label].flatMap(Self.taskLabels))
        let at = tasks.firstIndex { labels.contains($0["label"] as? String ?? "") } ?? tasks.count
        let before = tasks[..<at].filter { !labels.contains($0["label"] as? String ?? "") }
        let after = tasks[at...].filter { !labels.contains($0["label"] as? String ?? "") }
        tasks = Array(before) + self.tasks() + Array(after)
        for service in composeServices where !tasks.contains(where: { $0["label"] as? String == service.label }) {
            tasks.append(ComposeFile.task(label: service.label, file: service.file, service: service.service))
        }
        root["tasks"] = tasks
        if root["version"] == nil { root["version"] = "2.0.0" }
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// `tasks.json` without this run's tasks.
    public static func removed(_ label: String, from text: String) throws -> String {
        guard let data = JSONC.plain(text).data(using: .utf8),
              var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ContainerRunError("tasks.json isn't a JSON object.") }
        root["tasks"] = (root["tasks"] as? [[String: Any]] ?? []).filter {
            !taskLabels(label).contains($0["label"] as? String ?? "")
        }
        let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: out, as: UTF8.self) + "\n"
    }

    // MARK: Helpers

    public static func taskList(_ text: String) -> [[String: Any]] {
        guard let data = JSONC.plain(text).data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return root["tasks"] as? [[String: Any]] ?? []
    }

    static func dependencies(_ task: [String: Any]) -> [String] {
        switch task["dependsOn"] {
        case let one as String: [one]
        case let many as [String]: many
        default: []
        }
    }

    /// VS Code's docs show key-value lists both as an object and as `[{ "name", "value" }]`.
    static func pairs(_ value: Any?) -> [String: String] {
        if let object = value as? [String: Any] { return object.compactMapValues { $0 as? String ?? ($0 as? NSNumber)?.stringValue } }
        if let list = value as? [[String: Any]] {
            return Dictionary(list.compactMap { item in (item["name"] as? String).map { ($0, item["value"] as? String ?? "") } }, uniquingKeysWith: { _, new in new })
        }
        return [:]
    }

    static func number(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let text = value as? String { return Int(text) }
        return nil
    }

    /// `--platform X` (or `--platform=X`) taken out of custom options.
    static func splitPlatform(_ options: String) -> (platform: String, rest: String) {
        var words = options.split(separator: " ").map(String.init)
        var platform = ""
        if let at = words.firstIndex(where: { $0.hasPrefix("--platform=") }) {
            platform = String(words[at].dropFirst("--platform=".count))
            words.remove(at: at)
        } else if let at = words.firstIndex(of: "--platform"), at + 1 < words.count {
            platform = words[at + 1]
            words.removeSubrange(at...at + 1)
        }
        return (platform, words.joined(separator: " "))
    }

    // MARK: Command lines

    /// `docker build` for a `docker-build` task.
    static func buildCommand(_ task: [String: Any], workspace: String) -> String {
        let options = task["dockerBuild"] as? [String: Any] ?? [:]
        func path(_ value: String) -> String { Variables.expand(value, workspace: workspace) }
        var words = ["docker", "build"]
        if let dockerfile = options["dockerfile"] as? String { words += ["-f", quote(path(dockerfile))] }
        if let tag = options["tag"] as? String, !tag.isEmpty { words += ["-t", quote(tag)] }
        for (key, value) in pairs(options["buildArgs"]).sorted(by: { $0.key < $1.key }) { words += ["--build-arg", quote("\(key)=\(path(value))")] }
        if let target = options["target"] as? String, !target.isEmpty { words += ["--target", quote(target)] }
        if options["pull"] as? Bool == true { words.append("--pull") }
        if let custom = options["customOptions"] as? String, !custom.isEmpty { words.append(path(custom)) }
        words.append(quote(path(options["context"] as? String ?? ".")))
        return words.joined(separator: " ")
    }

    /// `docker run` for a `docker-run` task — in the foreground, so its output shows in the run's tab and Stop
    /// stops the container; a container left with the same name is removed first.
    /// In the `background` (a container another task waits for) it starts detached, and the command ends once
    /// its published ports answer.
    static func runCommand(_ task: [String: Any], workspace: String, background: Bool = false) -> String? {
        let options = task["dockerRun"] as? [String: Any] ?? [:]
        guard let image = options["image"] as? String, !image.isEmpty else { return nil }
        func expand(_ value: String) -> String { Variables.expand(value, workspace: workspace) }
        let custom = (options["customOptions"] as? String ?? "").split(separator: " ")
        // `-d` among its options (the debug container's) runs it detached, as for a task waited for.
        let detachedItself = custom.contains("-d") || custom.contains("--detach")
        var words = ["docker", "run"]
        // Delve as its entrypoint is the first process itself.
        if !custom.contains("--entrypoint") { words.append("--init") }
        if background && !detachedItself { words.append("-d") }
        if options["remove"] as? Bool == true { words.append("--rm") }
        var first = ""
        if let name = options["containerName"] as? String, !name.isEmpty {
            words += ["--name", quote(name)]
            first = "{ docker rm -f \(quote(name)) >/dev/null 2>&1 || true; } && "
        }
        for port in options["ports"] as? [[String: Any]] ?? [] {
            guard let inside = number(port["containerPort"]) else { continue }
            let outside = number(port["hostPort"]).map { "\($0):" } ?? ""
            let udp = port["protocol"] as? String == "udp" ? "/udp" : ""
            words += ["-p", "\(outside)\(inside)\(udp)"]
        }
        if options["portsPublishAll"] as? Bool == true { words.append("-P") }
        for (key, value) in pairs(options["env"]).sorted(by: { $0.key < $1.key }) { words += ["-e", quote("\(key)=\(expand(value))")] }
        for file in options["envFiles"] as? [String] ?? [] { words += ["--env-file", quote(expand(file))] }
        for volume in options["volumes"] as? [[String: Any]] ?? [] {
            guard let local = volume["localPath"] as? String, let inside = volume["containerPath"] as? String else { continue }
            let mode = (volume["permissions"] as? String).map { ":\($0)" } ?? ""
            words += ["-v", quote("\(expand(local)):\(inside)\(mode)")]
        }
        for host in options["extraHosts"] as? [[String: Any]] ?? [] {
            guard let name = host["hostname"] as? String, let ip = host["ip"] as? String else { continue }
            words += ["--add-host", quote("\(name):\(ip)")]
        }
        if let network = options["network"] as? String, !network.isEmpty { words += ["--network", quote(network)] }
        if let alias = options["networkAlias"] as? String, !alias.isEmpty { words += ["--network-alias", quote(alias)] }
        for (key, value) in pairs(options["labels"]).sorted(by: { $0.key < $1.key }) { words += ["--label", quote("\(key)=\(value)")] }
        if let custom = options["customOptions"] as? String, !custom.isEmpty { words.append(expand(custom)) }
        words.append(quote(image))
        if let command = options["command"] as? String, !command.isEmpty { words.append(expand(command)) }
        // Waited for when another task depends on it; detached by its own options, a task after it waits.
        let wait = background && !detachedItself ? waitCommand(readyPorts(of: task, workspace: workspace)) : nil
        return first + words.joined(separator: " ") + (background || detachedItself ? " >/dev/null" : "") + (wait.map { " && " + $0 } ?? "")
    }

    /// The localhost ports a task's container publishes, for telling when it is up.
    public static func readyPorts(of task: [String: Any], workspace: String) -> [Int] {
        switch task["type"] as? String {
        case "docker-run":
            return ((task["dockerRun"] as? [String: Any])?["ports"] as? [[String: Any]] ?? []).compactMap {
                $0["protocol"] as? String == "udp" ? nil : number($0["hostPort"])
            }
        case "docker-compose":
            return ComposeFile.readyPorts(of: task, workspace: workspace)
        default:
            return []
        }
    }

    /// Waits up to two minutes for each port to take a connection on localhost — through `nc`, which macOS
    /// and most Linux hosts have; without it, it doesn't wait.
    static func waitCommand(_ ports: [Int]) -> String? {
        guard !ports.isEmpty else { return nil }
        let list = ports.map(String.init).joined(separator: " ")
        return "{ command -v nc >/dev/null 2>&1 || exit 0; for port in \(list); do n=0; until nc -z 127.0.0.1 $port >/dev/null 2>&1; do n=$((n+1)); [ $n -ge 120 ] && { echo \"Port $port didn’t open in two minutes.\" >&2; exit 1; }; sleep 1; done; echo \"localhost:$port answers.\"; done; }"
    }

    /// Quoted for the shell; `${NAME}` (VS Code's `${env:NAME}`) left for it to fill in.
    static func quote(_ word: String) -> String {
        RunConfiguration.isPlain(word) ? word : word.contains("${") ? RunConfiguration.doubleQuote(word) : RunConfiguration.quote(word)
    }

    /// What a Dockerfile says about debugging its program: its language, by its stages' images; the program its
    /// last stage runs (CMD or ENTRYPOINT, as that language's debugger takes it); and where its COPY lines put this
    /// Mac's sources — the first stage's for a compiled program (Go, .NET: where it was built), the last stage's
    /// for Python and Node, which run their sources — `context` being the build context as written.
    public static func debugGuess(dockerfile text: String, context: String) -> Debug {
        var images: [String] = []
        var copies: [[Debug.Source]] = []
        var workdirs: [String] = []
        var command: [String] = []
        var entrypoint: [String] = []
        var workdir = "/"
        func words(_ rest: String) -> [String] {
            if rest.hasPrefix("["), let data = rest.data(using: .utf8), let list = try? JSONSerialization.jsonObject(with: data) as? [String] { return list }
            return rest.split(separator: " ").map(String.init)
        }
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let first = parts.first?.uppercased() else { continue }
            let rest = line.dropFirst(first.count).trimmingCharacters(in: .whitespaces)
            switch first {
            case "FROM":
                images.append((parts.dropFirst().first { !$0.hasPrefix("--") } ?? "").lowercased())
                copies.append([])
                workdir = "/"
                workdirs.append(workdir)
                command = []
                entrypoint = []
            case "WORKDIR" where parts.count > 1:
                workdir = parts[1].hasPrefix("/") ? parts[1] : (workdir as NSString).appendingPathComponent(parts[1])
                if !workdirs.isEmpty { workdirs[workdirs.count - 1] = workdir }
            case "COPY", "ADD":
                let paths = parts.dropFirst().filter { !$0.hasPrefix("--") }
                guard !copies.isEmpty, !parts.contains(where: { $0.hasPrefix("--from") }), paths.count >= 2, let target = paths.last else { break }
                for source in paths.dropLast() {
                    let local = source == "." || source == "./" ? context : ((context as NSString).appendingPathComponent(source) as NSString).standardizingPath
                    let remote = target.hasPrefix("/") ? target : ((workdir as NSString).appendingPathComponent(target) as NSString).standardizingPath
                    copies[copies.count - 1].append(Debug.Source(local: local, remote: remote))
                }
            case "CMD": command = words(rest)
            case "ENTRYPOINT": entrypoint = words(rest)
            default: break
            }
        }
        let runs = entrypoint + command
        let tool = (runs.first.map { ($0 as NSString).lastPathComponent } ?? "").lowercased()
        let language: Debug.Language =
            images.contains { $0.contains("dotnet") } || tool == "dotnet" ? .dotnet
            : images.contains { $0.hasPrefix("python") || $0.contains("/python") } || tool.hasPrefix("python") ? .python
            : images.contains { $0.hasPrefix("node") || $0.contains("/node") } || tool == "node" ? .node
            : .go
        let lastFolder = workdirs.last ?? "/"
        var program = ""
        switch language {
        case .go:
            program = runs.first ?? ""
        case .python:
            // `python main.py`, `python -m app`; a module's own command (`uvicorn app:app`) through `-m`.
            if tool.hasPrefix("python") { program = runs.dropFirst().joined(separator: " ") }
            else if let first = runs.first { program = (["-m", (first as NSString).lastPathComponent] + runs.dropFirst()).joined(separator: " ") }
        case .node:
            program = tool == "node" ? runs.dropFirst().joined(separator: " ") : ""
        case .dotnet:
            if tool == "dotnet", let assembly = runs.dropFirst().first {
                program = assembly.hasPrefix("/") ? assembly : ((lastFolder as NSString).appendingPathComponent(assembly) as NSString).standardizingPath
            }
        }
        // A last stage copying only from another stage (`COPY --from=build /app /app`) runs the sources the first one copied.
        let ran = copies.last(where: { !$0.isEmpty })
        let sources = (language == .go || language == .dotnet ? copies.first : ran) ?? []
        return Debug(language: language, program: program, sources: sources)
    }

    /// The ports a Dockerfile's `EXPOSE` lines name — the last stage's, as that is the image that runs.
    public static func exposedPorts(inDockerfile text: String) -> [Port] {
        var ports: [Port] = []
        for line in text.split(separator: "\n") {
            let words = line.trimmingCharacters(in: .whitespaces).split(separator: " ", omittingEmptySubsequences: true)
            guard let first = words.first else { continue }
            if first.uppercased() == "FROM" { ports = [] }
            guard first.uppercased() == "EXPOSE" else { continue }
            for word in words.dropFirst() {
                let parts = word.split(separator: "/")
                if let number = Int(parts[0]) { ports.append(Port(host: number, container: number, udp: parts.count > 1 && parts[1].lowercased() == "udp")) }
            }
        }
        return ports
    }
}

public struct ContainerRunError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
