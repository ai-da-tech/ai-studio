import Darwin
import Foundation

/// Whether something serves a port on this Mac. Docker's port forwarding takes a connection even while the
/// container's program isn't listening yet, and closes it at once; a server keeps it open, waiting for a
/// request. So a port counts as served when a connection is taken and still open a moment later.
public enum PortProbe {
    public static func serves(_ port: Int, host: String = "127.0.0.1", hold: Duration = .milliseconds(400)) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: check(port, host: host, hold: hold))
            }
        }
    }

    static func check(_ port: Int, host: String, hold: Duration) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(clamping: port)).bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return false }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return false }
        // Open still after `hold`: recv times out (nothing sent, nothing closed) — or the server spoke first.
        let milliseconds = Int(hold.components.seconds * 1000) + Int(hold.components.attoseconds / 1_000_000_000_000_000)
        var wait = timeval(tv_sec: milliseconds / 1000, tv_usec: Int32((milliseconds % 1000) * 1000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        var byte: UInt8 = 0
        let read = recv(fd, &byte, 1, 0)
        if read > 0 { return true }
        if read == 0 { return false }
        return errno == EAGAIN || errno == EWOULDBLOCK
    }
}
