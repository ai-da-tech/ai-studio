import AgentKit
import Environments
import Foundation

/// An external agent that speaks ACP, as the ACP Registry describes it: how to get it and start it.
public struct ExternalAgent: Identifiable, Hashable, Sendable {
    public enum Distribution: Hashable, Sendable {
        /// An npm package run with `npx`; needs Node on the host.
        case npx(package: String, args: [String], env: [String: String])
        /// A Python package run with `uvx`.
        case uvx(package: String, args: [String], env: [String: String])
        /// An archive per platform (`darwin-aarch64`, `linux-x86_64`…), unpacked once; `command` is relative to it.
        case binary([String: Binary])
    }

    public struct Binary: Hashable, Sendable {
        public let archive: String
        public let command: String
        public let args: [String]
        public let sha256: String?
        /// Programs the agent runs beside its own, from archives of their own, unpacked into the same folder.
        public var companions: [Companion] = []

        public init(archive: String, command: String, args: [String], sha256: String?, companions: [Companion] = []) {
            self.archive = archive
            self.command = command
            self.args = args
            self.sha256 = sha256
            self.companions = companions
        }

        /// The command's file in the install folder.
        var file: String { command.hasPrefix("./") ? String(command.dropFirst(2)) : command }
    }

    /// A program shipped beside an agent's own: Codex runs its tools through `codex-code-mode-host`.
    public struct Companion: Hashable, Sendable {
        public let archive: String
        public let sha256: String
        /// The file the archive holds, and the name it gets beside the agent.
        public let file: String
        public let name: String
    }

    public let id: String
    public let name: String
    public let version: String
    public let description: String
    public let website: String?
    public let distribution: Distribution
    /// How to get it where its binary has no build for the host: the npm or Python package the registry also lists.
    public let fallback: Distribution?

