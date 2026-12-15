import Foundation

/// The hosts a project's Dockerfiles fetch from while their images build — a distribution's package mirrors, the
/// addresses the files name themselves — so that a run that builds them in a Docker Sandbox gets through sbx's policy
/// the first time rather than failing on one blocked host after another.
public enum DockerfileHosts {
    /// Alpine's mirrors, over HTTPS: images of 3.23 and later name `cdn.`, older ones `dl-cdn.`.
    static let alpine = ["cdn.alpinelinux.org:443", "dl-cdn.alpinelinux.org:443"]
    /// Debian's and Ubuntu's, over plain HTTP as their images name them (apt checks the signatures itself).
    static let debian = ["deb.debian.org:80", "security.debian.org:80"]
    static let ubuntu = ["archive.ubuntu.com:80", "security.ubuntu.com:80", "ports.ubuntu.com:80"]

    /// The hosts one Dockerfile fetches from, each `host:port`: its distribution's mirrors where it runs `apk` or
    /// `apt`, and every `http(s)://` address in its instructions — `pip install --index-url`, `curl`, `git clone`,
    /// `ADD` — but this machine's own and those built from build arguments.
    public static func hosts(in dockerfile: String) -> [String] {
        var hosts: [String] = []
        func add(_ host: String) {
            let host = host.lowercased()
            guard !hosts.contains(host) else { return }
            hosts.append(host)
        }
        // Continued lines read as one instruction; comments are left out.
        let lines = dockerfile.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
        let text = lines.joined(separator: "\n").replacingOccurrences(of: "\\\n", with: " ")
        // apt runs in the stage it is in: that stage's image tells Ubuntu from Debian.
        var image = ""
        for line in text.components(separatedBy: "\n") {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.first?.uppercased() == "FROM", words.count > 1 { image = words[1...].first { !$0.hasPrefix("--") }.map(String.init)?.lowercased() ?? "" }
            if line.range(of: #"\bapk\s+(add|update|upgrade)\b"#, options: .regularExpression) != nil { alpine.forEach(add) }
            if line.range(of: #"\bapt(-get)?\s+(-\S+\s+)*(update|install|upgrade|dist-upgrade)\b"#, options: .regularExpression) != nil {
                (image.contains("ubuntu") ? ubuntu : debian).forEach(add)
            }
        }
        for match in text.matches(of: /(https?):\/\/([A-Za-z0-9.-]+)(?::(\d+))?/) {
            let host = String(match.2).trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            guard host.contains("."), !isLocal(host) else { continue }
            add("\(domain(of: host)):\(match.3.map(String.init) ?? (match.1.lowercased() == "https" ? "443" : "80"))")
        }
        return hosts
    }

    /// A named host's whole domain, `**.pytorch.org` for `download.pytorch.org`: downloads are sent on to a sibling
    /// (`download-r2.pytorch.org`), which the file doesn't name. A host of two labels stays itself; a country's
    /// second level (`co.uk`, `com.au`) keeps one more label.
    static func domain(of host: String) -> String {
        let labels = host.split(separator: ".")
        guard labels.count > 2 else { return host }
        let secondLevel = labels[labels.count - 2]
        let keep = labels.last!.count == 2 && secondLevel.count <= 3 ? 3 : 2
        guard labels.count > keep else { return host }
        return "**." + labels.suffix(keep).joined(separator: ".")
    }

    /// The hosts every Dockerfile in `folders` fetches from, as `host` sees the folders.
    public static func needed(in folders: [String], on host: any ProjectHost) async -> [String] {
        let roots = folders.map(Shell.quote).joined(separator: " ")
        guard !roots.isEmpty else { return [] }
        let find = "find \(roots) \\( -name node_modules -o -name .git -o -name build -o -name .dart_tool \\) -prune -o "
            + "-type f \\( -name 'Dockerfile' -o -name 'Dockerfile.*' -o -name '*.Dockerfile' -o -name '*.dockerfile' \\) -print 2>/dev/null | head -200"
        guard let listed = try? await host.run(find, in: folders[0], timeout: .seconds(30)) else { return [] }
        var hosts: [String] = []
        for path in listed.output.split(separator: "\n").map(String.init) where !path.isEmpty {
            guard let data = try? await host.read(path) else { continue }
            for found in self.hosts(in: String(decoding: data, as: UTF8.self)) where !hosts.contains(found) { hosts.append(found) }
        }
        return hosts
    }

    /// Before a run that builds images in `sandbox`: lets in the hosts its Dockerfiles need that its policy doesn't
    /// let through yet — but those the user blocks for every sandbox — and returns those it let in.
    public static func allowForBuild(in sandbox: String, folders: [String]) async -> [String] {
        let host = SandboxHost(name: sandbox)
        let denied = SandboxDefaults.current.deniedHosts.map { $0.lowercased() }
        var missing: [String] = []
        for name in await needed(in: folders, on: host) where !denied.contains(where: { matches(String(name.split(separator: ":")[0]).replacingOccurrences(of: "**.", with: ""), $0) }) {
            // A domain is let in already when a made-up host in it is.
            let probe = name.hasPrefix("**.") ? "ai-studio-probe." + name.dropFirst(3) : name
            let check = try? await DockerSandboxes.run(["policy", "check", "network", probe, "--sandbox", sandbox], timeout: .seconds(20))
            if check?.status != 0 { missing.append(name) }
        }
        guard !missing.isEmpty else { return [] }
        do {
            try await SandboxNetwork.add(.allow, missing, to: sandbox)
            return missing
        } catch {
            return []
        }
    }

    /// Whether a run's script builds images: compose's `up --build` or `build`, `docker build`, `buildx`.
    public static func builds(_ script: String) -> Bool {
        script.range(of: #"\bdocker(-compose|\s+compose)\b[^\n;&|]*\s(up\b[^\n;&|]*--build|build)\b"#, options: .regularExpression) != nil
            || script.range(of: #"\bdocker\s+(build|buildx\s+build|image\s+build)\b"#, options: .regularExpression) != nil
    }

    /// A user's rule — a host or `*.domain`, maybe with a port — that covers `host`.
    static func matches(_ host: String, _ rule: String) -> Bool {
        let rule = rule.split(separator: ":").first.map(String.init) ?? rule
        if rule.hasPrefix("*.") || rule.hasPrefix("**.") {
            let domain = rule.drop { $0 == "*" }
            return host.hasSuffix(domain) || host == domain.dropFirst()
        }
        return host == rule
    }

    static func isLocal(_ host: String) -> Bool {
        host == "localhost" || host.hasSuffix(".localhost") || host.hasPrefix("127.") || host == "0.0.0.0"
            || host.hasSuffix(".internal") || host.hasSuffix(".local")
    }
}
