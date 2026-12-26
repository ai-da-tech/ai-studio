import AgentKit
import Environments
import Foundation

/// Follow a published TCP port across restarts. A replacement must match the Compose
/// project, service and replica, or the exact standalone container name and image.
struct SandboxDebugPort: Equatable, Sendable {
    private enum Identity: Hashable, Sendable {
        case compose(project: String, service: String, replica: Int)
        case standalone(name: String, image: String)
    }

    let container: String
    let service: Int
    private let identity: Identity?
    private let binding: String

    private struct Publication {
        let target: SandboxDebugPort
        let port: Int
    }

    private static let command = #"""
    docker ps --no-trunc --format '{{.ID}}|{{.Names}}|{{.Image}}|{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.service"}}|{{.Label "com.docker.compose.container-number"}}|{{.Ports}}'
    """#

    static func find(_ configuration: DebugConfiguration, on host: SandboxHost) async -> Self? {
        guard case .connect(let address, let port) = try? DebugAdapters.start(for: configuration, onMac: false),
              let listing = try? await host.run(command, in: "/tmp", timeout: .seconds(5)),
              listing.status == 0 else { return nil }
        return match(listing.output, port: port, ipv6: address == "::1")
    }

    private static func publications(_ listing: String) -> [Publication] {
        guard !listing.contains("bytes of output left out") else { return [] }
        var result: [Publication] = []
        for line in listing.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 7, fields[0].count == 64, fields[0].allSatisfy(\.isHexDigit) else { continue }
            let identity: Identity?
            if !fields[3].isEmpty, !fields[4].isEmpty, let replica = Int(fields[5]), replica > 0 {
                identity = .compose(project: fields[3], service: fields[4], replica: replica)
            } else if fields[3...5].allSatisfy(\.isEmpty), !fields[1].isEmpty, !fields[2].isEmpty {
                identity = .standalone(name: fields[1], image: fields[2])
            } else { identity = nil }

            for mapping in fields[6].split(separator: ",") {
                let parts = mapping.trimmingCharacters(in: .whitespaces).components(separatedBy: "->")
                guard parts.count == 2, let colon = parts[0].lastIndex(of: ":"),
                      let port = Int(parts[0][parts[0].index(after: colon)...]), (1...65535).contains(port),
                      parts[1].hasSuffix("/tcp"), let service = Int(parts[1].dropLast(4)), (1...65535).contains(service)
                else { continue }
                let binding = String(parts[0][..<colon])
                guard ["127.0.0.1", "0.0.0.0", "[::1]", "[::]"].contains(binding) else { continue }
                let target = Self(container: fields[0], service: service, identity: identity, binding: binding)
                result.append(Publication(target: target, port: port))
            }
        }
        return result
    }

    static func match(_ listing: String, port: Int, ipv6: Bool = false) -> Self? {
        let rows = publications(listing).filter { $0.port == port && $0.target.binding.hasPrefix("[") == ipv6 }
        return rows.count == 1 ? rows[0].target : nil
    }

    func publishedPort(in listing: String) -> Int? {
        let rows = Self.publications(listing).filter { $0.target.service == service && $0.target.binding == binding }
        let original = rows.filter { $0.target.container == container }
        if !original.isEmpty { return original.count == 1 ? original[0].port : nil }
        guard let identity else { return nil }
        let replacements = rows.filter { $0.target.identity == identity }
        return replacements.count == 1 ? replacements[0].port : nil
    }

    func resolve(_ configuration: DebugConfiguration, on host: any ProjectHost) async throws -> DebugConfiguration {
        let reply = try await host.run(Self.command, in: "/tmp", timeout: .seconds(5))
        guard reply.status == 0, let port = publishedPort(in: reply.output),
              var arguments = configuration.arguments.objectValue else {
            throw DAPError(String(localized: "The original container has no unique debugger port."))
        }
        if configuration.type != "go", var connect = arguments["connect"]?.objectValue {
            connect["port"] = .number(Double(port))
            arguments["connect"] = .object(connect)
        } else {
            arguments["port"] = .number(Double(port))
        }
        return configuration.with(arguments: .object(arguments))
    }
}
