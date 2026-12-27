import Darwin
import Foundation
import MCP
@testable import MCPKit
import Secrets
import Testing

// Ask macOS for an available loopback port instead of guessing one in the ephemeral range.
private func redirectPort() throws -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    try #require(fd >= 0)
    defer { close(fd) }
    var address = sockaddr_in()
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    address.sin_len = UInt8(size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
    try withUnsafeMutablePointer(to: &address) { pointer in
        try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { endpoint in
            let bound = bind(fd, endpoint, size)
            try #require(bound == 0)
            let result = getsockname(fd, endpoint, &size)
            try #require(result == 0)
        }
    }
    return Int(address.sin_port.bigEndian)
}

@Test func signInTakesTheBrowsersRedirectOnItsLoopbackPort() async throws {
    let port = try redirectPort()
    let redirect = URL(string: "http://127.0.0.1:\(port)/callback")!
    let opened = Opened()
    let signIn = LoopbackSignIn(redirect: redirect, open: { url in
        await opened.set(url)
        // The browser: a stray request first, then the redirect with the code.
        Task {
            _ = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/favicon.ico")!)
            let answer = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/callback?code=abc&state=xyz")!)
            #expect((answer?.1 as? HTTPURLResponse)?.statusCode == 200 && String(decoding: answer?.0 ?? Data(), as: UTF8.self).contains("Signed in"))
        }
    })
    let back = try await signIn.presentAuthorizationURL(URL(string: "https://auth.example.com/authorize?client_id=1")!)
    #expect(back.absoluteString == "http://127.0.0.1:\(port)/callback?code=abc&state=xyz")
    #expect(await opened.url?.host() == "auth.example.com")
}

@Test func signInGivesUpWhenTheBrowserNeverComesBack() async throws {
    let port = try redirectPort()
    var signIn = LoopbackSignIn(redirect: URL(string: "http://127.0.0.1:\(port)/callback")!, open: { _ in })
    signIn.timeout = .milliseconds(300)
    await #expect(throws: LoopbackSignIn.Failed.self) { try await signIn.presentAuthorizationURL(URL(string: "https://auth.example.com/a")!) }
}

@Test func tokensAndTheRedirectStayWithTheServer() throws {
    let vault = MemoryVault()
    let oauth = MCPOAuth(vault: vault, open: { _ in })
    let endpoint = URL(string: "https://mcp.example.com/mcp")!
    let redirect = oauth.record(for: endpoint).redirect
    #expect(redirect.host() == "127.0.0.1" && redirect.path == "/callback")
    #expect(oauth.record(for: endpoint).redirect == redirect)
    #expect(!oauth.isSignedIn(endpoint))
    let tokens = KeychainTokens(oauth: oauth, endpoint: endpoint)
    tokens.save(OAuthAccessToken(value: "t", tokenType: "Bearer", expiresAt: nil, scopes: ["read"], authorizationServer: nil, refreshToken: "r", clientID: "client-1"))
    #expect(KeychainTokens(oauth: oauth, endpoint: endpoint).load()?.refreshToken == "r")
    #expect(oauth.isSignedIn(endpoint) && oauth.record(for: endpoint).redirect == redirect)
    tokens.clear()
    #expect(!oauth.isSignedIn(endpoint) && oauth.record(for: endpoint).redirect == redirect)
    oauth.signOut(endpoint)
    #expect(vault.accounts.isEmpty)
}

private actor Opened {
    var url: URL?
    func set(_ url: URL) { self.url = url }
}
