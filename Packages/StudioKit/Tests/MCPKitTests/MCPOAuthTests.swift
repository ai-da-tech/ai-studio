import Foundation
import MCP
@testable import MCPKit
import Secrets
import Testing

@Test func signInTakesTheBrowsersRedirectOnItsLoopbackPort() async throws {
    let port = Int.random(in: 50000...59000)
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
    var signIn = LoopbackSignIn(redirect: URL(string: "http://127.0.0.1:\(Int.random(in: 50000...59000))/callback")!, open: { _ in })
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
