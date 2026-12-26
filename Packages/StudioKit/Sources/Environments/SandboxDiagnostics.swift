import Foundation

/// A one-shot local snapshot. No container logs, environment variables or network probes.
public struct SandboxDiagnostics: Sendable {
    public struct Resource: Sendable {
        public let available: Int64
        public let total: Int64
        public var low: Bool { available < total / 10 }
    }

    public struct Container: Identifiable, Sendable {
        public let id: String
        public let name: String
        public let status: String
        public let ports: String
        public let attention: Bool
    }

    public private(set) var memory: Resource?
    public private(set) var disk: Resource?
    public private(set) var dockerDisk: Resource?
    public private(set) var engine: String?
    public private(set) var compose: String?
    public private(set) var containers: [Container] = []
    public private(set) var listed = false

    public static func read(from host: SandboxHost) async throws -> Self {
        let script = #"""
        export LC_ALL=C
        awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END {print "ram",t,a}' /proc/meminfo
        df -Pk / | awk 'NR==2 {print "disk",$2,$4}'
        df -Pk /var/lib/docker 2>/dev/null | awk 'NR==2 {print "dockerDisk",$2,$4}'
        docker version --format 'engine {{.Server.Version}}' 2>/dev/null
        v=$(docker compose version --short 2>/dev/null) && echo "compose $v"
        docker ps -a --format 'container|{{.ID}}|{{.Names}}|{{.State}}|{{.Status}}|{{.Ports}}' 2>/dev/null && echo listed
        echo snapshot-end
        """#
        let result = try await host.run(script, in: "/tmp", timeout: .seconds(15))
        guard !result.timedOut, result.status == 0, result.output.contains("snapshot-end"),
              !result.output.contains("bytes of output left out") else {
            throw HostFailure(String(localized: "Sandbox diagnostics are incomplete. Try again."))
        }
        return Self(result.output)
    }

    init(_ output: String) {
        for line in output.split(whereSeparator: \.isNewline) {
            if line == "listed" { listed = true; continue }
            if line.hasPrefix("container|") {
                let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                guard fields.count == 6 else { continue }
                let problem = ["dead", "restarting", "paused"].contains(fields[3]) || fields[4].contains("(unhealthy)")
                    || (fields[3] == "exited" && !fields[4].hasPrefix("Exited (0)"))
                containers.append(Container(id: fields[1], name: fields[2], status: fields[4], ports: fields[5], attention: problem))
                continue
            }
            let parts = line.split(separator: " ")
            guard parts.count >= 2 else { continue }
            if parts[0] == "engine" { engine = String(parts[1]); continue }
            if parts[0] == "compose" { compose = String(parts[1]); continue }
            guard parts.count == 3, let total = Int64(parts[1]), let free = Int64(parts[2]),
                  total > 0, total <= Int64.max / 1024, (0...total).contains(free) else { continue }
            let resource = Resource(available: free * 1024, total: total * 1024)
            switch parts[0] {
            case "ram": memory = resource
            case "disk": disk = resource
            case "dockerDisk": dockerDisk = resource
            default: break
            }
        }
        containers.sort { $0.attention != $1.attention ? $0.attention : $0.name < $1.name }
    }
}
