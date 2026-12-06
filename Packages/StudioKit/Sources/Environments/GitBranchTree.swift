import Foundation

/// The branches as JetBrains' Git window lists them: local ones and each remote's, names with slashes in folders
/// (`feature/login` under `feature`), folders first, then by name.
public struct GitBranchNode: Identifiable, Hashable, Sendable {
    /// `local/feature`, `remote/origin/feature` for folders; the branch's id for a branch.
    public let id: String
    public let title: String
    public let branch: GitBranch?
    /// Nil for a branch, so outlines show no disclosure triangle on it.
    public let children: [GitBranchNode]?

    public init(id: String, title: String, branch: GitBranch? = nil, children: [GitBranchNode]? = nil) {
        self.id = id
        self.title = title
        self.branch = branch
        self.children = children
    }

    /// Every branch under this node, itself included.
    public var branches: [GitBranch] {
        (branch.map { [$0] } ?? []) + (children ?? []).flatMap(\.branches)
    }

    /// Local branches in folders by their slashes.
    public static func local(_ branches: [GitBranch]) -> [GitBranchNode] {
        folders(branches.filter { !$0.isRemote }.map { ($0.name, $0) }, id: "local")
    }

    /// One node per remote, its branches in folders under it.
    public static func remotes(_ branches: [GitBranch]) -> [GitBranchNode] {
        var byRemote: [String: [(String, GitBranch)]] = [:]
        for branch in branches {
            guard let parts = branch.remoteParts else { continue }
            byRemote[parts.remote, default: []].append((parts.branch, branch))
        }
        return byRemote.keys.sorted(by: Self.ordered).map { remote in
            GitBranchNode(id: "remote/\(remote)", title: remote, children: folders(byRemote[remote] ?? [], id: "remote/\(remote)"))
        }
    }

    /// Names and branches made into folders and leaves; a name both a branch and a folder (`a` and `a/b`) keeps both.
    static func folders(_ named: [(String, GitBranch)], id: String) -> [GitBranchNode] {
        var leaves: [GitBranchNode] = []
        var inFolders: [String: [(String, GitBranch)]] = [:]
        for (name, branch) in named {
            if let slash = name.firstIndex(of: "/") {
                inFolders[String(name[..<slash]), default: []].append((String(name[name.index(after: slash)...]), branch))
            } else {
                leaves.append(GitBranchNode(id: branch.id, title: name, branch: branch))
            }
        }
        let folderNodes = inFolders.keys.sorted(by: Self.ordered).map { folder in
            GitBranchNode(id: "\(id)/\(folder)", title: folder, children: folders(inFolders[folder] ?? [], id: "\(id)/\(folder)"))
        }
        return folderNodes + leaves.sorted { Self.ordered($0.title, $1.title) }
    }

    static func ordered(_ first: String, _ second: String) -> Bool {
        first.localizedStandardCompare(second) == .orderedAscending
    }
}

extension GitRepository {
    /// The repository's tags, the newest first.
    public func tags() async throws -> [String] {
        Self.lines(try await git("for-each-ref --sort=-creatordate --format='%(refname:short)' refs/tags"))
    }
}