    public init(id: String, name: String, version: String, description: String, website: String?, distribution: Distribution, fallback: Distribution? = nil) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.website = website
        self.distribution = distribution
        self.fallback = fallback
    }

    /// How the agent is got on a host of `platform`: its own binary where there's one, so it needs no Node.
    public func distribution(for platform: String) -> Distribution {
        if case .binary(let platforms) = distribution, platforms[platform] == nil, let fallback { return fallback }
        return distribution
    }

    /// The environment variable an API key goes in, for agents that take one instead of a login.
    public var apiKeyVariable: String? {
        switch id {
        case "claude-acp": "ANTHROPIC_API_KEY"
        case "codex-acp", "codex": "OPENAI_API_KEY"
        case "gemini": "GEMINI_API_KEY"
        case "qwen-code": "OPENAI_API_KEY"
        default: nil
        }
    }

    /// The API the key is for, where AI Studio knows it: in a Docker Sandbox the key stays on the Mac with sbx,
    /// and the sandbox's proxy puts it into requests to this host in place of `keyPlaceholder`.
    public var apiHost: String? {
        switch id {
        case "claude-acp": "api.anthropic.com"
        case "codex-acp": "api.openai.com"
        case "gemini": "generativelanguage.googleapis.com"
        default: nil
        }
    }

    /// In an Apple container, where AI Studio's gateway keeps the key: the variable that points the agent at its
    /// API and the gateway's path for it, which sends requests on to the API with the key.
    public var gatewayRoute: (variable: String, path: String)? {
        switch id {
        case "claude-acp": ("ANTHROPIC_BASE_URL", "anthropic")
        case "codex-acp": ("OPENAI_BASE_URL", "openai/v1")
        default: nil
        }
    }

    /// What the agent holds for its key in a sandbox or container; fixed per agent, so a sandbox made earlier still matches.
    public var keyPlaceholder: String { "ai-studio-\(id)-key-placeholder" }

    /// Where binary agents are unpacked on a host.
    public static let home = "$HOME/.ai-studio/agents"

    /// The folder this version is unpacked into.
    public var installFolder: String { "\(Self.home)/\(id)/\(version)" }

    /// The command that starts the agent in ACP mode on a host of `platform` (`uname` as the registry names it).
    public func command(platform: String) -> String? {
        func line(_ words: [String]) -> String {
            words.map { word in
                word.allSatisfy { $0.isLetter || $0.isNumber || "-_./=:,@%+".contains($0) } ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
            }.joined(separator: " ")
        }
        switch distribution(for: platform) {
        case .npx(let package, let args, let env):
            return "env PATH=\"\(Self.nodeFolder)/bin:$PATH\" " + exports(env) + line(["npx", "-y", package] + args)
        case .uvx(let package, let args, let env):
            return (env.isEmpty ? "" : "env ") + exports(env) + line(["uvx", package] + args)
        case .binary(let platforms):
            guard let binary = platforms[platform] else { return nil }
            let path = "\(installFolder)/\(binary.file)"
            // Its companions are looked up on PATH as well as beside it.
            let companions = binary.companions.isEmpty ? "" : "env PATH=\"\(installFolder):$PATH\" "
            return companions + "\"\(path)\"" + (binary.args.isEmpty ? "" : " " + line(binary.args))
        }
    }

    /// Assignments for `env`: the hosts start a command with `exec`, which takes no assignments of its own.
    private func exports(_ env: [String: String]) -> String {
        env.sorted { $0.key < $1.key }.map { "\($0.key)='\($0.value)' " }.joined()
    }

    /// Where Node is unpacked on a host that has none, when AI Studio may bring it (`bringingNode`).
    public static let nodeFolder = "$HOME/.ai-studio/node"

    /// Node's current long-term release line, from nodejs.org, which lists each build's SHA-256.
    static let nodeRelease = "https://nodejs.org/dist/latest-v24.x"

    /// A shell script that installs the agent on a host of `platform`, or checks what it needs is there:
    /// Node for npx agents, uv for uvx ones; a binary is downloaded, checked against its SHA-256 and unpacked.
    /// With `bringingNode` (a Docker Sandbox) a Linux host without Node gets Node into `nodeFolder`, checked too.
    public func installScript(platform: String, bringingNode: Bool = false) -> String? {
        switch distribution(for: platform) {
        case .npx(let package, _, _):
            let missing = "{ echo 'Node.js (npx) is needed on this host.' >&2; exit 3; }"
            var node = missing
            if bringingNode, platform.hasPrefix("linux-") {
                let arch = platform.hasSuffix("aarch64") ? "arm64" : "x64"
                node = "{ cd \"$(mktemp -d)\" && curl -fsSL -o sums \(Self.nodeRelease)/SHASUMS256.txt"
                    + " && grep -E ' node-v[0-9.]+-linux-\(arch)[.]tar[.]gz$' sums > line && name=\"$(awk '{print $2}' line)\""
                    + " && curl -fsSL -o \"$name\" \"\(Self.nodeRelease)/$name\""
                    + " && { sha256sum -c line >/dev/null || { echo 'The Node.js download does not match its checksum.' >&2; exit 4; }; }"
                    + " && rm -rf \"\(Self.nodeFolder)\" && mkdir -p \"\(Self.nodeFolder)\" && tar -xzf \"$name\" -C \"\(Self.nodeFolder)\" --strip-components=1"
                    + " && cd / || exit 5; }"
            }
            // Into npm's cache only: nothing of the package runs until the agent starts.
            return "export PATH=\"\(Self.nodeFolder)/bin:$PATH\"; command -v npx >/dev/null || \(node); command -v npx >/dev/null || \(missing); npm cache add \(package) >/dev/null && echo ready"
        case .uvx:
            return "command -v uvx >/dev/null || { echo 'uv (uvx) is needed on this host.' >&2; exit 3; }; echo ready"
        case .binary(let platforms):
            guard let binary = platforms[platform] else { return nil }
            // Unpacked beside its folder and moved in whole: a download cut short never looks installed.
            let folder = "\"\(installFolder)\""
            let partial = "\"\(installFolder).partial-$$\""
            var steps = [
                "rm -rf \(partial)",
                "mkdir -p \(partial)",
                "cd \(partial)",
                "curl -fsSL -o download '\(binary.archive)'",
            ]
            if let sha = binary.sha256 {
                steps.append("echo '\(sha)  download' | (sha256sum -c - 2>/dev/null || shasum -a 256 -c -) >/dev/null || { echo 'The download does not match its checksum.' >&2; exit 4; }")
            }
            let unpack = switch true {
            case binary.archive.hasSuffix(".zip"): "unzip -oq download"
            case binary.archive.hasSuffix(".tar.bz2"): "tar -xjf download"
            case binary.archive.hasSuffix(".tar.xz"): "tar -xJf download"
            default: "tar -xzf download"
            }
            steps += [unpack, "rm -f download"]
            for companion in binary.companions {
                steps += [
                    "curl -fsSL -o download '\(companion.archive)'",
                    "echo '\(companion.sha256)  download' | (sha256sum -c - 2>/dev/null || shasum -a 256 -c -) >/dev/null || { echo 'The download does not match its checksum.' >&2; exit 4; }",
                    "tar -xzf download", "rm -f download",
                ]
                if companion.file != companion.name { steps.append("mv -f '\(companion.file)' '\(companion.name)'") }
                steps.append("chmod +x '\(companion.name)'")
            }
            steps += ["cd ..", "rm -rf \(folder)", "mv \(partial) \(folder)", "echo ready"]
            return steps.joined(separator: " && ")
        }
    }

    /// The same agent at another version: one installed earlier, started while this one downloads.
    public func at(version: String) -> ExternalAgent {
        ExternalAgent(id: id, name: name, version: version, description: description, website: website, distribution: distribution, fallback: fallback)
    }

    /// The versions of a binary agent unpacked on the host whose command is there, one a line; nil for npx and uvx agents.
    public func installedVersionsScript(platform: String) -> String? {
        guard case .binary(let platforms) = distribution(for: platform), let binary = platforms[platform] else { return nil }
        let command = binary.command.hasPrefix("./") ? String(binary.command.dropFirst(2)) : binary.command
        return "for d in \"\(Self.home)/\(id)\"/*/; do v=\"$(basename \"$d\")\"; case \"$v\" in *.partial-*) continue;; esac; "
            + "test -x \"${d}\(command)\" && echo \"$v\"; done; true"
    }

    /// The newest of `versions` (dotted numbers, compared part by part) older than this one, if any.
    public func newestEarlier(of versions: [String]) -> String? {
        func parts(_ version: String) -> [Int] { version.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 } }
        let mine = parts(version)
        return versions.filter { $0 != version && parts($0).lexicographicallyPrecedes(mine) }
            .max { parts($0).lexicographicallyPrecedes(parts($1)) }
    }

    /// Whether the agent is installed: a binary agent's command exists; npx and uvx agents need only their runner.
    public func checkScript(platform: String) -> String {
        switch distribution(for: platform) {
        case .npx: "export PATH=\"\(Self.nodeFolder)/bin:$PATH\"; command -v npx >/dev/null && echo yes || echo no"
        case .uvx: "command -v uvx >/dev/null && echo yes || echo no"
        case .binary(let platforms):
            if let binary = platforms[platform] {
                // A folder unpacked before a companion was needed lacks it, and is installed again.
                ([binary.file] + binary.companions.map(\.name)).map { "test -x \"\(installFolder)/\($0)\"" }.joined(separator: " && ") + " && echo yes || echo no"
            } else {
                "echo unsupported"
            }
        }
    }
}

