import Foundation
import MCP
import Network
import Secrets

/// Signing in to remote MCP servers that ask for OAuth, as MCP's authorization spec has it: the SDK discovers the
/// server's authorization server, registers AI Studio as a client, and runs the authorization code flow with PKCE;
/// AI Studio opens the browser, takes the redirect on a loopback port of its own, and keeps the tokens in the
/// Keychain so the next start needs no browser while a refresh token lasts.
public struct MCPOAuth: Sendable {
    let vault: any SecretVault
    /// Opens the sign-in page in the user's browser.
    let open: @Sendable (URL) async -> Void

    public init(vault: any SecretVault, open: @escaping @Sendable (URL) async -> Void) {
        self.vault = vault
        self.open = open
    }

    /// What is kept for one server: the redirect registered for it and the latest tokens, with the client id the
    /// server gave AI Studio.
    struct Record: Codable {
        var redirect: URL
        var token: OAuthAccessToken?
    }

    static func account(for endpoint: URL) -> String { "mcp-oauth " + endpoint.absoluteString }

    func record(for endpoint: URL) -> Record {
        if let text = try? vault.read(Self.account(for: endpoint)), let record = try? JSONDecoder().decode(Record.self, from: Data(text.utf8)) {
            return record
        }
        // A fixed port per server: the redirect is registered with its authorization server and must not move.
        let record = Record(redirect: URL(string: "http://127.0.0.1:\(Int.random(in: 49152...65535))/callback")!, token: nil)
        save(record, for: endpoint)
        return record
    }

    func save(_ record: Record, for endpoint: URL) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? vault.save(String(decoding: data, as: UTF8.self), as: Self.account(for: endpoint))
    }

    /// Forgets the server's tokens and registration, so the next connection signs in afresh.
    public func signOut(_ endpoint: URL) {
        try? vault.delete(Self.account(for: endpoint))
    }

    public func isSignedIn(_ endpoint: URL) -> Bool {
        record(for: endpoint).token != nil
    }

    /// The SDK's authorizer for `endpoint`, its state kept here.
    func authorizer(for endpoint: URL) -> OAuthAuthorizer {
        let record = record(for: endpoint)
        let configuration = OAuthConfiguration(
            grantType: .authorizationCode,
            authentication: .none(clientID: record.token?.clientID ?? ""),
            authorizationRedirectURI: record.redirect,
            clientName: "AI Studio",
            authorizationDelegate: LoopbackSignIn(redirect: record.redirect, open: open)
        )
        return OAuthAuthorizer(configuration: configuration, tokenStorage: KeychainTokens(oauth: self, endpoint: endpoint))
    }
}

/// The SDK's token storage, in the server's Keychain record.
final class KeychainTokens: TokenStorage, @unchecked Sendable {
    let oauth: MCPOAuth
    let endpoint: URL
    private let lock = NSLock()

    init(oauth: MCPOAuth, endpoint: URL) {
        self.oauth = oauth
        self.endpoint = endpoint
    }

    func save(_ token: OAuthAccessToken) {
        lock.withLock {
            var record = oauth.record(for: endpoint)
            record.token = token
            oauth.save(record, for: endpoint)
        }
    }

    func load() -> OAuthAccessToken? {
        lock.withLock { oauth.record(for: endpoint).token }
    }

    func clear() {
        lock.withLock {
            var record = oauth.record(for: endpoint)
            record.token = nil
            oauth.save(record, for: endpoint)
        }
    }
}

/// Opens the authorization page and waits for the browser to come back to the loopback redirect — for MCP servers'
/// sign-ins and for others that sign in the same way, such as Figma's.
public struct LoopbackSignIn: OAuthAuthorizationDelegate {
    let redirect: URL
    let open: @Sendable (URL) async -> Void
    /// How long the user has to sign in.
    var timeout: Duration = .seconds(300)

    public init(redirect: URL, timeout: Duration = .seconds(300), open: @escaping @Sendable (URL) async -> Void) {
        self.redirect = redirect
        self.timeout = timeout
        self.open = open
    }

    struct Failed: LocalizedError {
        let errorDescription: String?
    }

    public func presentAuthorizationURL(_ url: URL) async throws -> URL {
        guard let port = redirect.port.flatMap({ NWEndpoint.Port(rawValue: UInt16($0)) }) else {
            throw Failed(errorDescription: "The sign-in redirect \(redirect) has no port.")
        }
        let path = redirect.path.isEmpty ? "/" : redirect.path
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        let waiting = Waiting()
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Self.read(connection, Data()) { request in
                let line = String(decoding: request.prefix { $0 != 0x0D && $0 != 0x0A }, as: UTF8.self)
                let target = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let matches = target == path || target.hasPrefix(path + "?")
                let body = matches
                    ? "<!doctype html><meta charset=utf-8><title>AI Studio</title><body style=\"font:15px -apple-system;margin:4em\"><h3>Signed in</h3><p>You can close this tab and go back to AI Studio.</p>"
                    : "Not found"
                let head = "HTTP/1.1 \(matches ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
                if matches, let back = URL(string: "http://127.0.0.1:\(port.rawValue)\(target)") { waiting.finish(.success(back)) }
            }
        }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                waiting.finish(.failure(Failed(errorDescription: "AI Studio can't listen for the sign-in on port \(port.rawValue): \(error.localizedDescription)")))
            }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        await open(url)
        let timeout = timeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting.set(continuation)
                Task {
                    try? await Task.sleep(for: timeout)
                    waiting.finish(.failure(Failed(errorDescription: "The sign-in wasn't finished in the browser in time.")))
                }
            }
        } onCancel: {
            waiting.finish(.failure(CancellationError()))
        }
    }

    /// The request's head: bytes up to the blank line.
    private static func read(_ connection: NWConnection, _ data: Data, _ done: @escaping @Sendable (Data) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { chunk, _, complete, error in
            var data = data
            if let chunk { data.append(chunk) }
            if data.range(of: Data("\r\n\r\n".utf8)) != nil || complete || error != nil || data.count > 65_536 {
                done(data)
            } else {
                read(connection, data, done)
            }
        }
    }

    /// The redirect, once, whichever comes first: the browser, a failure, the timeout.
    private final class Waiting: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<URL, any Error>?
        private var result: Result<URL, any Error>?

        func set(_ continuation: CheckedContinuation<URL, any Error>) {
            let ready: Result<URL, any Error>? = lock.withLock {
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }

        func finish(_ result: Result<URL, any Error>) {
            let continuation: CheckedContinuation<URL, any Error>? = lock.withLock {
                guard self.result == nil else { return nil }
                self.result = result
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(with: result)
        }
    }
}
