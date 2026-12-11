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

    public init(label: String) { self.label = label }

    public var buildLabel: String { "\(label): build" }

    // MARK: Reading

    /// The container runs of a `tasks.json`: each `docker-run` task, with the `docker-build` it depends on.
    public static func all(in text: String) -> [ContainerRun] {
        let tasks = taskList(text)
        let builds = Dictionary(tasks.compactMap { task -> (String, [String: Any])? in
            guard task["type"] as? String == "docker-build", let label = task["label"] as? String else { return nil }
            return (label, task)
        }, uniquingKeysWith: { first, _ in first })
        return tasks.compactMap { task in
            guard task["type"] as? String == "docker-run", let label = task["label"] as? String else { return nil }
            let build = dependencies(task).lazy.compactMap { builds[$0] }.first
            return ContainerRun(run: task, build: build, label: label)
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
        if builds {
            var build: [String: Any] = ["context": context, "dockerfile": dockerfile, "tag": image]
            if !buildArgs.isEmpty { build["buildArgs"] = buildArgs }
            if !target.isEmpty { build["target"] = target }
            if !options(buildOptions).isEmpty { build["customOptions"] = options(buildOptions) }
            var task: [String: Any] = ["label": buildLabel, "type": "docker-build", "dockerBuild": build]
            if let env { task["options"] = env }
            result.append(task)
        }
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
        return result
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
        let labels = Set([old ?? label, label].flatMap { [$0, "\($0): build"] })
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
        root["tasks"] = (root["tasks"] as? [[String: Any]] ?? []).filter { ![label, "\(label): build"].contains($0["label"] as? String ?? "") }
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
        var words = ["docker", "run", "--init"]
        if background { words.append("-d") }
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
        let wait = background ? waitCommand(readyPorts(of: task, workspace: workspace)) : nil
        return first + words.joined(separator: " ") + (background ? " >/dev/null" : "") + (wait.map { " && " + $0 } ?? "")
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

    static func quote(_ word: String) -> String { RunConfiguration.isPlain(word) ? word : RunConfiguration.quote(word) }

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