public enum AgentCatalog {
    /// The ACP Registry's list.
    public static let registryURL = URL(string: "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json")!

    /// The registry's agents.
    public static func parse(_ data: Data) throws -> [ExternalAgent] {
        let root = try JSONValue(json: data)
        return (root["agents"]?.arrayValue ?? []).compactMap(agent)
    }

    static func agent(_ item: JSONValue) -> ExternalAgent? {
        guard let id = item["id"]?.stringValue, let name = item["name"]?.stringValue, let distribution = item["distribution"] else { return nil }
        func strings(_ value: JSONValue?) -> [String] { value?.arrayValue?.compactMap(\.stringValue) ?? [] }
        func env(_ value: JSONValue?) -> [String: String] { (value?.objectValue ?? [:]).compactMapValues(\.stringValue) }
        var package: ExternalAgent.Distribution?
        if let npx = distribution["npx"], let name = npx["package"]?.stringValue {
            package = .npx(package: name, args: strings(npx["args"]), env: env(npx["env"]))
        } else if let uvx = distribution["uvx"], let name = uvx["package"]?.stringValue {
            package = .uvx(package: name, args: strings(uvx["args"]), env: env(uvx["env"]))
        }
        var binary: ExternalAgent.Distribution?
        if let platforms = distribution["binary"]?.objectValue {
            let builds = platforms.compactMapValues { entry -> ExternalAgent.Binary? in
                guard let archive = entry["archive"]?.stringValue, let command = entry["cmd"]?.stringValue else { return nil }
                return ExternalAgent.Binary(archive: archive, command: command, args: strings(entry["args"]), sha256: entry["sha256"]?.stringValue)
            }
            if !builds.isEmpty { binary = .binary(builds) }
        }
        // The agent's own binary first: it needs no Node or Python on the host; the package where it has no build.
        guard let kind = binary ?? package else { return nil }
        return ExternalAgent(
            id: id, name: name, version: item["version"]?.stringValue ?? "", description: item["description"]?.stringValue ?? "",
            website: item["website"]?.stringValue ?? item["repository"]?.stringValue, distribution: kind, fallback: binary == nil ? nil : package
        )
    }

