import Foundation
import Network
import Synchronization

/// Ports of a project's host — an SSH host, a Docker Sandbox, an Apple container — on this Mac's loopback, for an
/// app that runs here though its project is there: a Flutter app on a simulator or emulator of the Mac's calls
/// `http://localhost:8080`, and that is the server the project's run brought up there. Each connection goes through
/// the host's tunnel. One forward a port, kept while AI Studio runs; another host asking for the port takes it over.
public final class HostPortForwards: Sendable {
    public static let shared = HostPortForwards()

    public enum Outcome: Sendable, Equatable {
        /// Listening on this Mac now, or already for this host.
        case forwarded
        /// Another program of this Mac's listens on the port: the app reaches that one.
        case taken
        /// The host has no tunnel: this Mac reaches it directly.
        case direct
    }

    private struct Forward {
        let hostKey: String
        let listener: NWListener
    }

    private let forwards = Mutex<[Int: Forward]>([:])
    private let queue = DispatchQueue(label: "HostPortForwards")

    /// Makes `port` on this Mac's 127.0.0.1 the host's own 127.0.0.1:`port`.
    public func forward(_ port: Int, to host: any ProjectHost) async -> Outcome {
        guard host.tunnel(to: "127.0.0.1", port: port) != nil, let endpointPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return .direct }
        let key = Self.key(of: host)
        let previous: NWListener? = forwards.withLock { forwards in
            guard let forward = forwards[port] else { return nil }
            return forward.hostKey == key ? forward.listener : nil
        }
        if previous != nil { return .forwarded }
        // Another host's forward of the port gives way.
        forwards.withLock { $0.removeValue(forKey: port) }?.listener.cancel()

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
        parameters.allowLocalEndpointReuse = false
        guard let listener = try? NWListener(using: parameters) else { return .taken }
        listener.newConnectionHandler = { [queue] connection in
            Self.serve(connection, port: port, host: host, queue: queue)
        }
        let ready = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = Mutex(false)
            @Sendable func finish(_ value: Bool) {
                guard once.withLock({ done in defer { done = true }; return !done }) else { return }
                continuation.resume(returning: value)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                case .waiting: finish(false)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        guard ready else {
            listener.cancel()
            return .taken
        }
        forwards.withLock { $0[port] = Forward(hostKey: key, listener: listener) }
        return .forwarded
    }

    /// The ports forwarded now.
    public var ports: [Int] { forwards.withLock { $0.keys.sorted() } }

    public func stopAll() {
        for forward in forwards.withLock({ forwards in defer { forwards.removeAll() }; return Array(forwards.values) }) { forward.listener.cancel() }
    }

    static func key(of host: any ProjectHost) -> String { String(describing: host) }

    private static func serve(_ client: NWConnection, port: Int, host: any ProjectHost, queue: DispatchQueue) {
        client.start(queue: queue)
        guard let launch = host.tunnel(to: "127.0.0.1", port: port), let channel = try? ProcessChannel(launch) else {
            client.cancel()
            return
        }
        Task {
            for await data in channel.incoming {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    client.send(content: data, completion: .contentProcessed { _ in done.resume() })
                }
            }
            client.send(content: nil, isComplete: true, completion: .contentProcessed { _ in client.cancel() })
        }
        forward(client, to: channel)
    }

    /// The app's bytes to the host, read after read, until the app closes.
    private static func forward(_ client: NWConnection, to channel: ProcessChannel) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            if let data, !data.isEmpty { try? channel.send(data) }
            if isComplete || error != nil {
                channel.close()
            } else {
                forward(client, to: channel)
            }
        }
    }
}
