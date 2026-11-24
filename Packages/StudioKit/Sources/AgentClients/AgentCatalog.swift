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
    }

    public let id: String
    public let name: String
    public let version: String
    public let description: String
    public let website: String?
    public let distribution: Distribution

    /// The environment variable an API key goes in, for agents that take one instead of a login.
    public var apiKeyVariable: String? {
        switch id {
        case "claude-acp": "ANTHROPIC_API_KEY"
        case "codex-acp": "OPENAI_API_KEY"
        case "gemini": "GEMINI_API_KEY"
        case "qwen-code": "OPENAI_API_KEY"
        default: nil
        }
    }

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
        switch distribution {
        case .npx(let package, let args, let env):
            return exports(env) + line(["npx", "-y", package] + args)
        case .uvx(let package, let args, let env):
            return exports(env) + line(["uvx", package] + args)
        case .binary(let platforms):
            guard let binary = platforms[platform] else { return nil }
            let path = "\(installFolder)/\(binary.command.hasPrefix("./") ? String(binary.command.dropFirst(2)) : binary.command)"
            return "\"\(path)\"" + (binary.args.isEmpty ? "" : " " + line(binary.args))
        }
    }

    private func exports(_ env: [String: String]) -> String {
        env.sorted { $0.key < $1.key }.map { "\($0.key)='\($0.value)' " }.joined()
    }

    /// A shell script that installs the agent on a host of `platform`, or checks what it needs is there:
    /// Node for npx agents, uv for uvx ones; a binary is downloaded, checked against its SHA-256 and unpacked.
    public func installScript(platform: String) -> String? {
        switch distribution {
        case .npx(let package, _, _):
            // Into npm's cache only: nothing of the package runs until the agent starts.
            return "command -v npx >/dev/null || { echo 'Node.js (npx) is needed on this host.' >&2; exit 3; }; npm cache add \(package) >/dev/null && echo ready"
        case .uvx:
            return "command -v uvx >/dev/null || { echo 'uv (uvx) is needed on this host.' >&2; exit 3; }; echo ready"
        case .binary(let platforms):
            guard let binary = platforms[platform] else { return nil }
            let folder = "\"\(installFolder)\""
            var steps = [
                "mkdir -p \(folder)",
                "cd \(folder)",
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
            steps += [unpack, "rm -f download", "echo ready"]
            return steps.joined(separator: " && ")
        }
    }

    /// Whether the agent is installed: a binary agent's command exists; npx and uvx agents need only their runner.
    public func checkScript(platform: String) -> String {
        switch distribution {
        case .npx: "command -v npx >/dev/null && echo yes || echo no"
        case .uvx: "command -v uvx >/dev/null && echo yes || echo no"
        case .binary(let platforms):
            if let binary = platforms[platform] {
                "test -x \"\(installFolder)/\(binary.command.hasPrefix("./") ? String(binary.command.dropFirst(2)) : binary.command)\" && echo yes || echo no"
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
        let kind: ExternalAgent.Distribution
        if let npx = distribution["npx"], let package = npx["package"]?.stringValue {
            kind = .npx(package: package, args: strings(npx["args"]), env: env(npx["env"]))
        } else if let uvx = distribution["uvx"], let package = uvx["package"]?.stringValue {
            kind = .uvx(package: package, args: strings(uvx["args"]), env: env(uvx["env"]))
        } else if let binary = distribution["binary"]?.objectValue {
            kind = .binary(binary.compactMapValues { entry in
                guard let archive = entry["archive"]?.stringValue, let command = entry["cmd"]?.stringValue else { return nil }
                return ExternalAgent.Binary(archive: archive, command: command, args: strings(entry["args"]), sha256: entry["sha256"]?.stringValue)
            })
        } else {
            return nil
        }
        return ExternalAgent(
            id: id, name: name, version: item["version"]?.stringValue ?? "", description: item["description"]?.stringValue ?? "",
            website: item["website"]?.stringValue ?? item["repository"]?.stringValue, distribution: kind
        )
    }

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
