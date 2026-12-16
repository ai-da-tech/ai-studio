import Foundation
import Store

/// A pack: rules and skills for a team's roles, kept together and linked to projects rather than copied into them,
/// so a change to the pack reaches every project that uses it. Three layers, the later winning:
///
/// - **base** — AI Studio's own, built in: its skills, each for the roles it helps;
/// - **team** — a folder in `~/.ai-studio/packs`, usually a git repository a company shares (AI Studio clones and
///   pulls it); a project names the ones it uses;
/// - **project** — the project's own rules and role skills, as before.
///
/// A pack's folder:
///
///     pack.md                  front matter name, description; the body says what it is for
///     rules.md                 as a project's rules: branch and commit templates, notes, `<!-- agent: dev -->` parts
///     roles/<handle>.md        rules for one role, on top of rules.md's part for it
///     skills/<name>/SKILL.md   skills, Claude Code's format; `roles: dev, review` in front matter gives one only to those
public struct Pack: Identifiable, Hashable, Sendable {
    public enum Layer: String, Hashable, Sendable, Comparable {
        case base, team, project

        public static func < (a: Layer, b: Layer) -> Bool { a.order < b.order }
        private var order: Int { [.base: 0, .team: 1, .project: 2][self] ?? 0 }
    }

    /// Its folder's name; `base` for AI Studio's own.
    public let id: String
    public let name: String
    public let summary: String
    public let layer: Layer
    /// Its folder; nil for AI Studio's own.
    public let folder: URL?
    public let rules: ProjectRules
    public let skills: [PackSkill]
    /// Where its git repository was cloned from; nil when it isn't one.
    public var remote: String?

    public init(id: String, name: String, summary: String, layer: Layer, folder: URL?, rules: ProjectRules,
                skills: [PackSkill], remote: String? = nil) {
        self.id = id
        self.name = name
        self.summary = summary
        self.layer = layer
        self.folder = folder
        self.rules = rules
        self.skills = skills
        self.remote = remote
    }

    /// The skills it gives `handle`.
    public func skills(for handle: String) -> [PackSkill] { skills.filter { $0.isFor(handle) } }
}

/// A skill of a pack: a `SKILL.md` in its folder, or text for one built in.
public struct PackSkill: Hashable, Sendable {
    public let name: String
    public let description: String
    /// The roles it is for, by handle; empty for every role.
    public let roles: [String]
    /// Its `SKILL.md`; nil for one built in.
    public let path: String?
    /// A built-in skill's instructions.
    public let content: String?

    public init(name: String, description: String, roles: [String] = [], path: String? = nil, content: String? = nil) {
        self.name = name
        self.description = description
        self.roles = roles
        self.path = path
        self.content = content
    }

    public func isFor(_ handle: String) -> Bool {
        roles.isEmpty || roles.contains { $0.caseInsensitiveCompare(handle) == .orderedSame || $0 == "*" || $0.lowercased() == "all" }
    }
}

