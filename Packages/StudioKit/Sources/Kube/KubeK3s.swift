import Foundation
import MCPKit

/// k3s on the user's own servers over SSH, as the user's kuberneties extension installs it: k3s's installer
/// (get.k3s.io) runs on the server in a terminal, where the host's key is accepted and sudo asks its password; the
/// admin kubeconfig and the join token are left in the user's ~/.kube there (mode 600) and fetched with a key
/// login, workers join with the token, and the copies are removed. The kubeconfig is pointed at the address the
/// user gave, its `default` names become the context's, and it joins the Mac's as an import does.
public enum KubeK3s {
    public struct Options: Sendable, Equatable {
        /// The server: host, user@host or an alias from ~/.ssh/config.
        public var server: String
        public var port: Int?
        /// Where the API server is reached from this Mac; it goes into its certificate and the kubeconfig.
        public var address: String
        /// SSH destinations of the workers.
        public var workers: [String]
        /// "stable", "latest" or a version such as v1.31.4+k3s1.
        public var channel: String
        public var traefik: Bool
        public var context: String
        /// More ssh options, before the destination (`-F file`); for tests.
        public var sshOptions: [String]

        public init(server: String, port: Int? = nil, address: String, workers: [String] = [], channel: String = "stable",
                    traefik: Bool = true, context: String, sshOptions: [String] = []) {
            self.server = server
            self.port = port
            self.address = address
            self.workers = workers
            self.channel = channel
            self.traefik = traefik
            self.context = context
            self.sshOptions = sshOptions
        }

        /// The API server's URL for the workers.
        public var serverURL: String { "https://\(KubeK3s.bracketed(address)):6443" }
    }

    static let kubeconfigCopy = "~/.kube/ai-studio-k3s.yaml"
    static let tokenCopy = "~/.kube/ai-studio-k3s-token"

    // MARK: Names

    /// The host of an ssh destination: `ubuntu@10.0.0.5` → `10.0.0.5`.
    public static func host(of destination: String) -> String {
        destination.split(separator: "@").last.map(String.init) ?? destination
    }

