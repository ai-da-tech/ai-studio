import Foundation

/// A review link in task history. Reject ambiguous paths before choosing a server.
public struct TaskReviewLink: Identifiable, Hashable, Codable, Sendable {
    public let url: URL
    public let gitLab: Bool
    public let repository: String
    public let number: Int
    public var id: URL { url }

    public init?(_ url: URL) {
        guard url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 4, let last = parts.last, let number = Int(last), number > 0 else { return nil }
        let lab = parts.dropLast().suffix(2).elementsEqual(["-", "merge_requests"])
        guard lab || (parts.count == 4 && parts[2] == "pull") else { return nil }
        let names = parts.dropLast(lab ? 3 : 2)
        guard names.count >= 2, names.allSatisfy({ $0 != "." && $0 != ".." && $0.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) } }) else { return nil }
        self.url = url
        gitLab = lab
        repository = names.joined(separator: "/")
        self.number = number
    }

    public func matches(_ config: MCPServerConfig) -> Bool {
        guard case .stdio(let command, let args, let env) = config.transport,
              command == MCPServerConfig.builtinCommand, args == ["mcp", gitLab ? "gitlab" : "github"] else { return false }
        let address = env[gitLab ? "GITLAB_HOST" : "GITHUB_API_URL"] ?? ""
        if address.isEmpty { return !gitLab && url.host == "github.com" && url.port == nil }
        guard let server = URL(string: address.contains("://") ? address : "https://" + address), server.scheme == "https" else { return false }
        let host = !gitLab && server.host == "api.github.com" ? "github.com" : server.host
        return host?.lowercased() == url.host?.lowercased() && server.port == url.port
    }
}