public enum Packs {
    /// Where packs are kept on this Mac, one folder each.
    public static var folder: URL {
        URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory).appending(path: ".ai-studio/packs", directoryHint: .isDirectory)
    }

    /// The roles each built-in skill helps; a skill left out is for every role. `default` — the agent of a project
    /// without a team — has them all, and a team's own roles, whose handles AI Studio doesn't know, too.
    static let baseRoles: [String: [String]] = [
        "code-review": ["default", "dev", "review", "lead", "architect"],
        "debugging": ["default", "dev", "devops", "review"],
        "writing-tests": ["default", "dev", "review"],
        "committing": ["default", "dev", "devops", "lead"],
        "resolving-conflicts": ["default", "dev", "devops"],
        "planning": ["default", "lead", "architect", "dev", "designer"],
        "architecture-review": ["default", "architect", "lead", "review"],
        "ui-review": ["default", "designer", "review", "architect"],
        "deploying": ["default", "devops"],
        "breaking-down-work": ["default", "lead"],
    ]

    /// AI Studio's own pack: its built-in skills that are on, each for the roles it helps.
    public static func base(disabled: Set<String> = BuiltInSkills.disabled) -> Pack {
        Pack(id: "base", name: "AI Studio", summary: "Built in: how AI Studio's roles review, debug, test, commit, plan, deploy and lead.",
             layer: .base, folder: nil, rules: ProjectRules(),
             skills: BuiltInSkills.enabled(disabled: disabled).map {
                 PackSkill(name: $0.name, description: $0.description, roles: baseRoles[$0.name] ?? [], content: $0.content)
             })
    }

    /// The packs in `folder`, by name.
    public static func installed(in folder: URL = folder) -> [Pack] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return names.filter { !$0.hasPrefix(".") }.compactMap { read(folder.appending(path: $0, directoryHint: .isDirectory)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The pack in `folder`; nil when it is no folder or has none of a pack's files.
    public static func read(_ folder: URL) -> Pack? {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false), isDirectory: &isFolder), isFolder.boolValue else { return nil }
        func text(_ path: String) -> String? {
            (try? Data(contentsOf: folder.appending(path: path))).map { String(decoding: $0.prefix(512_000), as: UTF8.self) }
        }
        let id = folder.lastPathComponent
        let about = text("pack.md").map(Skills.frontMatter)
        var rules = text("rules.md").map(ProjectRules.init(markdown:)) ?? ProjectRules()
        let roles = folder.appending(path: "roles", directoryHint: .isDirectory)
        for file in (try? FileManager.default.contentsOfDirectory(atPath: roles.path(percentEncoded: false))) ?? [] where file.hasSuffix(".md") {
            let handle = String(file.dropLast(3)).trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
            guard !handle.isEmpty, let body = text("roles/" + file).map({ Skills.frontMatter($0).body }), !body.isEmpty else { continue }
            rules.agents[handle] = [rules.agents[handle], body].compactMap { $0 }.joined(separator: "\n\n")
        }
        var skills: [PackSkill] = []
        let skillsFolder = folder.appending(path: "skills", directoryHint: .isDirectory)
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: skillsFolder.path(percentEncoded: false))) ?? []).sorted() {
            let file = skillsFolder.appending(path: name).appending(path: "SKILL.md")
            guard let data = try? Data(contentsOf: file) else { continue }
            let (fields, _) = Skills.frontMatter(String(decoding: data.prefix(16_000), as: UTF8.self))
            skills.append(PackSkill(name: fields["name"] ?? name, description: fields["description"] ?? "",
                                    roles: list(fields["roles"]), path: file.path(percentEncoded: false)))
        }
        guard about != nil || !rules.isEmpty || !skills.isEmpty else { return nil }
        let summary = about.map { $0.fields["description"] ?? $0.body.split(separator: "\n").first.map(String.init) ?? "" } ?? ""
        return Pack(id: id, name: about?.fields["name"] ?? id, summary: summary, layer: .team, folder: folder,
                    rules: rules, skills: skills, remote: remote(of: folder))
    }

    /// `a, b`, `[a, b]` or `@a @b` as handles.
    static func list(_ value: String?) -> [String] {
        guard let value else { return [] }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).split(whereSeparator: { $0 == "," || $0 == " " })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "@\"' ")) }.filter { !$0.isEmpty }
    }

    /// The `origin` remote of a git repository, read from its config.
    static func remote(of folder: URL) -> String? {
        guard let config = try? String(contentsOf: folder.appending(path: ".git/config"), encoding: .utf8) else { return nil }
        var inOrigin = false
        for line in config.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("[") { inOrigin = line == "[remote \"origin\"]"; continue }
            if inOrigin, line.hasPrefix("url"), let equals = line.firstIndex(of: "=") {
                return line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: Layers

    /// A project's rules with its packs' under them: the branch and commit templates are the project's, else the
    /// first pack's that has them; each pack's notes and role rules come before the project's, named by pack, so an
    /// agent sees where a rule comes from and the project's own, last, win.
    public static func rules(_ own: ProjectRules, packs: [Pack]) -> ProjectRules {
        let packs = packs.filter { !$0.rules.isEmpty }
        guard !packs.isEmpty else { return own }
        var merged = own
        if merged.branch.trimmingCharacters(in: .whitespaces).isEmpty {
            merged.branch = packs.first { !$0.rules.branch.trimmingCharacters(in: .whitespaces).isEmpty }?.rules.branch ?? ""
        }
        if merged.commit.trimmingCharacters(in: .whitespaces).isEmpty {
            merged.commit = packs.first { !$0.rules.commit.trimmingCharacters(in: .whitespaces).isEmpty }?.rules.commit ?? ""
        }
        func section(_ pack: Pack, _ text: String) -> String { "From the pack \(pack.name):\n" + text }
        let ownNotes = own.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        merged.notes = (packs.compactMap { pack in
            let notes = pack.rules.notes.trimmingCharacters(in: .whitespacesAndNewlines)
            return notes.isEmpty ? nil : section(pack, notes)
        } + (ownNotes.isEmpty ? [] : [packs.contains { !$0.rules.notes.isEmpty } ? "The project's own:\n" + ownNotes : ownNotes]))
            .joined(separator: "\n\n")
        let handles = Set(own.agents.keys).union(packs.flatMap(\.rules.agents.keys))
        for handle in handles {
            let parts = packs.compactMap { pack in pack.rules.agents[handle].map { section(pack, $0) } }
            guard !parts.isEmpty else { continue }
            merged.agents[handle] = (parts + [own.agents[handle].map { "The project's own:\n" + $0 }].compactMap { $0 }).joined(separator: "\n\n")
        }
        return merged
    }

    /// What role `handle` gets of `packs`' skills, as skills: the later layer first, so the project's packs win
    /// over AI Studio's own in a `SkillBook`. The base pack's skills, whose roles are AI Studio's, go to every
    /// role whose handle AI Studio doesn't know.
    public static func skills(for handle: String, packs: [Pack], builtInRoles: Set<String>) -> [Skill] {
        packs.sorted { $0.layer > $1.layer }.flatMap { pack in
            let given = pack.layer == .base && !builtInRoles.contains(handle) ? pack.skills : pack.skills(for: handle)
            return given.map { skill in
                if let content = skill.content {
                    return Skill(name: skill.name, description: skill.description, content: content, origin: pack.layer == .base ? BuiltInSkills.origin : "pack \(pack.name)")
                }
                return Skill(name: skill.name, description: skill.description, path: skill.path ?? "", host: LocalHost(), origin: "pack \(pack.name)")
            }
        }
    }
}
