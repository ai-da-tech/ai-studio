import Foundation
import Store

/// Sends a request and returns the body and the response; replaced in tests.
public typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

public let urlSessionTransport: HTTPTransport = { request in
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw TaskSourceError("No HTTP response.") }
    return (data, http)
}

public struct TaskSourceError: LocalizedError, Equatable {
    public let message: String
    /// The HTTP status, when a server refused.
    public let status: Int?
    public init(_ message: String, status: Int? = nil) {
        self.message = message
        self.status = status
    }
    public var errorDescription: String? { message }
}

/// A tracker's items: those open now that match the source's filter, and one item as it is now.
protocol ItemReader: Sendable {
    func open() async throws -> [SourceItem]
    /// The item as it is now, whether it still counts as open; nil when it is gone.
    func current(_ reference: String) async throws -> SourceItem?
    /// Ends what the reader started, such as an MCP server's program.
    func close() async
    /// The item's comments, oldest first; empty where the tracker's comments aren't read.
    func comments(of reference: String) async throws -> [TrackerComment]
    /// The files attached to the item, such as the pictures its comments show; empty where they aren't read.
    func attachments(of reference: String, matching names: Set<String>?) async throws -> [TrackerAttachment]
    /// Whether its items say if they are the user's own (`SourceItem.isMine`).
    var knowsMine: Bool { get }
    /// The account it reads with, to tell the user's own comments by; nil where the tracker won't say.
    func account() async -> TrackerAccount?
}

extension ItemReader {
    var knowsMine: Bool { false }
    func close() async {}
    func comments(of reference: String) async throws -> [TrackerComment] { [] }
    func attachments(of reference: String) async throws -> [TrackerAttachment] {
        try await attachments(of: reference, matching: nil)
    }
    func attachments(of reference: String, matching names: Set<String>?) async throws -> [TrackerAttachment] { [] }
    func account() async -> TrackerAccount? { nil }
}

/// JSON over HTTP to one service, with its headers and what to say when it refuses.
struct JSONClient: Sendable {
    let base: URL
    let headers: [String: String]
    let transport: HTTPTransport
    /// The service's name and advice for a refusal's status, for the error.
    let name: String
    let advice: @Sendable (Int) -> String

    /// The bytes at `url`, with the client's headers: a file the service keeps, such as an attachment.
    func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("AI-Studio", forHTTPHeaderField: "User-Agent")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let (data, response) = try await transport(request)
        guard (200..<300).contains(response.statusCode) else {
            throw TaskSourceError("\(response.statusCode) from \(name) for \(url.lastPathComponent)\(advice(response.statusCode))", status: response.statusCode)
        }
        return data
    }

    func get(_ path: String, query: [URLQueryItem] = []) async throws -> Any {
        try await send(path, query: query, body: nil)
    }

    func post(_ path: String, body: Any) async throws -> Any {
        try await send(path, query: [], body: try JSONSerialization.data(withJSONObject: body))
    }

    func put(_ path: String, body: Any) async throws -> Any {
        try await send(path, query: [], body: try JSONSerialization.data(withJSONObject: body), method: "PUT")
    }

    func patch(_ path: String, body: Any) async throws -> Any {
        try await send(path, query: [], body: try JSONSerialization.data(withJSONObject: body), method: "PATCH")
    }

    func send(_ path: String, query: [URLQueryItem], body: Data?, method: String = "POST",
              contentType: String = "application/json", headers extra: [String: String] = [:]) async throws -> Any {
        // A path already percent-encoded, such as GitLab's `projects/group%2Fapp`, is joined as it is.
        let url = path.isEmpty ? base
            : path.contains("%") ? URL(string: base.absoluteString.replacing(/\/+$/, with: "") + "/" + path)! : base.appending(path: path)
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("AI-Studio", forHTTPHeaderField: "User-Agent")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        if let body {
            request.httpMethod = method
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            for (key, value) in extra { request.setValue(value, forHTTPHeaderField: key) }
        }
        let (data, response) = try await transport(request)
        guard (200..<300).contains(response.statusCode) else {
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let message = object?["message"] as? String ?? (object?["errorMessages"] as? [String])?.first ?? ""
            throw TaskSourceError("\(response.statusCode) from \(name): \(message)\(advice(response.statusCode))", status: response.statusCode)
        }
        return try JSONSerialization.jsonObject(with: data.isEmpty ? Data("{}".utf8) : data)
    }
}

/// The number after `#` in a reference such as `owner/repo#12`.
func number(in reference: String) -> Int? {
    reference.split(separator: "#").last.flatMap { Int($0) }
}
