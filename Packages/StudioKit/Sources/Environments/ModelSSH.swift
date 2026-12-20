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
