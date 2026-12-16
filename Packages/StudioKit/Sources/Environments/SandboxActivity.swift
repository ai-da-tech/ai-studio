import Foundation

/// What runs in a Docker Sandbox and what it sends and receives, read in one `sbx exec`: its processes with their
/// processor time, memory and age, each one's TCP connections with the bytes through them, the ports listened on,
/// and the sandbox's own counters — processor, memory, traffic. Two readings a few seconds apart give the rates.
///
/// Everything a sandbox sends leaves through sbx's proxy on the Mac, so a connection's other end is always the
/// proxy: which hosts were reached is in `SandboxNetwork.requests`, how much and by whom is here.
public struct SandboxActivity: Sendable, Equatable {
    public struct Process: Identifiable, Sendable, Equatable {
        public var id: Int { pid }
        public let pid: Int
        public let parent: Int
        public let user: String
        public let name: String
        public let command: String
        /// Resident memory, bytes.
        public let memory: Int64
        /// Seconds since it started.
        public let age: Int
        /// Processor time used since it started, in clock ticks; nil when /proc didn't say.
        public let ticks: Int64?
        /// The processor share over its whole life, as ps gives it, % of one core: the rate until a second reading.
        public let lifetimeCPU: Double
        public var connections: Int = 0
        public var sent: Int64 = 0
        public var received: Int64 = 0
        /// The ports it listens on, as `tcp 8080` / `udp 53`.
        public var ports: [Port] = []

        public init(pid: Int, parent: Int, user: String, name: String, command: String, memory: Int64, age: Int, ticks: Int64?, lifetimeCPU: Double) {
            self.pid = pid
            self.parent = parent
            self.user = user
            self.name = name
            self.command = command
            self.memory = memory
            self.age = age
            self.ticks = ticks
            self.lifetimeCPU = lifetimeCPU
        }
    }

    public struct Port: Sendable, Hashable, Comparable {
        public let isUDP: Bool
        public let address: String
        public let number: Int

        public var label: String { "\(isUDP ? "udp" : "tcp") \(number)" }
        /// Whether only the sandbox itself reaches it.
        public var isLoopback: Bool { address.hasPrefix("127.") || address == "[::1]" || address == "::1" }

        public static func < (lhs: Port, rhs: Port) -> Bool { (lhs.number, lhs.isUDP ? 1 : 0) < (rhs.number, rhs.isUDP ? 1 : 0) }
    }

    public var processes: [Process] = []
    /// Bytes through the sandbox's own network interfaces since it started, its containers' bridges left out.
    public var received: Int64 = 0
    public var sent: Int64 = 0
    /// The sandbox's processors' busy and total time, in clock ticks, as `/proc/stat` adds them up.
    public var busyTicks: Int64 = 0
    public var totalTicks: Int64 = 0
    public var cores = 1
    public var clockTicks = 100
    /// Bytes of memory.
    public var memoryTotal: Int64 = 0
    public var memoryAvailable: Int64 = 0
    /// When it was read, on this Mac's clock.
    public var date = Date()

    public init() {}

    // MARK: Rates between two readings

    /// Each process's processor share since `earlier`, % of one core; the lifetime share for one not seen then.
    public func cpu(since earlier: SandboxActivity?) -> [Int: Double] {
        let seconds = earlier.map { date.timeIntervalSince($0.date) } ?? 0
        let before = Dictionary((earlier?.processes ?? []).map { ($0.pid, $0) }) { first, _ in first }
        var shares: [Int: Double] = [:]
        for process in processes {
            if seconds > 0.5, let now = process.ticks, let old = before[process.pid], let then = old.ticks, now >= then {
                shares[process.pid] = Double(now - then) / Double(clockTicks) / seconds * 100
            } else {
                shares[process.pid] = process.lifetimeCPU
            }
        }
        return shares
    }

    /// The whole sandbox's processor share since `earlier`, % of all its cores.
    public func cpu(sinceSandbox earlier: SandboxActivity?) -> Double? {
        guard let earlier, totalTicks > earlier.totalTicks else { return nil }
        return Double(busyTicks - earlier.busyTicks) / Double(totalTicks - earlier.totalTicks) * 100
    }

    /// Bytes a second since `earlier`, received and sent; nil over a restart, when the counters began again.
    public func rates(since earlier: SandboxActivity?) -> (received: Double, sent: Double)? {
        guard let earlier, received >= earlier.received, sent >= earlier.sent else { return nil }
        let seconds = date.timeIntervalSince(earlier.date)
        guard seconds > 0.5 else { return nil }
        return (Double(received - earlier.received) / seconds, Double(sent - earlier.sent) / seconds)
    }

