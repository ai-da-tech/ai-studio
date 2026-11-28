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
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// A GitHub repository's issues over the REST API, with a token when there is one (public repositories work
/// without, at GitHub's lower rate).
public struct GitHubIssues: Sendable {
    public let repository: String
    let token: String?
    let transport: HTTPTransport
    let api: URL

    public init(repository: String, token: String?, transport: @escaping HTTPTransport = urlSessionTransport,
                api: URL = URL(string: "https://api.github.com")!) {
        self.repository = repository
        self.token = token.flatMap { $0.isEmpty ? nil : $0 }
        self.transport = transport
        self.api = api
    }

    /// The open issues with all of `labels` and, when given, that assignee — up to `pages` pages of 100.
    public func open(labels: [String], assignee: String?, pages: Int = 5) async throws -> [SourceItem] {
        var items: [SourceItem] = []
        for page in 1...pages {
            var query = [URLQueryItem(name: "state", value: "open"), URLQueryItem(name: "per_page", value: "100"),
                         URLQueryItem(name: "page", value: String(page))]
            if !labels.isEmpty { query.append(URLQueryItem(name: "labels", value: labels.joined(separator: ","))) }
            if let assignee, !assignee.isEmpty { query.append(URLQueryItem(name: "assignee", value: assignee)) }
            let found = try await get("repos/\(repository)/issues", query: query)
            guard let list = try JSONSerialization.jsonObject(with: found) as? [[String: Any]] else {
                throw TaskSourceError("GitHub sent something other than a list of issues.")
            }
            items += list.compactMap(item)
            if list.count < 100 { break }
        }
        return items
    }

    /// One issue as it is now; nil when it is gone or turned out to be a pull request.
    public func issue(_ number: Int) async throws -> SourceItem? {
        do {
            let data = try await get("repos/\(repository)/issues/\(number)", query: [])
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any]).flatMap(item)
        } catch let error as TaskSourceError where error.message.hasPrefix("404") || error.message.hasPrefix("410") {
            return nil
        }
    }

    private func item(_ issue: [String: Any]) -> SourceItem? {
        // The issues API lists pull requests too.
        guard issue["pull_request"] == nil, let number = issue["number"] as? Int, let title = issue["title"] as? String else { return nil }
        let url = issue["html_url"] as? String ?? "https://github.com/\(repository)/issues/\(number)"
        let body = (issue["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return SourceItem(
            reference: "\(repository)#\(number)", title: title,
            details: (body.isEmpty ? "" : body + "\n\n") + "GitHub issue: \(url)",
            url: url, isOpen: (issue["state"] as? String) != "closed"
        )
    }

    private func get(_ path: String, query: [URLQueryItem]) async throws -> Data {
        var components = URLComponents(url: api.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("AI-Studio", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await transport(request)
        guard (200..<300).contains(response.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String ?? ""
            let hint = switch response.statusCode {
            case 401: " The GitHub token in Settings isn’t valid."
            case 403, 429: token == nil ? " Add a GitHub token in Settings for a higher limit or a private repository." : ""
            case 404: token == nil ? " A private repository needs a GitHub token in Settings." : ""
            default: ""
            }
            throw TaskSourceError("\(response.statusCode) from GitHub for \(repository): \(message)\(hint)")
        }
        return data
    }
}
