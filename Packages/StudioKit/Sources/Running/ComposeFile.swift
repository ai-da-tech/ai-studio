import Foundation

/// Docker Compose for the Run menu: a project's compose files offer their whole stack and each service, and
/// VS Code's `docker-compose` tasks run as `docker compose` command lines. Only what this needs is read from
/// the YAML — the services' names and the ports they publish — line by line, without a YAML library.
public enum ComposeFile {
    /// The names Compose looks for, its own first.
    public static let names = ["compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml"]

    public struct Service: Hashable, Sendable {
        public var name: String
        /// Ports published on the host, TCP ones.
        public var ports: [Int]
    }

    /// The services of a compose file, in its order, with the host ports each publishes.
    public static func services(in text: String) -> [Service] {
        var services: [Service] = []
        var inServices = false
        var serviceIndent: Int?
        var inPorts = false
        var portsIndent = 0
        for raw in text.components(separatedBy: "\n") {
            let line = raw.replacingOccurrences(of: "\t", with: "  ")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = line.prefix { $0 == " " }.count
            if indent == 0 {
                inServices = trimmed == "services:" || trimmed.hasPrefix("services: ")
                serviceIndent = nil
                inPorts = false
                continue
            }
            guard inServices else { continue }
            if serviceIndent == nil { serviceIndent = indent }
            if indent == serviceIndent, trimmed.hasSuffix(":"), !trimmed.hasPrefix("-") {
                services.append(Service(name: unquoted(String(trimmed.dropLast())), ports: []))
                inPorts = false
                continue
            }
            guard !services.isEmpty, let serviceIndent, indent > serviceIndent else { continue }
            if trimmed == "ports:" {
                inPorts = true
                portsIndent = indent
                continue
            }
            if inPorts {
                if indent <= portsIndent && !trimmed.hasPrefix("-") { inPorts = false; continue }
                if trimmed.hasPrefix("-") {
                    let item = unquoted(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                    if let port = hostPort(item) { services[services.count - 1].ports.append(port) }
                } else if trimmed.hasPrefix("published:"), let port = Int(unquoted(String(trimmed.dropFirst("published:".count)).trimmingCharacters(in: .whitespaces))) {
                    // The long form: `- target: 80` then `published: 8080`.
                    services[services.count - 1].ports.append(port)
                }
            }
        }
        return services
    }

    /// The host port of a short-form port: `8080:80`, `127.0.0.1:8080:80`, `8080:80/tcp`; nil for a
    /// container port alone (Docker picks the host's), a range or UDP.
    static func hostPort(_ item: String) -> Int? {
        let spec = item.split(separator: "/")
        if spec.count > 1, spec[1].lowercased() == "udp" { return nil }
        let parts = spec[0].split(separator: ":").map(String.init)
        guard parts.count >= 2 else { return nil }
        return Int(parts[parts.count - 2])
    }

    static func unquoted(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespaces)
        if let hash = value.range(of: " #") { value = String(value[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
        if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first { value = String(value.dropFirst().dropLast()) }
        return value
    }

    // MARK: The Run menu

    /// What a compose file offers: the whole stack up and down, and each service on its own.
    static func configurations(file: String, place: String, folder: String, text: String) -> [RunConfiguration] {
        let services = services(in: text)
        let base = check + "docker compose -f \(RunConfiguration.quote(file))"
        func make(_ name: String, _ command: String, ports: [Int] = []) -> RunConfiguration {
            RunConfiguration(name: name, source: .compose, place: place, steps: [.init(command: command, folder: folder)], readyPorts: ports)
        }
        var all = [make("up · \(file)", "\(base) up --build", ports: services.flatMap(\.ports))]
        for service in services where services.count > 1 {
            all.append(make("up \(service.name) · \(file)", "\(base) up --build \(ContainerRun.quote(service.name))", ports: service.ports))
        }
        all.append(make("down · \(file)", "\(base) down"))
        return all
    }

    // MARK: VS Code's docker-compose task

    /// `docker compose` for a `docker-compose` task: `up` in the foreground (its services' output in the run's
    /// tab, Stop stopping them) — or detached and waited for, when another task depends on it — or `down`.
    static func command(_ task: [String: Any], workspace: String, background: Bool) -> String? {
        guard let compose = task["dockerCompose"] as? [String: Any] else { return nil }
        func expand(_ value: String) -> String { Variables.expand(value, workspace: workspace) }
        var words = ["docker", "compose"]
        for file in compose["files"] as? [String] ?? [] { words += ["-f", ContainerRun.quote(expand(file))] }
        if let env = compose["envFile"] as? String, !env.isEmpty { words += ["--env-file", ContainerRun.quote(expand(env))] }
        if let name = compose["projectName"] as? String, !name.isEmpty { words += ["-p", ContainerRun.quote(name)] }
        if let up = compose["up"] as? [String: Any] {
            words.append("up")
            // VS Code's default: build first.
            if up["build"] as? Bool ?? true { words.append("--build") }
            if background { words += ["-d", "--wait"] }
            for (service, count) in ContainerRun.pairs(up["scale"]).sorted(by: { $0.key < $1.key }) { words += ["--scale", "\(service)=\(count)"] }
            for profile in up["profiles"] as? [String] ?? [] { words.insert(contentsOf: ["--profile", ContainerRun.quote(profile)], at: 2) }
            if let custom = up["customOptions"] as? String, !custom.isEmpty { words.append(expand(custom)) }
            words += (up["services"] as? [String] ?? []).map(ContainerRun.quote)
        } else if let down = compose["down"] as? [String: Any] {
            words.append("down")
            if let images = down["removeImages"] as? String, ["all", "local"].contains(images) { words += ["--rmi", images] }
            if down["removeVolumes"] as? Bool == true { words.append("-v") }
            if let custom = down["customOptions"] as? String, !custom.isEmpty { words.append(expand(custom)) }
        } else {
            return nil
        }
        return check + words.joined(separator: " ")
    }

    /// Says so when `docker compose` is missing — a plugin that Docker Desktop brought, which stays behind as
    /// a dangling link once Desktop is gone — instead of docker's "unknown command".
    static let check = "{ docker compose version >/dev/null 2>&1 || { echo \"Docker Compose isn’t installed for docker here (docker compose version fails). Install the docker-compose plugin, or Docker Desktop.\" >&2; exit 127; }; } && "

    /// The ports an `up` task's services publish, read from its files on this Mac; none when they can't be read.
    static func readyPorts(of task: [String: Any], workspace: String) -> [Int] {
        guard let compose = task["dockerCompose"] as? [String: Any], let up = compose["up"] as? [String: Any] else { return [] }
        let files = (compose["files"] as? [String]).flatMap { $0.isEmpty ? nil : $0 } ?? ["docker-compose.yml"]
        let wanted = Set(up["services"] as? [String] ?? [])
        return files.flatMap { file -> [Int] in
            let path = Variables.expand(file, workspace: workspace)
            let full = path.hasPrefix("/") ? path : (workspace as NSString).appendingPathComponent(path)
            guard let text = try? String(contentsOfFile: full, encoding: .utf8) else { return [] }
            return services(in: text).filter { wanted.isEmpty || wanted.contains($0.name) }.flatMap(\.ports)
        }
    }

    /// A task that starts one service of a compose file, detached, for a container to depend on.
    public static func task(label: String, file: String, service: String) -> [String: Any] {
        ["label": label, "type": "docker-compose",
         "dockerCompose": ["up": ["detached": true, "build": true, "services": [service]], "files": [file]]]
    }
}
