import Foundation

/// Snapshot every repository before starting the first commit. A stale selection must never silently omit a hunk.
public struct GitCommitPlan: Sendable {
    public struct Key: Hashable, Sendable {
        public let root: String
        public let path: String
        public init(root: String, path: String) { self.root = root; self.path = path }
    }

    public struct Step: Sendable {
        public let root: String
        public let parts: [CommitPart]
    }

    public let steps: [Step]
    public let message: String
    public let amend: Bool

    public init?(roots: [String], files: [String: [ChangedFile]], included: Set<Key>, partial: [Key: Set<Int>],
                 patches: [Key: FilePatch], message: String, amend: Bool, amendTarget: String?) {
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var pending = included.union(partial.filter { !$0.value.isEmpty }.keys)
        var steps: [Step] = []
        for root in roots {
            var parts: [CommitPart] = []
            for file in files[root] ?? [] {
                let key = Key(root: root, path: file.path)
                guard pending.remove(key) != nil else { continue }
                guard file.kind != .conflicted, !amend || root == amendTarget else { return nil }
                if included.contains(key) {
                    parts.append(CommitPart(file: file))
                } else {
                    guard let chosen = partial[key], let patch = patches[key],
                          chosen.isSubset(of: patch.hunks.map(\.id)), let text = patch.keeping(chosen) else { return nil }
                    parts.append(CommitPart(file: file, patch: text))
                }
            }
            if !parts.isEmpty || (amend && root == amendTarget) { steps.append(Step(root: root, parts: parts)) }
        }
        guard pending.isEmpty, !steps.isEmpty, !amend || steps.count == 1 else { return nil }
        self.steps = steps
        self.message = message
        self.amend = amend
    }
}
