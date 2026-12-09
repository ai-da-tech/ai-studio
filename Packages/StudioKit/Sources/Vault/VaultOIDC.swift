import Foundation
import Network

/// Signing in to Vault through its OIDC method, as `vault login -method=oidc` does: Vault gives the provider's sign-in
/// address for a role, the browser goes there, the provider sends it back to http://localhost:8250/oidc/callback —
/// the address Vault's roles allow for the CLI — where AI Studio listens for that one request, and Vault trades the
/// code for a token.
public enum VaultOIDC {
    public static let port: UInt16 = 8250
    public static let redirect = "http://localhost:8250/oidc/callback"

    /// The token, once the user has signed in in the browser; `open` shows the provider's page.
    public static func signIn(_ client: VaultClient, mount: String, role: String, timeout: Duration = .seconds(300),
                              open: @escaping @Sendable (URL) -> Void) async throws -> String {
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let address = try await client.oidcAuthURL(mount: mount, role: role, nonce: nonce)
        let listener = try CallbackListener(port: port)
        defer { listener.stop() }
        open(address)
        let callback = try await listener.wait(timeout: timeout)
        if let error = callback["error"] {
            throw VaultError.message(String(localized: "The sign-in was turned down: \(callback["error_description"] ?? error)"))
        }
        guard let state = callback["state"], let code = callback["code"] else {
            throw VaultError.message(String(localized: "The sign-in came back without a code."))
        }
        return try await client.oidcExchange(mount: mount, state: state, code: code, nonce: nonce)
    }

    /// The query of a request line `GET /oidc/callback?state=…&code=… HTTP/1.1`; nil for any other path.
    static func callbackQuery(_ requestLine: String) -> [String: String]? {
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET", let components = URLComponents(string: "http://localhost" + parts[1]),
              components.path == "/oidc/callback" else { return nil }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return query
    }

    /// Listens on the loopback port for the browser's one callback, answers it with a page to close, and stops.
    final class CallbackListener: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "vault.oidc.callback")
        private let lock = NSLock()
        private var continuation: CheckedContinuation<[String: String], any Error>?
        private var result: Result<[String: String], any Error>?

        init(port: UInt16) throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = nil
            parameters.allowLocalEndpointReuse = true
            do {
                listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
            } catch {
                throw VaultError.message(String(localized: "Port \(Int(port)) can't be listened on — is a vault login running? \(error.localizedDescription)"))
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    self?.finish(.failure(VaultError.message(String(localized: "Port \(Int(port)) can't be listened on: \(error.localizedDescription)"))))
                }
            }
            listener.start(queue: queue)
        }

        private func accept(_ connection: NWConnection) {
            // Only this Mac: the port listens on every address, but answers loopback alone.
            guard case .hostPort(let host, _) = connection.endpoint, Self.isLoopback(host) else {
                connection.cancel()
                return
            }
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
                let text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let line = text.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
                guard let query = VaultOIDC.callbackQuery(line) else {
                    Self.respond(connection, status: "404 Not Found", body: "")
                    return
                }
                let failed = query["error"] != nil
                let page = failed ? String(localized: "The sign-in didn't go through. Go back to AI Studio.")
                                  : String(localized: "Signed in to Vault. This tab can be closed; AI Studio goes on.")
                Self.respond(connection, status: "200 OK", body: "<!doctype html><meta charset=utf-8><title>AI Studio</title><body style=\"font:15px -apple-system;margin:40px\">\(page)</body>")
                self?.finish(.success(query))
            }
        }

        static func isLoopback(_ host: NWEndpoint.Host) -> Bool {
            switch host {
            case .ipv4(let address): return address.isLoopback
            case .ipv6(let address): return address.isLoopback || address.asIPv4?.isLoopback == true
            case .name(let name, _): return name == "localhost"
            @unknown default: return false
            }
        }

        private static func respond(_ connection: NWConnection, status: String, body: String) {
            let data = Data("HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(Data(body.utf8).count)\r\nConnection: close\r\n\r\n\(body)".utf8)
            connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
        }

        private func finish(_ outcome: Result<[String: String], any Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = outcome
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(with: outcome)
        }

        func wait(timeout: Duration) async throws -> [String: String] {
            let timer = Task { [weak self] in
                try await Task.sleep(for: timeout)
                self?.finish(.failure(VaultError.message(String(localized: "The sign-in wasn't finished in time."))))
            }
            defer { timer.cancel() }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    lock.lock()
                    if let result {
                        lock.unlock()
                        continuation.resume(with: result)
                    } else {
                        self.continuation = continuation
                        lock.unlock()
                    }
                }
            } onCancel: {
                self.finish(.failure(CancellationError()))
            }
        }

        func stop() { listener.cancel() }
    }
}

extension VaultClient {
    func oidcAuthURL(mount: String, role: String, nonce: String) async throws -> URL {
        var body: [String: Any] = ["redirect_uri": VaultOIDC.redirect, "client_nonce": nonce]
        if !role.isEmpty { body["role"] = role }
        let answer = try await request("POST", Self.path("auth", mount, "oidc/auth_url"), body: body, signedIn: false)
        guard let text = (answer?["data"] as? [String: Any])?["auth_url"] as? String, let url = URL(string: text), !text.isEmpty else {
            throw VaultError.message(String(localized: "Vault gave no sign-in address: the role may not allow \(VaultOIDC.redirect) or may not exist."))
        }
        return url
    }

    func oidcExchange(mount: String, state: String, code: String, nonce: String) async throws -> String {
        let answer = try await request("GET", Self.path("auth", mount, "oidc/callback"), query: [
            URLQueryItem(name: "state", value: state), URLQueryItem(name: "code", value: code), URLQueryItem(name: "client_nonce", value: nonce),
        ], signedIn: false)
        guard let token = (answer?["auth"] as? [String: Any])?["client_token"] as? String, !token.isEmpty else {
            throw VaultError.message(String(localized: "Vault gave no token for the sign-in."))
        }
        return token
    }

}
