import Foundation
import Synchronization

/// A program on this Mac served to programs on a project's host — over SSH, in a Docker Sandbox or an Apple
/// container — with no port opened anywhere: a relay started on the host listens on a Unix socket of its own (0600,
/// a random name under /tmp) and carries each connection over its standard input and output, which reach this Mac
/// as any command's do; here each connection gets a `serve` process of its own. Programs on the host connect with
/// `connect`, a command whose standard input and output are the connection — an MCP server's stdio command, say.
/// Needs python3 on the host.
public final class HostSocketRelay: Sendable {
    /// A command as a program on the host starts it.
    public struct Command: Sendable, Equatable {
        public let executable: String
        public let arguments: [String]
    }

    public struct Failure: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    let host: any ProjectHost
    let serve: ProcessLaunch
    /// Where the relay listens on the host.
    public let socketPath: String

    private struct State {
        var relay: ProcessChannel?
        var connections: [UInt32: ProcessChannel] = [:]
        var stopped = false
    }

    private let state = Mutex(State())
    /// Frames to the relay go one at a time, so two connections' bytes never interleave.
    private let writing = Mutex(())

    public init(host: any ProjectHost, serve: ProcessLaunch) {
        self.host = host
        self.serve = serve
        socketPath = "/tmp/ais-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()).sock"
    }

    /// Starts the relay on the host and waits until it listens; then `connect` reaches `serve`.
    public func start(timeout: Duration = .seconds(30)) async throws -> Command {
        let launch = host.launch("python3 -c \(Shell.quote(Self.listener)) \(Shell.quote(socketPath))", in: "/tmp")
        let relay = try ProcessChannel(launch)
        state.withLock { $0.relay = relay }
        let (ready, readySink) = AsyncStream.makeStream(of: Bool.self)
        Task { [weak self] in
            var buffer = Data()
            var announced = false
            for await chunk in relay.incoming {
                buffer.append(chunk)
                while let (id, payload) = Self.frame(from: &buffer) {
                    if id == 0 {
                        if !announced { announced = true; readySink.yield(true) }
                    } else {
                        self?.received(payload, on: id)
                    }
                }
            }
            readySink.yield(false)
            readySink.finish()
            self?.stop()
        }
        let waited = Task {
            try? await Task.sleep(for: timeout)
            readySink.yield(false)
        }
        defer { waited.cancel() }
        var listening = false
        for await answer in ready {
            listening = answer
            break
        }
        guard listening else {
            stop()
            throw Failure(message: "AI Studio's tools couldn't reach the host: its relay needs python3 there.")
        }
        return Command(executable: "python3", arguments: ["-c", Self.connector, socketPath])
    }

    /// Stops the relay and every connection's process; the host's socket goes with it.
    public func stop() {
        let (relay, connections) = state.withLock { state -> (ProcessChannel?, [ProcessChannel]) in
            state.stopped = true
            defer { state.relay = nil; state.connections = [:] }
            return (state.relay, Array(state.connections.values))
        }
        connections.forEach { $0.close() }
        relay?.close()
    }

    /// Bytes from the host's connection `id`: the first start its process here, an empty frame ends it.
    private func received(_ payload: Data, on id: UInt32) {
        if payload.isEmpty {
            state.withLock { $0.connections.removeValue(forKey: id) }?.close()
            return
        }
        var started: ProcessChannel?
        let connection: ProcessChannel? = state.withLock { state in
            if let existing = state.connections[id] { return existing }
            guard !state.stopped, let channel = try? ProcessChannel(serve) else { return nil }
            state.connections[id] = channel
            started = channel
            return channel
        }
        guard let connection else {
            send(Data(), on: id)
            return
        }
        if let started {
            Task { [weak self] in
                for await data in started.incoming { self?.send(data, on: id) }
                self?.send(Data(), on: id)
                self?.state.withLock { _ = $0.connections.removeValue(forKey: id) }
            }
        }
        try? connection.send(payload)
    }

    private func send(_ payload: Data, on id: UInt32) {
        guard let relay = state.withLock({ $0.relay }) else { return }
        var frame = Data()
        withUnsafeBytes(of: id.bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        writing.withLock { _ in try? relay.send(frame) }
    }

    /// A frame taken off the front of `buffer`: the connection's id and its bytes, big-endian lengths.
    static func frame(from buffer: inout Data) -> (UInt32, Data)? {
        guard buffer.count >= 8 else { return nil }
        let bytes = [UInt8](buffer.prefix(8))
        let id = bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let length = Int(bytes[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard buffer.count >= 8 + length else { return nil }
        let payload = Data(buffer.dropFirst(8).prefix(length))
        buffer = Data(buffer.dropFirst(8 + length))
        return (id, payload)
    }

    /// The host's side: listens on the socket, numbers its connections, and frames their bytes over stdio; an
    /// empty frame closes one, connection 0's says it listens. Ends, removing the socket, when this Mac goes.
    static let listener = """
    import os, signal, socket, struct, sys, threading
    path = sys.argv[1]
    def leave(*_):
        try: os.unlink(path)
        except OSError: pass
        os._exit(0)
    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT): signal.signal(sig, leave)
    try: os.unlink(path)
    except OSError: pass
    server = socket.socket(socket.AF_UNIX)
    mask = os.umask(0o177)
    server.bind(path)
    os.umask(mask)
    server.listen(16)
    lock = threading.Lock()
    connections = {}
    out = sys.stdout.buffer
    def send(cid, data):
        with lock:
            out.write(struct.pack(">II", cid, len(data)) + data)
            out.flush()
    def carry(cid, c):
        while True:
            try: data = c.recv(65536)
            except OSError: data = b""
            if not data: break
            send(cid, data)
        send(cid, b"")
    def accept():
        cid = 0
        while True:
            c, _ = server.accept()
            cid += 1
            connections[cid] = c
            threading.Thread(target=carry, args=(cid, c), daemon=True).start()
    threading.Thread(target=accept, daemon=True).start()
    send(0, b"")
    inp = sys.stdin.buffer
    def read(n):
        data = b""
        while len(data) < n:
            chunk = inp.read(n - len(data))
            if not chunk: return None
            data += chunk
        return data
    while True:
        head = read(8)
        if head is None: break
        cid, n = struct.unpack(">II", head)
        data = read(n) if n else b""
        if data is None: break
        c = connections.get(cid)
        if c is None: continue
        try:
            if n: c.sendall(data)
            else: c.shutdown(socket.SHUT_RDWR)
        except OSError: pass
    leave()
    """

    /// A program's side: its standard input and output become a connection to the socket.
    static let connector = """
    import os, socket, sys, threading
    s = socket.socket(socket.AF_UNIX)
    s.connect(sys.argv[1])
    def back():
        while True:
            d = s.recv(65536)
            if not d: os._exit(0)
            os.write(1, d)
    threading.Thread(target=back, daemon=True).start()
    while True:
        d = os.read(0, 65536)
        if not d:
            s.shutdown(socket.SHUT_WR)
            threading.Event().wait()
        s.sendall(d)
    """
}
