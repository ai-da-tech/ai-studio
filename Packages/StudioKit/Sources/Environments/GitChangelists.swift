import Foundation

/// JetBrains' changelists: the working copy's changes sorted into named lists, kept for this copy only (in the
/// git folder, never committed). A changed file in no list belongs to the active one.
public struct GitChangelists: Codable, Sendable, Equatable {
    public struct List: Codable, Sendable, Equatable, Identifiable {
        public var name: String
        public var paths: [String]
        public var id: String { name }

        public init(name: String, paths: [String]) {
            self.name = name
            self.paths = paths
        }
    }

    public static let defaultName = "Changes"

    public private(set) var lists: [List]
    public private(set) var active: String

    public init(lists: [List] = [List(name: GitChangelists.defaultName, paths: [])], active: String = GitChangelists.defaultName) {
        self.lists = lists.isEmpty ? [List(name: Self.defaultName, paths: [])] : lists
        self.active = self.lists.contains { $0.name == active } ? active : self.lists[0].name
    }

    /// The changed files by list, in the lists' order; a file in no list goes to the active one. Empty lists
    /// stay, so a list just made shows.
    public func grouped(_ files: [ChangedFile]) -> [(list: String, files: [ChangedFile])] {
        var owner: [String: String] = [:]
        for list in lists { for path in list.paths { owner[path] = list.name } }
        return lists.map { list in
            (list.name, files.filter { (owner[$0.path] ?? active) == list.name })
        }
    }

    public func list(of path: String) -> String {
        lists.first { $0.paths.contains(path) }?.name ?? active
    }

    /// Moves files into a list, making it when there is none of that name.
    public mutating func move(_ paths: [String], to name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        for index in lists.indices { lists[index].paths.removeAll { paths.contains($0) } }
        if let index = lists.firstIndex(where: { $0.name == name }) {
            lists[index].paths += paths
        } else {
            lists.append(List(name: name, paths: paths))
        }
    }

    public mutating func add(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !lists.contains(where: { $0.name == name }) else { return }
        lists.append(List(name: name, paths: []))
    }

    public mutating func rename(_ name: String, to new: String) {
        let new = new.trimmingCharacters(in: .whitespaces)
        guard !new.isEmpty, !lists.contains(where: { $0.name == new }), let index = lists.firstIndex(where: { $0.name == name }) else { return }
        lists[index].name = new
        if active == name { active = new }
    }

    /// Removes a list; its files go to the active one (or the first other, when it was active).
    public mutating func remove(_ name: String) {
        guard lists.count > 1, let index = lists.firstIndex(where: { $0.name == name }) else { return }
        lists.remove(at: index)
        if active == name { active = lists[0].name }
    }

    public mutating func activate(_ name: String) {
        if lists.contains(where: { $0.name == name }) { active = name }
    }

    /// Forgets paths that are no longer changed (committed or reverted), so a file changed again later starts in
    /// the active list.
    public mutating func prune(keeping changed: Set<String>) {
        for index in lists.indices { lists[index].paths.removeAll { !changed.contains($0) } }
    }
}

extension GitRepository {
    private func changelistsFile() async throws -> String {
        let folder = try await git("rev-parse --absolute-git-dir").trimmingCharacters(in: .whitespacesAndNewlines)
        return folder + "/ai-studio/changelists.json"
    }

    /// The repository's changelists; a single default one when none were made.
    public func changelists() async -> GitChangelists {
        guard let file = try? await changelistsFile(), let data = try? await host.read(file),
              let lists = try? JSONDecoder().decode(GitChangelists.self, from: data) else { return GitChangelists() }
        return lists
    }

    public func save(_ changelists: GitChangelists) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try await host.write(try encoder.encode(changelists), to: try await changelistsFile())
    }
}