    /// OpenAI's Codex as OpenAI builds it — one binary per platform from its GitHub releases, checked against the
    /// SHA-256 GitHub lists — started as `codex app-server`, which `CodexAppServerSession` speaks: Codex without the
    /// codex-acp adapter, so without Node. Used where the host has no `codex` of its own.
    public static let codex: ExternalAgent = {
        let release = "https://github.com/openai/codex/releases/download/rust-v0.174.0"
        // Codex's own build, then its code-mode host: since 0.174 Codex runs its tools — the shell, reading files —
        // through `codex-code-mode-host`, a release asset of its own; without it an agent can't touch the repository.
        let builds = [
            ("darwin-aarch64", "aarch64-apple-darwin", "129aec211a2fcaffc7292fca4b7d9a413daa87b1cb562b83b31ed3058bb222d0", "d4d09c74f279325169f886aff4d0e0640a2131ce23d6d473be8fc9ea5409f058"),
            ("darwin-x86_64", "x86_64-apple-darwin", "aa52912c59d71e6bfd61ec8af2b5da193a36a333fb54bb81cc2a51da45d5957c", "782174065dfcc0f995354207a3c2f164071754d9550f2ff83277bd9a01c9d7d6"),
            ("linux-aarch64", "aarch64-unknown-linux-musl", "0e9d1672dababe7ff0acdb78126d44faefaba7481805e7f1adad6f96e371275f", "3aa036ef5704bd69b6a879a2cd660269fb34419423773fbbe0fe491109b25198"),
            ("linux-x86_64", "x86_64-unknown-linux-musl", "f724403204e9c42ce4d4f7d4a3de15b1d7aadb267cd0dd86e1f8d6e6da54aca1", "9cdd310f36f72e7cab61856a9e21820512235bd41923eab1f86cf73623d11e74"),
        ]
        var platforms: [String: ExternalAgent.Binary] = [:]
        for (platform, target, sha, hostSHA) in builds {
            // Each archive holds one file named for its target.
            let host = ExternalAgent.Companion(archive: "\(release)/codex-code-mode-host-\(target).tar.gz", sha256: hostSHA,
                                               file: "codex-code-mode-host-\(target)", name: "codex-code-mode-host")
            platforms[platform] = ExternalAgent.Binary(archive: "\(release)/codex-\(target).tar.gz", command: "./codex-\(target)", args: ["app-server"], sha256: sha,
                                                       companions: [host])
        }
        return ExternalAgent(id: "codex", name: "Codex", version: "0.174.0", description: "OpenAI's Codex, through its own app-server.",
                             website: "https://github.com/openai/codex", distribution: .binary(platforms))
    }()

    /// The agents AI Studio knows without the registry, for when it can't be reached: those run with npx.
    public static let builtIn: [ExternalAgent] = [
        ExternalAgent(id: "claude-acp", name: "Claude Agent", version: "0.110.0", description: "Anthropic's Claude Code agent, through its ACP adapter.",
                      website: "https://github.com/agentclientprotocol/claude-agent-acp",
                      distribution: .npx(package: "@agentclientprotocol/claude-agent-acp@0.110.0", args: [], env: [:])),
        ExternalAgent(id: "codex-acp", name: "Codex", version: "2.12.0", description: "OpenAI's Codex agent, through its ACP adapter.",
                      website: "https://github.com/agentclientprotocol/codex-acp",
                      distribution: .npx(package: "@agentclientprotocol/codex-acp@2.12.0", args: [], env: [:])),
        ExternalAgent(id: "gemini", name: "Gemini CLI", version: "0.71.1", description: "Google's Gemini CLI in ACP mode.",
                      website: "https://github.com/google-gemini/gemini-cli",
                      distribution: .npx(package: "@google/gemini-cli@0.71.1", args: ["--acp"], env: [:])),
        ExternalAgent(id: "github-copilot-cli", name: "GitHub Copilot", version: "1.0.115", description: "GitHub Copilot's CLI in ACP mode.",
                      website: "https://github.com/github/copilot-cli",
                      distribution: .npx(package: "@github/copilot@1.0.115", args: ["--acp"], env: [:])),
        ExternalAgent(id: "qwen-code", name: "Qwen Code", version: "0.28.4", description: "Qwen Code in ACP mode.",
                      website: "https://github.com/QwenLM/qwen-code",
                      distribution: .npx(package: "@qwen-code/qwen-code@0.28.4", args: ["--acp", "--experimental-skills"], env: [:])),
    ]

    /// The registry's platform name for a host's `uname -sm`: `Darwin arm64` is `darwin-aarch64`.
    public static func platform(uname: String) -> String? {
        let words = uname.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 2 else { return nil }
        let system = words[0] == "darwin" ? "darwin" : words[0] == "linux" ? "linux" : nil
        let machine = ["arm64", "aarch64"].contains(words[1]) ? "aarch64" : ["x86_64", "amd64"].contains(words[1]) ? "x86_64" : nil
        guard let system, let machine else { return nil }
        return "\(system)-\(machine)"
    }
}
