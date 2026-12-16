import Foundation
import MCP
@testable import StudioServers
import Testing

@Suite struct ServerTrustTests {
    @Test func settingsAreReadAsWritten() {
        let trust = ServerTrust.from(environment: ["APM_CA_SHA256": "e3:a3:db:04, AB CD"], prefix: "APM")
        #expect(trust.fingerprints == ["E3A3DB04", "ABCD"])
        #expect(ServerTrust.from(environment: [:], prefix: "APM").isEmpty)
        #expect(ServerTrust.from(environment: ["APM_SKIP_VERIFY": "true"], prefix: "APM").skipsVerify)
        #expect(!ServerTrust.from(environment: ["APM_SKIP_VERIFY": "false"], prefix: "APM").skipsVerify)
        #expect(!ServerTrust.from(environment: ["APM_SKIP_VERIFY": "true"], prefix: "APM").isEmpty)
        let pem = "junk\n-----BEGIN CERTIFICATE-----\nAQID\nBA==\n-----END CERTIFICATE-----\n-----BEGIN CERTIFICATE-----\nBQY=\n-----END CERTIFICATE-----\n"
        #expect(ServerTrust.certificates(inPEM: pem) == [Data([1, 2, 3, 4]), Data([5, 6])])
    }

    /// Only the chain's certificates the user named become anchors.
    @Test func onlyTheNamedAuthorityIsTrusted() {
        let ca = Data("ca".utf8), leaf = Data("leaf".utf8)
        let trust = ServerTrust(fingerprints: [ServerTrust.fingerprint(ca)])
        #expect(trust.anchors(in: [leaf, ca]) == [ca])
        #expect(ServerTrust().anchors(in: [leaf, ca]).isEmpty)
    }

    @Test func namesMatchAsTLSDoes() {
        #expect(TrustDelegate.matches("Infra-ECK-es.example.com", "infra-eck-es.example.com"))
        #expect(TrustDelegate.matches("*.example.com", "es.example.com"))
        #expect(!TrustDelegate.matches("*.example.com", "a.b.example.com"))
        #expect(!TrustDelegate.matches("*.example.com", "example.com"))
        #expect(!TrustDelegate.matches("es.example.com", "es.example.com.evil.net"))
    }

    @Test func otherErrorsArentExplained() {
        #expect(ServerTrust().explain(URLError(.timedOut), host: "h", prefix: "APM") == nil)
        #expect(ServerTrust().explain(URLError(.serverCertificateUntrusted), host: "unseen.example", prefix: "APM")?.contains("APM_CA_SHA256") == true)
    }
}

/// `STUDIO_APM_LIVE` is Elasticsearch's address, with `APM_API_KEY` and `APM_CA_SHA256` of its own authority.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_APM_LIVE"] != nil))
func anOwnAuthorityIsTrustedWhenNamed() async throws {
    let environment = ProcessInfo.processInfo.environment
    let url = environment["STUDIO_APM_LIVE"]!
    func text(_ result: CallTool.Result) -> String {
        result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
    }
    let untrusted = APMTools(backend: .elastic, url: url, apiKey: environment["APM_API_KEY"], fetch: APMTools.fetching(trusting: ServerTrust()))
    let refused = await untrusted.call("apm_services", [:])
    print("WITHOUT: " + text(refused))
    #expect(refused.isError == true && text(refused).contains("APM_CA_SHA256 to"))
    let trusted = APMTools(backend: .elastic, url: url, apiKey: environment["APM_API_KEY"],
                           fetch: APMTools.fetching(trusting: ServerTrust.from(environment: environment, prefix: "APM")))
    let services = await trusted.call("apm_services", [:])
    print("WITH: " + text(services).prefix(400))
    #expect(services.isError != true)
}

/// `STUDIO_TLS_SKIP_LIVE` is an https address whose certificate this Mac doesn't trust: no credentials are sent,
/// any HTTP answer means the connection was made.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_TLS_SKIP_LIVE"] != nil))
func anyCertificateIsTakenWhenTold() async throws {
    let url = try #require(URL(string: ProcessInfo.processInfo.environment["STUDIO_TLS_SKIP_LIVE"] ?? ""))
    await #expect(throws: (any Error).self) { _ = try await ServerTrust().session(timeout: 15).data(from: url) }
    let (_, response) = try await ServerTrust.data(for: URLRequest(url: url), in: ServerTrust(skipsVerify: true).session(timeout: 15))
    #expect((response as? HTTPURLResponse) != nil)
}
