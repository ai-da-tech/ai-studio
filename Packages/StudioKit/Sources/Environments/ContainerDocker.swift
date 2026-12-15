import Foundation

/// Docker inside an Apple container of AI Studio's image, for a project with Dockerfiles or compose files. The
/// container is its own small VM: the engine runs in it with every capability, its x86-64 images under Rosetta
/// (4 KB pages, unlike a Docker Sandbox's kernel). On AI Studio's gateway network the container reaches the
/// internet only through the gateway's proxy, so docker's CLI is given it for builds and containers — and told to
/// leave the compose services' own names and the private networks to themselves, or one service couldn't reach
/// another.
public enum ContainerDocker {
    /// Whether this Mac can give containers Rosetta.
    public static var hasRosetta: Bool {
        FileManager.default.fileExists(atPath: "/Library/Apple/usr/libexec/oah/libRosettaRuntime")
    }

    /// The names one compose service reaches another by: the services' own, their `container_name` and
    /// `hostname`, and their networks' aliases.
    public static func names(inCompose text: String) -> [String] {
        var names: [String] = []
        func add(_ raw: Substring) {
            let name = raw.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }),
                  !names.contains(name) else { return }
            names.append(name)
        }
        var inServices = false
        var serviceIndent: Int?
        var aliasesIndent: Int?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw
            if let comment = line.range(of: " #") { line = line[..<comment.lowerBound] }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let indent = line.prefix { $0 == " " }.count
            if indent == 0 {
                inServices = trimmed.hasPrefix("services:")
                serviceIndent = nil
                aliasesIndent = nil
                continue
            }
            guard inServices else { continue }
            if serviceIndent == nil { serviceIndent = indent }
            if let aliases = aliasesIndent {
                if indent > aliases, trimmed.hasPrefix("- ") {
                    add(trimmed.dropFirst(2))
                    continue
                }
                aliasesIndent = nil
            }
            if indent == serviceIndent, trimmed.hasSuffix(":") {
                add(trimmed.dropLast())
            } else if trimmed.hasPrefix("aliases:") {
                let rest = trimmed.dropFirst("aliases:".count).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("[") {
                    rest.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: ",").forEach(add)
                } else {
                    aliasesIndent = indent
                }
            } else {
                for key in ["container_name:", "hostname:"] where trimmed.hasPrefix(key) {
                    add(trimmed.dropFirst(key.count))
                }
            }
        }
        return names
    }

    /// The compose files' service names in a project's folders, read where it runs.
    public static func names(in folders: [String], on host: any ProjectHost) async -> [String] {
        let roots = folders.map(Shell.quote).joined(separator: " ")
        guard !roots.isEmpty else { return [] }
        let find = "find \(roots) \\( -name node_modules -o -name .git -o -name build -o -name .dart_tool \\) -prune -o -type f \\( "
            + "-name 'docker-compose*.yml' -o -name 'docker-compose*.yaml' -o -name 'compose*.yml' -o -name 'compose*.yaml' \\) -print 2>/dev/null | head -100"
        guard let listed = try? await host.run(find, in: folders[0], timeout: .seconds(30)) else { return [] }
        var names: [String] = []
        for path in listed.output.split(separator: "\n").map(String.init) where !path.isEmpty {
            guard let data = try? await host.read(path) else { continue }
            for name in self.names(inCompose: String(decoding: data, as: UTF8.self)) where !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// Private networks, where compose's own are.
    static let privateNetworks = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]

    /// The exit statuses of `script`.
    enum Outcome: Int32 {
        case ready = 0
        case noDocker = 3
        case engineDown = 4
    }

    /// The script run in the container before a run that uses docker: the engine started if it isn't, and, on the
    /// gateway's network, the proxy written into `~/.docker/config.json` (its other settings kept) with these names
    /// left out of it.
    static func script(names: [String]) -> String {
        let bypass = (privateNetworks + names).map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        command -v docker >/dev/null 2>&1 || exit \(Outcome.noDocker.rawValue)
        docker info >/dev/null 2>&1 || sudo -E /usr/local/bin/ai-studio-docker >/dev/null 2>&1 || exit \(Outcome.engineDown.rawValue)
        [ -n "$HTTPS_PROXY" ] || exit 0
        mkdir -p "$HOME/.docker"
        python3 - <<'PY'
        import json, os
        path = os.path.expanduser("~/.docker/config.json")
        try:
            with open(path) as f: config = json.load(f)
        except Exception:
            config = {}
        bypass = [x for x in os.environ.get("NO_PROXY", "").split(",") if x] + [\(bypass)]
        config.setdefault("proxies", {})["default"] = {
            "httpProxy": os.environ.get("HTTP_PROXY", os.environ["HTTPS_PROXY"]),
            "httpsProxy": os.environ["HTTPS_PROXY"],
            "noProxy": ",".join(dict.fromkeys(bypass)),
        }
        with open(path, "w") as f: json.dump(config, f, indent=2)
        PY
        """
    }

    /// Before a run that uses docker in `container`: readies its engine and proxy; returns notes for the run's
    /// output when something is wrong.
    public static func prepare(in container: ContainerHost, folders: [String]) async -> [String] {
        // The builds' way out: the gateway, started with AI Studio — but not in a copy started for screenshots, and
        // gone with a process that made the container (a check run's second time timed out on its proxy).
        _ = try? await ContainerNetworking.prepareGateway()
        let names = await names(in: folders, on: container)
        guard let result = try? await container.run(script(names: names), in: folders.first ?? "/", timeout: .seconds(120)) else {
            return [String(localized: "[Docker in the container couldn’t be checked]")]
        }
        switch Outcome(rawValue: result.status) {
        case .ready: return []
        case .noDocker:
            return [String(localized: "[The container was created without Docker, before the project had a Dockerfile or a compose file: Remove it and Create Container again in the project’s container panel, and its image brings Docker]")]
        case .engineDown:
            return [String(localized: "[Docker’s engine didn’t start in the container; /var/log/dockerd.log inside tells why]")]
        case nil:
            return [String(localized: "[Docker in the container couldn’t be readied: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))]")]
        }
    }
}
