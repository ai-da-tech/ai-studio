import Foundation

/// Opens a pull request on GitHub; the token needs write access to the repository's pull requests.
public struct GitHubPullRequestOpener: Sendable {
    public struct Opened: Sendable, Equatable {
        public let number: Int
        public let url: URL
    }

    let api: GitHubAPI

    public init(repository: String, token: String?, transport: @escaping HTTPTransport = urlSessionTransport) {
        api = GitHubAPI(repository: repository, token: token, transport: transport)
    }

    /// `head` into `base`. GitHub answers 422 when one is open for the branch already; that one is returned.
    public func open(title: String, body: String, head: String, base: String) async throws -> Opened {
        do {
            let created = try await api.client.post("repos/\(api.repository)/pulls", body: ["title": title, "body": body, "head": head, "base": base])
            return try Self.opened(created)
        } catch let error as TaskSourceError where error.status == 422 {
            let owner = api.repository.split(separator: "/").first.map(String.init) ?? ""
            let found = try await api.get("repos/\(api.repository)/pulls", query: [URLQueryItem(name: "head", value: "\(owner):\(head)"), URLQueryItem(name: "state", value: "open")])
            guard let existing = (found as? [Any])?.first else { throw error }
            return try Self.opened(existing)
        }
    }

    static func opened(_ object: Any) throws -> Opened {
        guard let pull = object as? [String: Any], let number = pull["number"] as? Int,
              let link = pull["html_url"] as? String, let url = URL(string: link) else {
            throw TaskSourceError("GitHub didn’t say which pull request it opened.")
        }
        return Opened(number: number, url: url)
    }
}
