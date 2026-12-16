@testable import Environments
import Foundation
import Testing

/// What `SandboxActivity.script` printed in a shell kit sandbox, with a download and a web server running.
private func reading(curlTicks: Int, received: Int, eth0Received: Int, busy: Int, total: Int) -> String {
    """
      ✓ sandbox probe — started
    @@self 311
    @@ps
          1       0 agent     0.0  1664      22 sh              sh -c trap 'kill -TERM -1; wait' TERM; sleep infinity & wait
         17       1 root      0.5 97344      22 dockerd         dockerd
        270       1 agent     2.2 28832       7 python3         python3 -m http.server 8123
        308       1 agent     1.0  4096       3 curl            curl -sL -o /dev/null https://github.com/git/git/archive/refs/heads/master.tar.gz
        311       0 root      0.0  1600       0 sh              sh -c echo "@@self $$"
        312     311 root      0.0  3840       0 ps              ps -eo pid=,ppid=,user=,pcpu=,rss=,etimes=,comm=,args=
    @@stat
    1 (sh) S 0 1 1 0 -1 4194560 87 3006 4 2 0 0 10 1 20 0 1 0 10 2621440 64
    17 (dockerd) S 1 16 16 0 -1 4194560 3102 13342 35 20 10 3 6 0 20 0 16 0 21 2526396416 5705
    308 (curl worker) S 1 1 1 0 -1 4194560 64 0 14 0 \(curlTicks) 5 0 0 20 0 1 0 14 3129344 98
    @@conn
    0      0      [fd8f:12c9:f37a::3]:57722 [fd8f:12c9:f37a::2]:3128 users:(("curl",pid=308,fd=4))
    \t bbr wscale:7,10 rto:204 bytes_sent:1929 bytes_acked:1930 bytes_received:8162 segs_out:12
    70804  0      [fd8f:12c9:f37a::3]:57738 [fd8f:12c9:f37a::2]:3128 users:(("curl",pid=308,fd=5))
    \t bbr wscale:7,10 rto:204 bytes_sent:2180 bytes_acked:2181 bytes_received:\(received) segs_out:207
    0      0      127.0.0.1:8123 127.0.0.1:40000 users:(("python3",pid=270,fd=4),("python3",pid=271,fd=4))
    \t cubic bytes_sent:100 bytes_received:50
    @@listen
    LISTEN 0      5      0.0.0.0:8123 0.0.0.0:* users:(("python3",pid=270,fd=3))
    LISTEN 0      5      [::1]:8123 [::]:* users:(("python3",pid=270,fd=5))
    UNCONN 0      0      127.0.0.11:53 0.0.0.0:* users:(("dockerd",pid=17,fd=30))
    @@dev
    Inter-|   Receive                                                |  Transmit
     face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
        lo:     500       5    0    0    0     0          0         0      500       5    0    0    0     0       0          0
      eth0: \(eth0Received)      49    0    0    0     0          0         0     4857      33    0    0    0     0       0          0
    docker0:   9000       0    0    0    0     0          0         0     9000       0    0    1    0     0       0          0
    @@cpu
    cpu  \(busy) 0 34 \(total) 33 0 28 0 0 0
    14
    100
    @@mem
    MemTotal:       12417504 kB
    MemAvailable:   12095424 kB
    """
}

@Test func sandboxActivityReadsProcessesConnectionsAndPorts() throws {
    let activity = SandboxActivity.parse(reading(curlTicks: 10, received: 502_360, eth0Received: 12_727, busy: 46, total: 86_684))
    // The shell that read it and its ps are left out.
    #expect(activity.processes.map(\.pid) == [1, 17, 270, 308])
    let curl = try #require(activity.processes.first { $0.pid == 308 })
    #expect(curl.name == "curl")
    #expect(curl.command.hasPrefix("curl -sL -o /dev/null https://github.com"))
    #expect(curl.connections == 2)
    #expect(curl.sent == 1929 + 2180)
    #expect(curl.received == 8162 + 502_360)
    #expect(curl.ticks == 15)
    #expect(curl.memory == 4096 * 1024)
    #expect(curl.age == 3)
    let server = try #require(activity.processes.first { $0.pid == 270 })
    // Its tcp port on two addresses once, open to all; its connection shared with another process counted once.
    #expect(server.ports.map(\.label) == ["tcp 8123"])
    #expect(server.ports.first?.isLoopback == false)
    #expect(server.connections == 1)
    #expect(activity.processes.first { $0.pid == 17 }?.ports.map(\.label) == ["udp 53"])
    #expect(activity.processes.first { $0.pid == 17 }?.ports.first?.isLoopback == true)
    // eth0 only: neither the loopback nor Docker's bridge.
    #expect(activity.received == 12_727)
    #expect(activity.sent == 4857)
    #expect(activity.cores == 14)
    #expect(activity.clockTicks == 100)
    #expect(activity.memoryTotal == 12_417_504 * 1024)
    #expect(activity.memoryUsed == (12_417_504 - 12_095_424) * 1024)
}

@Test func sandboxActivityRatesBetweenTwoReadings() throws {
    let start = Date(timeIntervalSince1970: 1000)
    let first = SandboxActivity.parse(reading(curlTicks: 10, received: 0, eth0Received: 10_000, busy: 46, total: 86_684), at: start)
    let second = SandboxActivity.parse(reading(curlTicks: 60, received: 0, eth0Received: 30_000, busy: 146, total: 87_584), at: start + 2)
    // 50 ticks of 100 a second over 2 seconds: a quarter of one core.
    #expect(second.cpu(since: first)[308] == 25)
    // Not seen before: its share over its life.
    #expect(first.cpu(since: nil)[270] == 2.2)
    let rates = try #require(second.rates(since: first))
    #expect(rates.received == 10_000)
    #expect(rates.sent == 0)
    #expect(second.rates(since: nil) == nil)
    // Counters that began again, after a restart, give no rate.
    #expect(first.rates(since: second) == nil)
    let share = try #require(second.cpu(sinceSandbox: first))
    #expect(abs(share - 100.0 * 100 / 1000) < 0.01)
}

@Test func sandboxActivityPicksPidsAndCounters() {
    #expect(SandboxActivity.pids(in: #"users:(("a",pid=1,fd=2),("b",pid=22,fd=3),("a",pid=1,fd=4))"#) == [1, 22])
    #expect(SandboxActivity.counter("bytes_received", in: " bytes_acked:3 bytes_received:42 x") == 42)
    #expect(SandboxActivity.counter("bytes_sent", in: "nothing") == 0)
}
