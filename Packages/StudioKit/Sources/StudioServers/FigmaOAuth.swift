import CryptoKit
import Foundation
import Secrets

/// Signing in to Figma with the user's own OAuth app, as Figma's REST API docs have it
/// (developers.figma.com/docs/rest-api/oauth-apps): the browser opens www.figma.com/oauth with PKCE (S256), the code
/// comes back to a loopback redirect registered in the app, and api.figma.com/v1/oauth/token turns it into tokens,
/// the app's id and secret in a Basic header. Tokens are kept in the Keychain by the app's client id; the built-in
/// Figma server refreshes them (/v1/oauth/refresh) when they run out — 90 days by default.
public struct FigmaOAuth: Sendable {
    public let clientID: String
    let clientSecret: String
    let vault: any SecretVault
    let api: URL
    let session: URLSession

    /// The redirect AI Studio listens on: registered as a callback URL of the user's Figma app, so it doesn't move.
    public static let redirect = URL(string: "http://127.0.0.1:47823/figma/callback")!
    /// What the built-in server reads: the user, files' content and comments.
    public static let scopes = ["current_user:read", "file_content:read", "file_comments:read"]

    public init(clientID: String, clientSecret: String, vault: any SecretVault = KeychainVault(),
                api: URL = URL(string: "https://api.figma.com/v1/")!, session: URLSession = .shared) {
        self.clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.clientSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        self.vault = vault
        self.api = api
        self.session = session
    }

    public struct Tokens: Codable, Sendable, Equatable {
        public var access: String
        public var refresh: String
        public var expires: Date
        public var userID: String?
    }

    public struct Problem: LocalizedError {
        public let errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }

    /// One sign-in under way: the page to open and what checks the answer.
    public struct Attempt: Sendable {
        public let url: URL
        let state: String
        let verifier: String
    }

    var account: String { "figma-oauth " + clientID }

    /// AI Studio's own Figma app, built in from STUDIO_FIGMA_CLIENT_ID and STUDIO_FIGMA_CLIENT_SECRET (scripts/build.sh):
    /// with it, Sign In with Figma needs nothing typed, as Claude's Figma does. Nil in a build without it.
    public static var builtIn: FigmaOAuth? {
        let info = Bundle.main.infoDictionary ?? [:]
        func value(_ key: String) -> String? {
            let text = (info[key] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            return text.isEmpty || text.hasPrefix("$(") ? nil : text
        }
        guard let id = value("StudioFigmaClientID"), let secret = value("StudioFigmaClientSecret") else { return nil }
        return FigmaOAuth(clientID: id, clientSecret: secret)
    }

    public var tokens: Tokens? {
        guard let text = try? vault.read(account) else { return nil }
        return try? JSONDecoder().decode(Tokens.self, from: Data(text.utf8))
    }

    public var isSignedIn: Bool { tokens != nil }

    public func signOut() {
        try? vault.delete(account)
    }

    /// The authorization page with a fresh state and PKCE verifier.
    public func start() -> Attempt {
        let state = Self.random()
        let verifier = Self.random() + Self.random()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var components = URLComponents(string: "https://www.figma.com/oauth")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: Self.redirect.absoluteString),
            URLQueryItem(name: "scope", value: Self.scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        return Attempt(url: components.url!, state: state, verifier: verifier)
    }

    /// Takes the browser's way back — the redirect with `code` and `state` — and keeps the tokens it brings.
    @discardableResult
    public func finish(_ attempt: Attempt, callback: URL) async throws -> Tokens {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func item(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = item("error") { throw Problem("Figma didn't sign in: \(item("error_description") ?? error).") }
        guard item("state") == attempt.state else { throw Problem("The sign-in came back with another state: start it again.") }
        guard let code = item("code"), !code.isEmpty else { throw Problem("Figma came back without a code.") }
        let answer = try await post("oauth/token", [
            "redirect_uri": Self.redirect.absoluteString,
            "code": code,
            "grant_type": "authorization_code",
            "code_verifier": attempt.verifier,
        ])
        guard let access = answer["access_token"] as? String, let refresh = answer["refresh_token"] as? String else {
            throw Problem("Figma's answer has no tokens.")
        }
        let tokens = Tokens(access: access, refresh: refresh, expires: Self.expiry(answer["expires_in"]),
                            userID: answer["user_id_string"] as? String)
        try save(tokens)
        return tokens
    }

    /// A token that works now: the kept one, refreshed when it ends within a day.
    public func accessToken(now: Date = .now) async throws -> String {
        guard var tokens else {
            throw Problem("Not signed in to Figma: sign in in AI Studio — Edit Project → MCP servers → the Figma server → Sign In with Figma.")
        }
        guard tokens.expires.timeIntervalSince(now) < 86_400 else { return tokens.access }
        return try await refresh(&tokens)
    }

    /// A new access token for the kept refresh token; Figma keeps one access token per app and user, so the old one
    /// stops working.
    public func refreshed() async throws -> String {
        guard var tokens else { throw Problem("Not signed in to Figma.") }
        return try await refresh(&tokens)
    }

    private func refresh(_ tokens: inout Tokens) async throws -> String {
        let answer = try await post("oauth/refresh", ["refresh_token": tokens.refresh])
        guard let access = answer["access_token"] as? String else { throw Problem("Figma's refresh has no access token.") }
        tokens.access = access
        tokens.expires = Self.expiry(answer["expires_in"])
        if let refresh = answer["refresh_token"] as? String, !refresh.isEmpty { tokens.refresh = refresh }
        try save(tokens)
        return access
    }

    func save(_ tokens: Tokens) throws {
        try vault.save(String(decoding: try JSONEncoder().encode(tokens), as: UTF8.self), as: account)
    }

    private func post(_ path: String, _ form: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: api.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Basic " + Data("\(clientID):\(clientSecret)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        request.httpBody = Data(Self.formEncoded(form).utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status), let object else {
            let message = (object?["message"] ?? object?["error"] ?? object?["err"]).map { "\($0)" }
            if status == 400 || status == 401 || status == 403 {
                throw Problem("Figma refused the app's sign-in\(message.map { ": \($0)" } ?? ""). Check the client id and secret, and that \(Self.redirect.absoluteString) is a callback URL of the app.")
            }
            throw Problem("Figma answered \(status)\(message.map { ": \($0)" } ?? "").")
        }
        return object
    }

    static func formEncoded(_ form: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return form.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
    }

    static func expiry(_ value: Any?) -> Date {
        var seconds: Double = 90 * 86_400
        if let number = value as? NSNumber {
            seconds = number.doubleValue
        } else if let text = value as? String, let number = Double(text) {
            seconds = number
        }
        return Date.now.addingTimeInterval(seconds)
    }

    static func random() -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