    public var memoryUsed: Int64 { max(0, memoryTotal - memoryAvailable) }

    // MARK: Reading

    /// The commands, as root so `ss` names every socket's process. What they print is split by `@@` lines; the shell
    /// running them names itself first, so it and its children are left out of the list.
    static let script = """
    echo "@@self $$"
    echo "@@ps"; ps -eo pid=,ppid=,user=,pcpu=,rss=,etimes=,comm=,args= 2>/dev/null | cut -c1-600
    echo "@@stat"; cat /proc/[0-9]*/stat 2>/dev/null
    echo "@@conn"; ss -tinpH state established 2>/dev/null
    echo "@@listen"; ss -tlnpH 2>/dev/null; ss -ulnpH 2>/dev/null
    echo "@@dev"; cat /proc/net/dev
    echo "@@cpu"; head -1 /proc/stat; nproc; getconf CLK_TCK
    echo "@@mem"; grep -E '^(MemTotal|MemAvailable):' /proc/meminfo
    """

    /// Reads a running sandbox; `sbx exec` would start a stopped one, so only call it for one that runs.
    public static func read(_ sandbox: String) async throws -> SandboxActivity {
        let result = try await DockerSandboxes.run(["exec", "-u", "root", sandbox, "sh", "-c", script], timeout: .seconds(20), limit: 2_000_000)
        guard result.status == 0, result.output.contains("@@ps") else {
            throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return parse(result.output)
    }

    /// Stops a process in the sandbox: TERM, or KILL when `force`.
    public static func stop(_ pid: Int, force: Bool, in sandbox: String) async throws {
        let result = try await DockerSandboxes.run(["exec", "-u", "root", sandbox, "kill", force ? "-KILL" : "-TERM", String(pid)], timeout: .seconds(20))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    // MARK: Parsing

    static func parse(_ output: String, at date: Date = Date()) -> SandboxActivity {
        var sections: [String: [Substring]] = [:]
        var current = ""
        var me: Int?
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("@@") {
                let words = line.dropFirst(2).split(separator: " ")
                current = words.first.map(String.init) ?? ""
                if current == "self", words.count > 1 { me = Int(words[1]) }
                continue
            }
            sections[current, default: []].append(line)
        }
        var activity = SandboxActivity()
        activity.date = date
        let ticks = processTicks(sections["stat"] ?? [])
        var processes = (sections["ps"] ?? []).compactMap { process($0, ticks: ticks) }
        if let me {
            // The shell that read all this, and what it ran.
            processes.removeAll { $0.pid == me || $0.parent == me }
        }
        var index = Dictionary(processes.enumerated().map { ($1.pid, $0) }) { first, _ in first }
        for (pid, connection) in connections(sections["conn"] ?? []) {
            guard let at = index[pid] else { continue }
            processes[at].connections += 1
            processes[at].sent += connection.sent
            processes[at].received += connection.received
        }
        // A port on several addresses once, by the one that lets the most in.
        for (pid, port) in listening(sections["listen"] ?? []) {
            guard let at = index[pid] else { continue }
            if let same = processes[at].ports.firstIndex(where: { $0.isUDP == port.isUDP && $0.number == port.number }) {
                if processes[at].ports[same].isLoopback, !port.isLoopback { processes[at].ports[same] = port }
                continue
            }
            processes[at].ports.append(port)
            processes[at].ports.sort()
        }
        index.removeAll()
        activity.processes = processes
        (activity.received, activity.sent) = traffic(sections["dev"] ?? [])
        let cpu = sections["cpu"] ?? []
        if let first = cpu.first {
            let numbers = first.split(separator: " ").dropFirst().compactMap { Int64($0) }
            // user nice system idle iowait irq softirq steal: idle and iowait are the rest.
            if numbers.count >= 4 {
                activity.totalTicks = numbers.prefix(8).reduce(0, +)
                activity.busyTicks = activity.totalTicks - numbers[3] - (numbers.count > 4 ? numbers[4] : 0)
            }
        }
        if cpu.count > 1, let cores = Int(cpu[1].trimmingCharacters(in: .whitespaces)), cores > 0 { activity.cores = cores }
        if cpu.count > 2, let clock = Int(cpu[2].trimmingCharacters(in: .whitespaces)), clock > 0 { activity.clockTicks = clock }
        for line in sections["mem"] ?? [] {
            let words = line.split(separator: " ")
            guard words.count >= 2, let kilobytes = Int64(words[1]) else { continue }
            if words[0] == "MemTotal:" { activity.memoryTotal = kilobytes * 1024 }
            if words[0] == "MemAvailable:" { activity.memoryAvailable = kilobytes * 1024 }
        }
        return activity
    }

    /// `pid ppid user pcpu rss etimes comm args…`.
    static func process(_ line: Substring, ticks: [Int: Int64]) -> Process? {
        let words = line.split(separator: " ", maxSplits: 7, omittingEmptySubsequences: true)
        guard words.count >= 7, let pid = Int(words[0]), let parent = Int(words[1]) else { return nil }
        let command = words.count > 7 ? String(words[7]).trimmingCharacters(in: .whitespaces) : String(words[6])
        return Process(pid: pid, parent: parent, user: String(words[2]), name: String(words[6]), command: command,
                       memory: (Int64(words[4]) ?? 0) * 1024, age: Int(words[5]) ?? 0, ticks: ticks[pid],
                       lifetimeCPU: Double(words[3]) ?? 0)
    }

    /// `/proc/<pid>/stat`: user and system time are the 12th and 13th fields after the name, which is in brackets
    /// and may hold spaces.
    static func processTicks(_ lines: [Substring]) -> [Int: Int64] {
        var ticks: [Int: Int64] = [:]
        for line in lines {
            guard let space = line.firstIndex(of: " "), let pid = Int(line[..<space]), let close = line.lastIndex(of: ")") else { continue }
            let fields = line[line.index(after: close)...].split(separator: " ")
            guard fields.count > 12, let user = Int64(fields[11]), let system = Int64(fields[12]) else { continue }
            ticks[pid] = user + system
        }
        return ticks
    }

    /// `ss -tinpH`: a line per connection naming its processes, then an indented one with its counters.
    static func connections(_ lines: [Substring]) -> [(pid: Int, connection: (sent: Int64, received: Int64))] {
        var found: [(Int, (Int64, Int64))] = []
        var owners: [Int] = []
        for line in lines {
            if line.first == "\t" || line.first == " " {
                let sent = counter("bytes_sent", in: line), received = counter("bytes_received", in: line)
                // A socket shared by several processes counts once, for the first.
                if let pid = owners.first { found.append((pid, (sent, received))) }
                owners = []
            } else if !line.isEmpty {
                if let pid = owners.first { found.append((pid, (0, 0))) }
                owners = pids(in: line)
            }
        }
        if let pid = owners.first { found.append((pid, (0, 0))) }
        return found.map { (pid: $0.0, connection: (sent: $0.1.0, received: $0.1.1)) }
    }

    /// `ss -tlnpH` and `ss -ulnpH`: `State Recv-Q Send-Q Local Peer users:(…)`.
    static func listening(_ lines: [Substring]) -> [(pid: Int, port: Port)] {
        lines.flatMap { line -> [(pid: Int, port: Port)] in
            let words = line.split(separator: " ")
            guard words.count >= 5 else { return [] }
            let local = String(words[3])
            guard let colon = local.lastIndex(of: ":"), let number = Int(local[local.index(after: colon)...]) else { return [] }
            let port = Port(isUDP: words[0] == "UNCONN", address: String(local[..<colon]), number: number)
            return pids(in: line).prefix(1).map { (pid: $0, port: port) }
        }
    }

    /// The `pid=N` in `users:(("curl",pid=308,fd=4),…)`.
    static func pids(in line: Substring) -> [Int] {
        var found: [Int] = []
        var rest = line[...]
        while let range = rest.range(of: "pid=") {
            let digits = rest[range.upperBound...].prefix { $0.isNumber }
            if let pid = Int(digits), !found.contains(pid) { found.append(pid) }
            rest = rest[range.upperBound...]
        }
        return found
    }

    static func counter(_ name: String, in line: Substring) -> Int64 {
        guard let range = line.range(of: name + ":") else { return 0 }
        return Int64(line[range.upperBound...].prefix { $0.isNumber }) ?? 0
    }

    /// `/proc/net/dev`, summed over the interfaces but the loopback and Docker's bridges inside the sandbox, whose
    /// traffic also passes its own interface.
    static func traffic(_ lines: [Substring]) -> (received: Int64, sent: Int64) {
        var received: Int64 = 0, sent: Int64 = 0
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name != "lo", !name.hasPrefix("docker"), !name.hasPrefix("br-"), !name.hasPrefix("veth") else { continue }
            let numbers = line[line.index(after: colon)...].split(separator: " ").compactMap { Int64($0) }
            guard numbers.count >= 9 else { continue }
            received += numbers[0]
            sent += numbers[8]
        }
        return (received, sent)
    }
}
