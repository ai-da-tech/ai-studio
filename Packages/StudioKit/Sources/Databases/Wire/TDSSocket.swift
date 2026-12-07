import Foundation
import Network
import Security

/// SQL Server's TCP connection. TDS 7 starts TLS inside its own PRELOGIN packets, which no TLS stream can be asked
/// to do, so a framer below Network.framework's TLS says PRELOGIN itself, wraps the handshake in TDS packets and then
/// steps aside: from the first application record on, TLS runs straight over TCP as the server expects.
actor TDSSocket {
    struct Closed: LocalizedError {
        let errorDescription: String?
    }

    /// The server answered PRELOGIN without encryption: it has no certificate.
    static let unencrypted = NWError.posix(.EPROTONOSUPPORT)
    /// The server wants encryption the connection didn't offer.
    static let encryptionRequired = NWError.posix(.EPROTO)

    let host: String
    let port: Int
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "ai-studio.tds")
    private var buffer: [UInt8] = []
    private var start = 0

    /// `encrypt` puts TLS (any certificate taken, as `trustServerCertificate` did) over the framer.
    init(host: String, port: Int, timeout: TimeInterval, encrypt: Bool) {
        self.host = host
        self.port = port
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = max(1, Int(timeout))
        tcp.noDelay = true
        let parameters: NWParameters
        if encrypt {
            let tls = NWProtocolTLS.Options()
            // SQL Server speaks TLS 1.3 only with TDS 8; and the framer tells handshake from data by TLS 1.2's records.
            sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in complete(true) }, DispatchQueue.global())
            parameters = NWParameters(tls: tls, tcp: tcp)
            // Application protocols run top to bottom: the framer goes under TLS.
            parameters.defaultProtocolStack.applicationProtocols.append(NWProtocolFramer.Options(definition: TDSPreloginTLS.definition))
        } else {
            parameters = NWParameters(tls: nil, tcp: tcp)
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolFramer.Options(definition: TDSPreloginPlain.definition), at: 0)
        }
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? 1433, using: parameters)
    }

    /// Connects, with PRELOGIN said and TLS begun if asked for.
    func open() async throws {
        let once = Once()
        let connection = connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                once.set(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.resume(nil)
                    case .failed(let error), .waiting(let error): once.resume(error)
                    case .cancelled: once.resume(CancellationError())
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }
        connection.stateUpdateHandler = nil
    }

    func write(_ data: Data) async throws {
        let connection = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// Exactly `count` bytes.
    func read(_ count: Int) async throws -> [UInt8] {
        while buffer.count - start < count {
            if start > 0 {
                buffer.removeFirst(start)
                start = 0
            }
            buffer += try await receive()
        }
        defer { start += count }
        return Array(buffer[start..<start + count])
    }

    func close() {
        connection.cancel()
    }

    private func receive() async throws -> [UInt8] {
        let connection = connection, host = host
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, complete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: [UInt8](data))
                } else if complete {
                    continuation.resume(throwing: Closed(errorDescription: "\(host) closed the connection."))
                } else {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    /// A connection error as the page says it.
    static func explain(_ error: any Error, host: String, port: Int) -> any Error {
        guard let error = error as? NWError else { return error }
        switch error {
        case .posix(let code):
            return Closed(errorDescription: "\(host):\(port) can't be reached: \(String(cString: strerror(code.rawValue))).")
        case .dns(let code):
            return Closed(errorDescription: "\(host) can't be found (DNS error \(code)).")
        case .tls(let status):
            return Closed(errorDescription: "TLS with \(host) failed (\(status)).")
        default:
            return Closed(errorDescription: "\(host):\(port): \(error.localizedDescription)")
        }
    }
}

/// A continuation resumed once, whichever state comes first.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?

    func set(_ continuation: CheckedContinuation<Void, any Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func resume(_ error: (any Error)?) {
        let continuation = lock.withLock {
            defer { self.continuation = nil }
            return self.continuation
        }
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }
}

/// PRELOGIN, said by the framer before anything above it starts.
class TDSPrelogin: NWProtocolFramerImplementation {
    class var label: String { "TDS" }
    class var encrypting: Bool { false }

