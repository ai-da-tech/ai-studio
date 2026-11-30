import Foundation

/// Opens a merge request on a GitLab server, gitlab.com or a company's own, with a personal access token
/// (scope `api`) kept in the keychain per server.
public struct GitLabMergeRequestOpener: Sendable {
    public struct Opened: Sendable, Equatable {
        public let number: Int
        public let url: URL
    }

    /// The keychain account of a server's token.
    public static func tokenAccount(host: String) -> String { "gitlab-token:\(host)" }

    let project: String
    let client: JSONClient

    public init(server: URL, project: String, token: String, transport: @escaping HTTPTransport = urlSessionTransport) {
        self.project = project
        client = JSONClient(base: server.appending(path: "api/v4"), headers: ["PRIVATE-TOKEN": token], transport: transport, name: "GitLab") { status in
            switch status {
            case 401: " The GitLab token isn’t valid."
            case 403: " The GitLab token needs the api scope and Developer access to the project."
            case 404: " GitLab can’t see the project with this token."
            default: ""
            }
        }
    }

    /// `source` into `target`. GitLab answers 409 when one is open for the branch already; that one is returned.
    public func open(title: String, description: String, source: String, target: String) async throws -> Opened {
        let path = "projects/\(Self.encoded(project))/merge_requests"
        do {
            let created = try await client.post(path, body: [
                "title": title, "description": description, "source_branch": source, "target_branch": target, "remove_source_branch": true,
            ])
            return try Self.opened(created)
        } catch let error as TaskSourceError where error.status == 409 {
            let found = try await client.get(path, query: [URLQueryItem(name: "source_branch", value: source), URLQueryItem(name: "state", value: "opened")])
            guard let existing = (found as? [Any])?.first else { throw error }
            return try Self.opened(existing)
        }
    }

    /// The project's path as GitLab's API wants it in a URL: `group%2Fapp`.
    static func encoded(_ project: String) -> String {
        project.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? project
    }

    static func opened(_ object: Any) throws -> Opened {
        guard let request = object as? [String: Any], let number = request["iid"] as? Int,
              let link = request["web_url"] as? String, let url = URL(string: link) else {
            throw TaskSourceError("GitLab didn’t say which merge request it opened.")
        }
        return Opened(number: number, url: url)
    }
}
