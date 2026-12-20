import BuiltinTools
import Foundation

/// Dedicated connections prevent a pre-existing control socket from bypassing host-key checks.
public struct ModelSSH: Sendable {
    let host: SSHHost
    static let executable = "/Applications/AIStudio.app/Contents/MacOS/AIStudio"

    public init(_ host: SSHHost) throws {
        guard !host.host.isEmpty, !host.host.hasPrefix("-"), !host.host.contains(where: { $0.isWhitespace || $0.isNewline }),
              !host.host.utf8.contains(0) else { throw CocoaError(.validationMissingMandatoryProperty) }
        self.host = host
    }

    var options: [String] {
        ["-S", "none", "-o", "ControlMaster=no", "-o", "StrictHostKeyChecking=yes", "-o", "ForwardAgent=no",
         "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3", "-o", "ExitOnForwardFailure=yes"]
        + host.options.filterOptions(excluding: ["StrictHostKeyChecking", "ControlMaster", "ControlPath", "ControlPersist"])
    }

    public func perform(_ payload: Data) async throws -> String {
        let arguments = options + ["-T", "-o", "ClearAllForwardings=yes", host.host, "exec " + Self.executable + " model-host"]
        let result = try await ProcessRunner.run("/usr/bin/ssh", arguments, environment: host.environment,
                                                 timeout: .seconds(7200), limit: 65536, input: payload)
        guard result.status == 0, !result.timedOut else { throw HostFailure(result.output) }
        return result.output
    }

    public static func tunnelReady(local: Int) async -> Bool {
        guard (1024...65535).contains(local),
              let url = URL(string: "http://127.0.0.1:\(local)/health") else { return false }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        guard let (bytes, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, response.url == url,
              let data = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return false }
        return data["status"] as? String == "ok"
    }

    public enum RemoteHealth: Sendable, Equatable {
        case ready, unavailable, missingCurl, connectionFailed
    }

    public enum ForwardFailure: Sendable, Equatable {
        case prohibited, refused, channel

        /// OpenSSH may omit the cause. Only an explicit policy rejection confirms a restriction.
        static func latest(in output: String) -> Self? {
            for line in output.split(whereSeparator: \.isNewline).reversed() {
                guard line.hasPrefix("channel "), let separator = line.firstIndex(of: ":"),
                      Int(line.dropFirst(8).prefix(while: { $0 != ":" })) != nil else { continue }
                let detail = line[separator...]
                if detail.hasPrefix(": open failed: administratively prohibited") { return .prohibited }
                if detail.hasPrefix(": open failed: connect failed: Connection refused") { return .refused }
                if detail.hasPrefix(": open failed: connect failed: ") { return .channel }
            }
            return nil
        }
    }

    public struct ForwardDiagnostics: Sendable {
        private var pending = ""
        public init() {}

        public mutating func consume(_ chunk: String) -> ForwardFailure? {
            guard let end = chunk.lastIndex(where: { $0.isNewline }) else {
                pending = String((pending + chunk).suffix(512))
                return nil
            }
            let complete = pending + chunk[...end]
            pending = String(chunk[chunk.index(after: end)...].suffix(512))
            return ForwardFailure.latest(in: complete)
        }
    }

    func healthArguments(port: Int) throws -> [String] {
        guard (1024...65535).contains(port) else { throw URLError(.badURL) }
        let check = "exec /usr/bin/curl -q --noproxy '*' --max-time 4 --max-filesize 16384 -fs http://127.0.0.1:\(port)/health"
        return options + ["-T", "-o", "ClearAllForwardings=yes", host.host, check]
    }

    /// Probe only the selected server's loopback health endpoint. Never show raw response bodies.
    public func remoteHealth(port: Int) async throws -> RemoteHealth {
        let result = try await ProcessRunner.run("/usr/bin/ssh", healthArguments(port: port),
                                                environment: host.environment, timeout: .seconds(25), limit: 16384)
        try Task.checkCancellation()
        if result.timedOut || result.status == 255 { return .connectionFailed }
        if result.status == 127 { return .missingCurl }
        guard result.status == 0,
              let object = try? JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any],
              object["status"] as? String == "ok" else { return .unavailable }
        return .ready
    }

    func arguments(local: Int, remote: Int, start: Data?) throws -> [String] {
        guard (1024...65535).contains(local), (1024...65535).contains(remote) else { throw URLError(.badURL) }
        let forward = ["-L", "127.0.0.1:\(local):127.0.0.1:\(remote)"]
        guard let start else { return options + forward + ["-N", host.host] }
        guard start.count <= 16384 else { throw CocoaError(.fileReadTooLarge) }
        let command = "exec " + Self.executable + " model-host " + Shell.quote(start.base64EncodedString())
        return options + forward + ["-tt", host.host, command]
    }

    public func connect(local: Int, remote: Int, start: Data?) throws -> RunningCommand {
        RunningCommand(executable: "/usr/bin/ssh", arguments: try arguments(local: local, remote: remote, start: start),
                       environment: host.environment)
    }
}

private extension Array where Element == String {
    func filterOptions(excluding names: Set<String>) -> [String] {
        var result: [String] = []
        var index = 0
        while index < count {
            if self[index] == "-o", index + 1 < count,
               let name = self[index + 1].split(separator: "=").first, names.contains(String(name)) {
                index += 2
            } else {
                result.append(self[index])
                index += 1
            }
        }
        return result
    }
}
