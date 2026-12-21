import Foundation
import MCP
@testable import StudioServers
import Testing

extension URLRequest {
    func capturedBody() -> Data {
        var payload = httpBody ?? Data()
        if payload.isEmpty, let stream = httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                guard count > 0 else { break }
                payload.append(bytes, count: count)
            }
        }
        return payload
    }
}

/// What a stand-in API answers to one request.
struct CIReply: ExpressibleByStringInterpolation {
    var status = 200
    var headers: [String: String] = [:]
    var body: String

    init(status: Int = 200, headers: [String: String] = [:], body: String = "") {
        self.status = status
        self.headers = headers
        self.body = body
    }

    init(stringLiteral body: String) { self.body = body }
}

/// A stand-in for GitLab's and GitHub's REST APIs: answers by path (the API's root left out) and decoded query from
/// the routes set for the host the tools were pointed at — one host per test, so tests run side by side — and keeps
/// what was asked with its headers. With a token set for a host, any other is turned down with 401.
final class CIStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var routes: [String: [String: CIReply]] = [:]
    nonisolated(unsafe) private static var tokens: [String: String] = [:]
    nonisolated(unsafe) private static var bodies: [String: Data] = [:]
    nonisolated(unsafe) private static var asked: [String: [(key: String, headers: [String: String])]] = [:]
    private static let lock = NSLock()

    static func session(_ routes: [String: [String: CIReply]], token: (host: String, value: String)? = nil) -> URLSession {
        lock.withLock {
            for (host, routes) in routes {
                Self.routes[host] = routes
                asked[host] = []
                bodies[host] = nil
            }
            if let token { tokens[token.host] = token.value }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CIStub.self]
        return URLSession(configuration: configuration)
    }

    static func requests(to host: String) -> [String] { lock.withLock { asked[host]?.map(\.key) ?? [] } }
    static func lastBody(_ host: String) -> Data { lock.withLock { bodies[host] ?? Data() } }

    static func headers(to host: String) -> [[String: String]] { lock.withLock { asked[host]?.map(\.headers) ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var path = components?.percentEncodedPath ?? ""
        for root in ["/api/v4/", "/api/v3/", "/"] where path.hasPrefix(root) {
            path.removeFirst(root.count)
            break
        }
        let query = (components?.queryItems ?? []).sorted { $0.name < $1.name }.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        let method = request.httpMethod ?? "GET"
        let key = (method == "GET" ? "" : method + " ") + (query.isEmpty ? path : path + "?" + query)
        let host = url.host() ?? ""
        let headers = request.allHTTPHeaderFields ?? [:]
        let payload = request.capturedBody()
        let reply = Self.lock.withLock { () -> CIReply in
            Self.bodies[host] = payload
            Self.asked[host, default: []].append((key, headers))
            if let token = Self.tokens[host], headers["Authorization"] != "Bearer " + token {
                return CIReply(status: 401, body: #"{"message":"Bad credentials"}"#)
            }
            return Self.routes[host]?[key] ?? CIReply(status: 404, body: #"{"message":"Not Found"}"#)
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

func ciText(_ result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
}

func ciObject(_ result: CallTool.Result, sourceLocation: SourceLocation = #_sourceLocation) throws -> [String: Any] {
    #expect(result.isError != true, "\(ciText(result).prefix(400))", sourceLocation: sourceLocation)
    return try #require(try JSONSerialization.jsonObject(with: Data(ciText(result).utf8)) as? [String: Any], sourceLocation: sourceLocation)
}

/// The tests' period: the week up to 2026-12-17.
let ciWeek: [String: Value] = ["since": "2026-12-10T00:00:00Z", "until": "2026-12-17T00:00:00Z"]
