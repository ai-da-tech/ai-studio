import Foundation
import Secrets
@testable import StudioServers
import Testing

/// A stand-in for Figma's token endpoints: answers by path and keeps what was asked.
private final class FigmaTokenStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var seen: [(path: String, authorization: String?, form: [String: String])] = []
    nonisolated(unsafe) static var answers: [String: [String: Any]] = [:]
    private static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        let form = Dictionary(uniqueKeysWithValues: String(decoding: body, as: UTF8.self).split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            return (parts[0], parts.count > 1 ? parts[1] : "")
        })
        let path = request.url?.path ?? ""
        let answer = Self.lock.withLock {
            Self.seen.append((path, request.value(forHTTPHeaderField: "Authorization"), form))
            return Self.answers[path]
        }
        let status = answer == nil ? 400 : 200
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: answer ?? ["message": "Invalid code"])) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Test func figmaOAuthSignsInWithPKCEAndRefreshes() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FigmaTokenStub.self]
    let vault = MemoryVault()
    let oauth = FigmaOAuth(clientID: "app-id", clientSecret: "app-secret", vault: vault, session: URLSession(configuration: configuration))
    FigmaTokenStub.seen = []
    FigmaTokenStub.answers = [
        "/v1/oauth/token": ["user_id_string": "42", "access_token": "first", "token_type": "bearer", "expires_in": 7_776_000, "refresh_token": "again"],
        "/v1/oauth/refresh": ["access_token": "second", "token_type": "bearer", "expires_in": 3_600],
    ]

    // The page: Figma's authorization URL with the app, the loopback redirect, the scopes, a state and an S256 challenge.
    let attempt = oauth.start()
    let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: attempt.url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    #expect(attempt.url.absoluteString.hasPrefix("https://www.figma.com/oauth?"))
    #expect(query["client_id"] == "app-id" && query["response_type"] == "code" && query["code_challenge_method"] == "S256")
    #expect(query["redirect_uri"] == FigmaOAuth.redirect.absoluteString)
    #expect(query["scope"] == "current_user:read file_content:read file_comments:read")
    #expect(query["state"] == attempt.state && !(query["code_challenge"] ?? "").isEmpty)

    // Another state is refused before anything is sent.
    await #expect(throws: FigmaOAuth.Problem.self) {
        try await oauth.finish(attempt, callback: URL(string: "http://127.0.0.1:47823/figma/callback?code=c&state=other")!)
    }
    #expect(FigmaTokenStub.seen.isEmpty)

    let tokens = try await oauth.finish(attempt, callback: URL(string: "http://127.0.0.1:47823/figma/callback?code=the-code&state=\(attempt.state)")!)
    #expect(tokens.access == "first" && tokens.refresh == "again" && tokens.userID == "42")
    let exchange = try #require(FigmaTokenStub.seen.first)
    #expect(exchange.path == "/v1/oauth/token")
    #expect(exchange.authorization == "Basic " + Data("app-id:app-secret".utf8).base64EncodedString())
    #expect(exchange.form["code"] == "the-code" && exchange.form["grant_type"] == "authorization_code")
    #expect(exchange.form["code_verifier"] == attempt.verifier && exchange.form["redirect_uri"] == FigmaOAuth.redirect.absoluteString)
    #expect(oauth.isSignedIn && vault.accounts == ["figma-oauth app-id"])

    // Kept for 90 days: used as it is; a day before it ends, refreshed with the same refresh token.
    #expect(try await oauth.accessToken() == "first")
    #expect(try await oauth.accessToken(now: .now.addingTimeInterval(7_776_000 - 3_600)) == "second")
    let refresh = try #require(FigmaTokenStub.seen.last)
    #expect(refresh.path == "/v1/oauth/refresh" && refresh.form["refresh_token"] == "again")
    #expect(oauth.tokens?.refresh == "again" && oauth.tokens?.access == "second")

    oauth.signOut()
    #expect(!oauth.isSignedIn)
    await #expect(throws: FigmaOAuth.Problem.self) { try await oauth.accessToken() }
}
