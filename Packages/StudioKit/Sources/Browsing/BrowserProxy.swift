import Environments
import Foundation
import Network

/// An HTTP CONNECT proxy on this Mac's loopback for the browser of a project that lives elsewhere — an SSH host, a
/// Docker Sandbox, an Apple container: each connection the page opens goes out from the project's host through its
/// tunnel, so `localhost:3000` is the server running there, and a sandbox's network rules hold for the page as for
/// the agent's own commands.
public final class BrowserProxy: @unchecked Sendable {
    /// Opens a byte stream to `host:port` as the project's host sees it.
    public typealias Open = @Sendable (_ host: String, _ port: Int) throws -> any ByteChannel

    private let open: Open
    private let queue = DispatchQueue(label: "BrowserProxy")
    private var listener: NWListener?
    /// The proxy the host's own commands go out through — a Docker Sandbox's, which holds its network rules — set
    /// before `start`: requests beyond the host itself are handed to it as the browser made them.
    public var upstream: (host: String, port: Int)?

    public init(open: @escaping Open) {
        self.open = open
    }

    /// A proxy through `host`'s tunnels; nil for a host this Mac reaches directly.
    public convenience init?(host: any ProjectHost) {
        guard host.tunnel(to: "127.0.0.1", port: 1) != nil else { return nil }
        self.init { address, port in
            // `*.localhost` is how the page names the host's own servers: Network.framework sends `localhost`
            // itself straight to this Mac, past the proxy.
            let address = Self.isLoopback(address) ? "127.0.0.1" : address
            guard let launch = host.tunnel(to: address, port: port) else { throw BrowserFailure("The project's host has no way to reach \(address):\(port).") }
            return try ProcessChannel(launch)
        }
    }

    /// Starts listening on a free loopback port and returns it.
    public func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        self.listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.first(), let port = listener.port?.rawValue { continuation.resume(returning: port) }
                case .failed(let error):
                    if once.first() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: A connection

    private func serve(_ client: NWConnection) {
        client.start(queue: queue)
        readHead(of: client, buffer: Data())
    }

    /// Reads up to the end of the request's head, then connects where it asks.
    private func readHead(of client: NWConnection, buffer: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = buffer[..<end.upperBound]
                let rest = buffer[end.upperBound...]
                self.connect(client, head: Data(head), rest: Data(rest))
            } else if error != nil || isComplete || buffer.count > 65_536 {
                client.cancel()
            } else {
                self.readHead(of: client, buffer: buffer)
            }
        }
    }

    private func connect(_ client: NWConnection, head: Data, rest: Data) {
        guard let request = Self.request(head) else {
            client.send(content: Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n".utf8), completion: .contentProcessed { _ in client.cancel() })
            return
        }
        let channel: any ByteChannel
        let upstream = Self.isLoopback(request.host) ? nil : self.upstream
        do {
            channel = try upstream.map { try open($0.host, $0.port) } ?? open(request.host, request.port)
        } catch {
            let body = Data("AI Studio couldn't reach \(request.host):\(request.port) from the project's host: \(error.localizedDescription)".utf8)
            client.send(content: Data("HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body,
                        completion: .contentProcessed { _ in client.cancel() })
            return
        }
        if upstream != nil {
            // The host's proxy answers the request itself — with 403 for what its rules block.
            try? channel.send(head + rest)
        } else if request.isConnect {
            client.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            if !rest.isEmpty { try? channel.send(rest) }
        } else {
            // A plain request through the proxy: sent on as the server expects it, its path alone.
            try? channel.send(request.forwardedHead + rest)
        }
        pipe(client, channel)
    }

    /// Bytes both ways until either side ends.
    private func pipe(_ client: NWConnection, _ channel: any ByteChannel) {
        Task {
            for await data in channel.incoming {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    client.send(content: data, completion: .contentProcessed { _ in done.resume() })
                }
            }
            client.send(content: nil, isComplete: true, completion: .contentProcessed { _ in client.cancel() })
        }
        Self.forward(client, to: channel)
    }

    /// The page's bytes to the server, read after read, until the page closes.
    private static func forward(_ client: NWConnection, to channel: any ByteChannel) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            if let data, !data.isEmpty { try? channel.send(data) }
            if isComplete || error != nil {
                channel.close()
            } else {
                forward(client, to: channel)
            }
        }
    }

    // MARK: Requests

    /// Where a proxied request goes: `CONNECT host:port`, or a plain request with an absolute URL.
    struct Request: Equatable {
        let host: String
        let port: Int
        let isConnect: Bool
        /// A plain request's head as the server takes it: the path in place of the absolute URL.
        let forwardedHead: Data
    }

    static func request(_ head: Data) -> Request? {
        let text = String(decoding: head, as: UTF8.self)
        guard let line = text.components(separatedBy: "\r\n").first else { return nil }
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count == 3 else { return nil }
        if parts[0].uppercased() == "CONNECT" {
            guard let (host, port) = hostAndPort(parts[1], defaultPort: 443) else { return nil }
            return Request(host: host, port: port, isConnect: true, forwardedHead: Data())
        }
        guard let url = URL(string: parts[1]), let host = url.host(), url.scheme?.lowercased() == "http" else { return nil }
        var path = url.path(percentEncoded: true)
        if path.isEmpty { path = "/" }
        if let query = url.query(percentEncoded: true) { path += "?" + query }
        let forwarded = ([parts[0] + " " + path + " " + parts[2]] + text.components(separatedBy: "\r\n").dropFirst()).joined(separator: "\r\n")
        return Request(host: host, port: url.port ?? 80, isConnect: false, forwardedHead: Data(forwarded.utf8))
    }

    /// Names of the host's own machine.
    static func isLoopback(_ host: String) -> Bool {
        let host = host.lowercased()
        return host == "localhost" || host.hasSuffix(".localhost") || host.hasPrefix("127.") || host == "::1" || host == "0.0.0.0"
    }

    /// The host and port of a proxy setting such as `http://gateway.docker.internal:3128`.
    static func proxyAddress(_ setting: String) -> (host: String, port: Int)? {
        let setting = setting.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !setting.isEmpty, let url = URL(string: setting.contains("://") ? setting : "http://" + setting),
              let host = url.host(), !host.isEmpty else { return nil }
        return (host, url.port ?? 80)
    }

    /// `host:port`, `[v6]:port`; the default port where none is given.
    static func hostAndPort(_ authority: String, defaultPort: Int) -> (String, Int)? {
        if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
            let host = String(authority[authority.index(after: authority.startIndex)..<close])
            let after = authority[authority.index(after: close)...]
            let port = after.hasPrefix(":") ? Int(after.dropFirst()) : defaultPort
            return port.map { (host, $0) }
        }
        let pieces = authority.split(separator: ":")
        guard let host = pieces.first, !host.isEmpty, pieces.count <= 2 else { return nil }
        let port = pieces.count == 2 ? Int(pieces[1]) : defaultPort
        return port.map { (String(host), $0) }
    }
}

/// Resumes a continuation once, whichever callback comes first.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func first() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

public struct BrowserFailure: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