    /// The context offered for a server: `k3s-` and its host, in the characters a name may have.
    public static func suggestedContext(for destination: String) -> String {
        let host = host(of: destination).lowercased()
        let cleaned = String(host.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" })
        return "k3s-\(cleaned)"
    }

    /// Whether `text` can be an ssh destination: letters, digits and `.@:_-`, not starting with `-`.
    public static func isDestination(_ text: String) -> Bool {
        !text.isEmpty && !text.hasPrefix("-") && text.allSatisfy { $0.isLetter || $0.isNumber || ".@:_-".contains($0) }
    }

    /// The workers in what was typed, apart by spaces or commas; nil when one can't be a destination.
    public static func workers(in text: String) -> [String]? {
        let list = text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
        return list.allSatisfy(isDestination) ? list : nil
    }

    /// Whether `channel` is one of k3s's channels or a version (`v1.31.4+k3s1`).
    public static func isChannel(_ channel: String) -> Bool {
        if ["stable", "latest", "testing"].contains(channel) { return true }
        return channel.hasPrefix("v") && channel.dropFirst().first?.isNumber == true
            && channel.allSatisfy { $0.isLetter || $0.isNumber || ".+-".contains($0) }
    }

    static func bracketed(_ address: String) -> String {
        address.contains(":") && !address.hasPrefix("[") ? "[\(address)]" : address
    }

    // MARK: Scripts

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func installEnvironment(_ channel: String) -> String {
        channel.hasPrefix("v") ? "INSTALL_K3S_VERSION=\(quote(channel))" : "INSTALL_K3S_CHANNEL=\(quote(channel.isEmpty ? "stable" : channel))"
    }

    /// Installs the server and leaves the kubeconfig and token for a key login to read.
    public static func serverScript(_ options: Options) -> String {
        [
            "set -e",
            #"SUDO=""; if [ "$(id -u)" -ne 0 ]; then SUDO=sudo; fi"#,
            #"echo "Installing k3s on $(hostname)…""#,
            "curl -sfL https://get.k3s.io | $SUDO env \(installEnvironment(options.channel)) sh -s - server --tls-san \(quote(options.address)) --write-kubeconfig-mode 600\(options.traefik ? "" : " --disable traefik")",
            "mkdir -p ~/.kube && chmod 700 ~/.kube",
            "$SUDO cat /etc/rancher/k3s/k3s.yaml > \(kubeconfigCopy)",
            "$SUDO cat /var/lib/rancher/k3s/server/node-token > \(tokenCopy)",
            "chmod 600 \(kubeconfigCopy) \(tokenCopy)",
            #"echo "Waiting for the node to be ready…""#,
            #"for i in $(seq 1 60); do if $SUDO k3s kubectl get nodes 2>/dev/null | grep -q " Ready"; then break; fi; sleep 2; done"#,
            "$SUDO k3s kubectl get nodes",
        ].joined(separator: "\n")
    }

    /// Joins a worker to the server with its token.
    public static func workerScript(serverURL: String, token: String, channel: String) -> String {
        [
            "set -e",
            #"SUDO=""; if [ "$(id -u)" -ne 0 ]; then SUDO=sudo; fi"#,
            #"echo "Joining $(hostname) to the cluster…""#,
            "curl -sfL https://get.k3s.io | $SUDO env \(installEnvironment(channel)) K3S_URL=\(quote(serverURL)) K3S_TOKEN=\(quote(token)) sh -s - agent",
        ].joined(separator: "\n")
    }

    /// ssh's arguments: `-t` for a terminal where sudo can ask, else a key login that never asks.
    public static func sshArguments(_ destination: String, options: Options, interactive: Bool) -> [String] {
        (interactive ? ["-t"] : ["-o", "BatchMode=yes"]) + (options.port.map { ["-p", String($0)] } ?? [])
            + ["-o", "StrictHostKeyChecking=accept-new"] + options.sshOptions + [destination]
    }

    /// The command a terminal runs: the script under `sh -c`, then a line saying how it ended.
    public static func terminalCommand(_ destination: String, script: String, options: Options) -> [String] {
        let remote = "sh -c \(quote(script)); status=$?; echo; if [ $status -eq 0 ]; then echo '✔ Done.'; else echo \"✖ Failed with exit code $status.\"; fi; exit $status"
        return ["/usr/bin/ssh"] + sshArguments(destination, options: options, interactive: true) + [remote]
    }

    // MARK: The kubeconfig

    /// k3s's kubeconfig (as JSON, as kubectl shows it) pointed at `address` with its cluster, user and context
    /// named after `context`.
    public static func rewrite(_ kubeconfig: [String: Any], address: String, context: String) -> [String: Any] {
        var file = kubeconfig
        let host = bracketed(address)
        file["clusters"] = (file["clusters"] as? [[String: Any]] ?? []).map { entry in
            var entry = entry
            var cluster = entry["cluster"] as? [String: Any] ?? [:]
            if let server = cluster["server"] as? String {
                cluster["server"] = server.replacing(/\/\/(127\.0\.0\.1|localhost|\[::1\])(?<port>:\d+)?/) { match in "//\(host)\(match.output.port ?? "")" }
            }
            entry["cluster"] = cluster
            entry["name"] = context
            return entry
        }
        file["users"] = (file["users"] as? [[String: Any]] ?? []).map { entry in
            var entry = entry
            entry["name"] = "\(context)-admin"
            return entry
        }
        file["contexts"] = (file["contexts"] as? [[String: Any]] ?? []).map { entry in
            var entry = entry
            var inner = entry["context"] as? [String: Any] ?? [:]
            inner["cluster"] = context
            inner["user"] = "\(context)-admin"
            entry["context"] = inner
            entry["name"] = context
            return entry
        }
        file["current-context"] = context
        return file
    }

    // MARK: Running

    /// Reads a file the server script left, over a key login.
    static func fetch(_ path: String, options: Options) async throws -> String {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = MCPConnection.toolPath
        do {
            return try await KubeLocalClusters.run(URL(filePath: "/usr/bin/ssh"), sshArguments(options.server, options: options, interactive: false) + ["cat \(path)"],
                                                   environment: environment, line: nil)
        } catch let failure as KubeConfig.Failure {
            throw KubeConfig.Failure(message: failure.message + "\n" + String(localized: "Reading what the installer left needs a key login to \(options.server)."))
        }
    }

    /// The join token the server script left.
    public static func token(_ options: Options) async throws -> String {
        try await fetch(tokenCopy, options: options).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The kubeconfig the server script left, pointed at the address and named, as JSON text for the import.
    public static func kubeconfig(_ options: Options) async throws -> String {
        let text = try await fetch(kubeconfigCopy, options: options)
        let fileManager = FileManager.default
        let work = fileManager.temporaryDirectory.appending(path: "ai-studio-k3s-\(UUID().uuidString)")
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: work) }
        let file = work.appending(path: "kubeconfig")
        try Data(text.utf8).write(to: file)
        let json = rewrite(try await KubeConfigImport.view(file), address: options.address, context: options.context)
        return String(decoding: try JSONSerialization.data(withJSONObject: json, options: .withoutEscapingSlashes), as: UTF8.self)
    }

    /// Removes the copies of the kubeconfig and the token from the server.
    public static func cleanUp(_ options: Options) async {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = MCPConnection.toolPath
        _ = try? await KubeLocalClusters.run(URL(filePath: "/usr/bin/ssh"), sshArguments(options.server, options: options, interactive: false)
                                             + ["rm -f \(kubeconfigCopy) \(tokenCopy)"], environment: environment, line: nil)
    }
}