    private enum Stage { case prelogin, handshake }
    private var stage = Stage.prelogin

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        framer.writeOutput(data: TDS.packet(0x12, Self.message(encrypt: Self.encrypting)))
        return .willMarkReady
    }

    /// VERSION, ENCRYPTION, INSTOPT, THREADID and MARS, then their data.
    static func message(encrypt: Bool) -> [UInt8] {
        let data: [[UInt8]] = [[0, 0, 0, 0, 0, 0], [encrypt ? 0x01 : 0x02], [0], [0, 0, 0, 0], [0]]
        var offset = data.count * 5 + 1
        var head: [UInt8] = []
        var body: [UInt8] = []
        for (token, value) in data.enumerated() {
            head += [UInt8(token), UInt8(offset >> 8), UInt8(offset & 0xFF), 0, UInt8(value.count)]
            body += value
            offset += value.count
        }
        return head + [0xFF] + body
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        switch stage {
        case .prelogin:
            var answer: [UInt8]?
            var wanted = 8
            _ = framer.parseInput(minimumIncompleteLength: 8, maximumLength: 1 << 16) { buffer, _ in
                guard let buffer, buffer.count >= 8 else { return 0 }
                let length = Int(buffer[2]) << 8 | Int(buffer[3])
                guard buffer.count >= length else {
                    wanted = length
                    return 0
                }
                answer = Array(buffer[8..<length])
                return length
            }
            guard let answer else { return wanted }
            let encryption = Self.encryption(in: answer)
            if Self.encrypting {
                guard encryption == 0x01 || encryption == 0x03 else {
                    framer.markFailed(error: TDSSocket.unencrypted)
                    return 0
                }
                stage = .handshake
            } else {
                guard encryption != 0x03 else {
                    framer.markFailed(error: TDSSocket.encryptionRequired)
                    return 0
                }
                framer.passThroughInput()
                framer.passThroughOutput()
            }
            framer.markReady()
            return 0
        case .handshake:
            // The server's handshake comes in TDS packets: their payloads go up to TLS.
            while true {
                var length = 0
                let parsed = framer.parseInput(minimumIncompleteLength: 8, maximumLength: 8) { buffer, _ in
                    guard let buffer, buffer.count >= 8 else { return 0 }
                    length = Int(buffer[2]) << 8 | Int(buffer[3])
                    return 8
                }
                guard parsed, length > 8 else { return 8 }
                _ = framer.deliverInputNoCopy(length: length - 8, message: NWProtocolFramer.Message(definition: Self.ownDefinition), isComplete: true)
            }
        }
    }

    class var ownDefinition: NWProtocolFramer.Definition { TDSPreloginPlain.definition }

    static func encryption(in answer: [UInt8]) -> UInt8? {
        var index = 0
        while index + 5 <= answer.count, answer[index] != 0xFF {
            if answer[index] == 0x01 {
                let offset = Int(answer[index + 1]) << 8 | Int(answer[index + 2])
                return offset < answer.count ? answer[offset] : nil
            }
            index += 5
        }
        return nil
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        var record: UInt8 = 0
        _ = framer.parseOutput(minimumIncompleteLength: 1, maximumLength: 1) { buffer, _ in
            record = buffer?.first ?? 0
            return 0
        }
        if record == 0x17 {
            // Application data: the handshake is over, and TLS goes on bare.
            framer.passThroughInput()
            framer.passThroughOutput()
            try? framer.writeOutputNoCopy(length: messageLength)
            return
        }
        var left = messageLength
        while left > 0 {
            let size = min(left, 4096 - 8)
            framer.writeOutput(data: TDS.header(0x12, last: size == left, payload: size))
            try? framer.writeOutputNoCopy(length: size)
            left -= size
        }
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

final class TDSPreloginPlain: TDSPrelogin {
    override class var label: String { "TDS" }
    static let definition = NWProtocolFramer.Definition(implementation: TDSPreloginPlain.self)
}

final class TDSPreloginTLS: TDSPrelogin {
    override class var label: String { "TDS+TLS" }
    override class var encrypting: Bool { true }
    override class var ownDefinition: NWProtocolFramer.Definition { definition }
    static let definition = NWProtocolFramer.Definition(implementation: TDSPreloginTLS.self)
}
