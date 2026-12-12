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

    public init(id: UUID = UUID(), name: String, description: String, instructions: String) {
        self.id = id
        self.name = name
        self.description = description
        self.instructions = instructions
    }
}
