import Foundation

/// Which skills one of a project's roles has there: all the shared ones (this Mac's, the repositories', AI Studio's
/// own), only those picked, or none — and skills of its own, kept in AI Studio, not in the repository. A skill of
/// its own replaces a shared one of the same name, for this role only.
public struct RoleSkills: Hashable, Sendable, Codable {
    public enum Shared: String, Hashable, Sendable, Codable, CaseIterable {
        case all
        /// Only those named in `picked`.
        case picked
        case none
    }

    public var shared: Shared
    /// The shared skills it has when `shared` is `.picked`, by name.
    public var picked: [String]
    public var own: [OwnSkill]

    public init(shared: Shared = .all, picked: [String] = [], own: [OwnSkill] = []) {
        self.shared = shared
        self.picked = picked
        self.own = own
    }

    /// Whether it differs from having every shared skill and none of its own.
    public var isOverridden: Bool { shared != .all || !own.isEmpty }

    /// Whether the shared skill `name` is given to the role: picked or all, and not replaced by one of its own.
    public func gives(shared name: String) -> Bool {
        if own.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return false }
        switch shared {
        case .all: return true
        case .picked: return picked.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        case .none: return false
        }
    }
}

/// A skill written for one role of a project, in `SKILL.md`'s terms: a name, when to use it, its instructions.
public struct OwnSkill: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    public var description: String
    public var instructions: String
    public var learnedPaths: [String]?

    public init(id: UUID = UUID(), name: String, description: String, instructions: String) {
        self.id = id
        self.name = name
        self.description = description
        self.instructions = instructions
    }
}

extension RoleSkills {
    /// Only known tool identifiers enter instructions. Never store arguments, output or model prose.
    public mutating func learn(from steps: [(tool: String, succeeded: Bool)]) {
        let allowed: Set<String> = ["read_file", "list_files", "search_files", "find_symbol", "find_references",
            "code_outline", "search_task_history", "run_configuration", "task_diff", "debug_state", "browser_snapshot",
            "simulator_screen", "github_ci_status", "gitlab_pipeline_status", "github_review_status", "gitlab_review_status"]
        var path: [String] = []
        var recovery = false
        for step in steps {
            guard step.succeeded else { path.removeAll(); recovery = true; continue }
            guard allowed.contains(step.tool), path.last != step.tool else { continue }
            path.append(step.tool)
        }
        guard path.count >= 2 else { return }
        let name = "project-workflow"
        let index = own.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if let index, own[index].learnedPaths == nil { return }
        var skill = index.map { own[$0] } ?? OwnSkill(name: name,
            description: "When choosing how to investigate or verify work in this project.", instructions: "")
        let sample = (recovery ? "After a failure: " : "Investigation: ") + path.prefix(6).joined(separator: " → ")
        let samples = Array(((skill.learnedPaths ?? []) + [sample]).suffix(24))
        let counts = Dictionary(grouping: samples, by: { $0 }).mapValues(\.count)
        let ranked = counts.keys.sorted { (counts[$0]!, $1) > (counts[$1]!, $0) }
        skill.learnedPaths = samples
        skill.instructions = "Observed tool sequences in completed turns. Use only relevant tools within current permissions. Check results independently.\n" +
            ranked.prefix(4).map { "- \($0) (\(counts[$0]!)×)" }.joined(separator: "\n")
        if let index { own[index] = skill } else { own.append(skill) }
    }
}
