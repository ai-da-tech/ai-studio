import Foundation

/// A git repository the user typed: a full URL (`https://…`, `git@host:owner/repo.git`) or GitHub's `owner/repo`.
public struct RepositoryAddress: Hashable, Sendable {
    /// What `git clone` is given.
    public let url: String
    /// The repository's name, for the project and its folder.
    public let name: String

    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }
        let url: String
        if trimmed.contains("://") || trimmed.hasPrefix("git@") {
            url = trimmed
        } else {
            // owner/repo, optionally with github.com/ in front.
            let path = trimmed.hasPrefix("github.com/") ? String(trimmed.dropFirst("github.com/".count)) : trimmed
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
            url = "https://github.com/\(path)"
        }
        var name = url.split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? ""
        if name.hasSuffix(".git") { name.removeLast(4) }
        guard !name.isEmpty else { return nil }
        self.url = url
        self.name = name
    }
}
