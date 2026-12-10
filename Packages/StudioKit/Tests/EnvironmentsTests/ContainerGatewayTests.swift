import Foundation
import Network
import Testing
@testable import Environments

@Suite struct ContainerGatewayTests {
    @Test func appliesThePolicy() {
        let open = GatewayPolicy(denied: ["*.ads.example", "telemetry.example.com"])
        #expect(open.allows("api.example.com"))
        #expect(!open.allows("x.ads.example") && !open.allows("TELEMETRY.example.com."))
        #expect(open.allows("ads.example"))

        let closed = GatewayPolicy(allowed: ["*.corp.io"], denied: ["secret.corp.io"], onlyAllowed: true)
        #expect(closed.allows("git.corp.io") && closed.allows("registry.npmjs.org"))
        #expect(!closed.allows("secret.corp.io") && !closed.allows("example.com"))
    }

    @Test func readsSubnetsAndTargets() {
        let subnet = ContainerGateway.Subnet("192.168.64.0/24")
        #expect(subnet?.contains("192.168.64.7") == true)
        #expect(subnet?.contains("192.168.65.7") == false)
        #expect(ContainerGateway.Subnet("nonsense") == nil)
        #expect(ContainerGateway.hostAndPort("api.example.com:8443", defaultPort: 443)! == ("api.example.com", 8443))
        #expect(ContainerGateway.hostAndPort("example.com", defaultPort: 443)! == ("example.com", 443))
        #expect(ContainerGateway.hostAndPort("[::1]:22", defaultPort: 443)! == ("::1", 22))
    }

    @Test func forwardsWithTheKey() throws {
        let head = try #require(HTTPHead(Data("POST /anthropic/v1/messages HTTP/1.1\r\nHost: 192.168.64.1:7000\r\nx-api-key: holder\r\nConnection: keep-alive\r\nContent-Length: 2".utf8)))
        let text = String(decoding: head.forwarded(target: "/v1/messages", host: "api.anthropic.com", keys: ["holder": "sk-real"]), as: UTF8.self)
        #expect(text == "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: sk-real\r\nContent-Length: 2\r\nConnection: close\r\n\r\n")
    }

    /// Through a gateway on this Mac to a server that answers with the request it got.
    @Test(.timeLimit(.minutes(1))) func carriesRequests() async throws {
        let upstream = try await EchoServer.start()
        defer { upstream.stop() }
        let gateway = ContainerGateway(routes: ["anthropic": .init(host: "127.0.0.1", port: upstream.port, tls: false)], allowsLoopback: true)
        let port = try await gateway.start()
        defer { gateway.stop() }
        gateway.setKey("sk-real", placeholder: "holder")

        // An API route: the key goes in the placeholder's place, the path loses its prefix.
        let routed = try await Raw.exchange(port: port, "POST /anthropic/v1/messages HTTP/1.1\r\nHost: x\r\nx-api-key: holder\r\nContent-Length: 2\r\n\r\n{}")
        #expect(routed.contains("200 OK") && routed.contains("POST /v1/messages HTTP/1.1") && routed.contains("x-api-key: sk-real") && !routed.contains("holder"))

        // A tunnel, then a request inside it.
        let tunnel = try await Raw.exchange(port: port, "CONNECT 127.0.0.1:\(upstream.port) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\nGET /inside HTTP/1.1\r\nHost: y\r\n\r\n")
        #expect(tunnel.contains("200 Connection Established") && tunnel.contains("GET /inside HTTP/1.1"))

        // Plain HTTP through the proxy, then the same host blocked.
        let plain = try await Raw.exchange(port: port, "GET http://127.0.0.1:\(upstream.port)/page?q=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nProxy-Connection: keep-alive\r\n\r\n")
        #expect(plain.contains("GET /page?q=1 HTTP/1.1") && !plain.contains("Proxy-Connection"))
        gateway.update(policy: GatewayPolicy(denied: ["127.0.0.1"]))
        let blocked = try await Raw.exchange(port: port, "CONNECT 127.0.0.1:\(upstream.port) HTTP/1.1\r\n\r\n")
        #expect(blocked.hasPrefix("HTTP/1.1 403"))
        #expect(gateway.requests.contains { $0.host == "127.0.0.1" && !$0.isAllowed && $0.count == 1 })
        #expect(gateway.requests.contains { $0.host == "127.0.0.1" && $0.isAllowed && $0.count == 3 })
    }

    @Test func turnsAwayOthers() async throws {
        let gateway = ContainerGateway()
        let port = try await gateway.start()
        defer { gateway.stop() }
        // Not a container's network, and not let in for tests: closed without an answer — at times as a reset,
        // when the request is still unread as the gateway closes.
        let answer: String
        do {
            answer = try await Raw.exchange(port: port, "GET /anthropic/v1 HTTP/1.1\r\n\r\n")
        } catch NWError.posix(.ECONNRESET) {
            answer = ""
        }
        #expect(answer.isEmpty)
    }
}

/// A server on this Mac that answers each request with its head.
private final class EchoServer: @unchecked Sendable {
    let listener: NWListener
    let port: UInt16

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    static func start() async throws -> EchoServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "echo")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            read(connection, Data())
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                if case .ready = state, once.set() { continuation.resume(returning: listener.port!.rawValue) }
                if case .failed(let error) = state, once.set() { continuation.resume(throwing: error) }
            }
            listener.start(queue: queue)
        }
        return EchoServer(listener: listener, port: port)
    }

    private static func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, _ in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.firstRange(of: Data("\r\n\r\n".utf8)) {
                let body = Data(buffer[..<end.lowerBound])
                let response = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
                connection.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            } else if isComplete {
                connection.cancel()
            } else {
                read(connection, buffer)
            }
        }
    }

    func stop() { listener.cancel() }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func set() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

private enum Raw {
    /// Sends `text` to 127.0.0.1:`port` and reads until the other side closes.
    static func exchange(port: UInt16, _ text: String) async throws -> String {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let queue = DispatchQueue(label: "raw")
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            let collected = Collected()
            @Sendable func read() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let data { collected.append(data) }
                    if isComplete || error != nil {
                        connection.cancel()
                        if once.set() { continuation.resume(returning: collected.data) }
                    } else {
                        read()
                    }
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in read() })
                case .failed(let error):
                    if once.set() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    func append(_ data: Data) { lock.withLock { buffer.append(data) } }
    var data: Data { lock.withLock { buffer } }
}
