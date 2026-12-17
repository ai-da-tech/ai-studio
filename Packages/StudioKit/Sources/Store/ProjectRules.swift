import Foundation

/// How a project's work is done, whatever agent does it: the branch a task's changes go on, how its commits are
/// written, and anything else its agents must keep to. Each agent gets them with the task, so they hold whatever
/// model answers; Commit & Pull Request names the branch the same way.
///
/// `{key}` is the tracker's key of the task (`SHN-6476`, `12` for GitHub's `#12`), `{slug}` its title in a few
/// ASCII words, `{id}` the start of AI Studio's id of it, `{type}` the kind of change — feat, fix, docs… — which
/// the agent picks by the notes, and Commit & Pull Request takes as `feat` until it is changed.
///
/// Kept and shared as Markdown (`markdown`): the templates in front matter, the notes below it, so a team's rules
/// written for people — commit types, reviews, tests — go to agents as they are.
public struct ProjectRules: Hashable, Sendable, Codable {
    /// The branch template, such as `feat/{key}`; empty leaves branches to the agent and Commit & Pull Request.
    public var branch: String
    /// The commit message's subject template, such as `{type}: {key} {summary}`; empty lets the agent write one.
    public var commit: String
    /// Anything else, in Markdown.
    public var notes: String
    /// Rules for one role in this project, by its handle (`review`): only that agent gets them, in its instructions.
    public var agents: [String: String]
    public var instructionFiles: [String: [InstructionFile]] = [:]

    public var ruleHandles: Set<String> { Set(agents.keys).union(instructionFiles.keys) }

    public func instructions(for agent: String) -> String {
        InstructionFile.combined(agents[agent] ?? "", files: instructionFiles[agent] ?? [])
    }

    public init(branch: String = "", commit: String = "", notes: String = "", agents: [String: String] = [:]) {
        self.branch = branch
        self.commit = commit
        self.notes = notes
        self.agents = agents
    }

    /// Projects saved before rules were (`{}`) and rules that leave a part out read as empty.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        branch = try container.decodeIfPresent(String.self, forKey: .branch) ?? ""
        commit = try container.decodeIfPresent(String.self, forKey: .commit) ?? ""
        notes = try container.decodeIfPresent(String.self, forKey: .notes) ?? ""
        instructionFiles = try container.decodeIfPresent([String: [InstructionFile]].self, forKey: .instructionFiles) ?? [:]
        agents = (try container.decodeIfPresent([String: String].self, forKey: .agents) ?? [:]).filter { !Self.isBlank($0.value) }
    }

    private static func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// What `agent` is told on top of its role, in its instructions; nil when the project gives it no rules.
    public func agentRules(for agent: String) -> String? {
        let text = instructions(for: agent)
        guard !text.isEmpty else { return nil }
        return "The project's rules for you, @\(agent) — follow them in every task here, before anything else your role says:\n" + text
    }

    public var isEmpty: Bool {
        [branch, commit, notes].allSatisfy(Self.isBlank) && agents.values.allSatisfy(Self.isBlank) && instructionFiles.values.allSatisfy(\.isEmpty)
    }

    /// The template filled in for one task; nil when it is empty or needs a tracker key the task hasn't got.
    /// `{type}` stays for the agent unless `type` is given.
    public static func fill(_ template: String, key: String?, title: String, id: UUID, type: String? = nil) -> String? {
        let template = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !template.isEmpty else { return nil }
        let key = key.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#! ")) }.flatMap { $0.isEmpty ? nil : $0 }
        if template.contains("{key}"), key == nil { return nil }
        return template
            .replacingOccurrences(of: "{key}", with: key ?? "")
            .replacingOccurrences(of: "{slug}", with: slug(title))
            .replacingOccurrences(of: "{id}", with: id.uuidString.prefix(8).lowercased())
            .replacingOccurrences(of: "{type}", with: type ?? "{type}")
    }

    /// The task's branch by the template; nil leaves it to the agent. `{type}` stays unless `type` is given.
    public func branch(key: String?, title: String, id: UUID, type: String? = nil) -> String? {
        Self.fill(branch, key: key, title: title, id: id, type: type).map(Self.cleanBranch)
    }

    /// The task's commit subject by the template, `{summary}` — what the commit does — left for the agent; nil
    /// lets the agent write one.
    public func commitSubject(key: String?, title: String, id: UUID, type: String? = nil) -> String? {
        Self.fill(commit, key: key, title: title, id: id, type: type)
    }

    /// The whole subject, `summary` in place of `{summary}` or after the template's start when it has none.
    public func commitSubject(key: String?, title: String, id: UUID, type: String? = nil, summary: String) -> String? {
        guard let subject = commitSubject(key: key, title: title, id: id, type: type) else { return nil }
        return subject.contains("{summary}") ? subject.replacingOccurrences(of: "{summary}", with: summary) : subject + " " + summary
    }

    /// Whether `name` is the task's branch by the template, whatever kind of change the agent picked for `{type}`.
    public func isBranch(_ name: String, key: String?, title: String, id: UUID) -> Bool {
        guard let pattern = branch(key: key, title: title, id: id) else { return false }
        let parts = pattern.components(separatedBy: "{type}").map(NSRegularExpression.escapedPattern(for:))
        return name.range(of: "^" + parts.joined(separator: "[A-Za-z]+") + "$", options: .regularExpression) != nil
    }

    /// Whether the agent picks the kind of change for the branch or the commit.
    var hasType: Bool { branch.contains("{type}") || commit.contains("{type}") }

    /// What the agent is told, under the task: the branch to work on in every repository it changes, the commit
    /// subject, the notes. Nil when there is nothing to say.
    public func briefing(key: String?, title: String, id: UUID) -> String? {
        var lines: [String] = []
        if hasType {
            lines.append("- {type} below is the kind of change, one of those the rules allow (feat, fix, docs, refactor… — see the notes), picked for what the task is.")
        }
        if let branch = branch(key: key, title: title, id: id) {
            lines.append("- Work on the branch \(branch). In each repository you change, before your first edit there: if it is already on \(branch), stay; if the branch exists, switch to it (`git switch \(branch)`); otherwise create it from the repository's default branch brought up to date (`git switch -c \(branch) origin/<default>` after `git fetch`). Leave repositories you don't change on their branch. If a repository has uncommitted changes that aren't yours, stop and ask instead of switching.")
        }
        if let subject = commitSubject(key: key, title: title, id: id) {
            let written = subject.contains("{summary}") ? subject : subject + " {summary}"
            lines.append("- Commit subjects: \(written) — {summary} being what the commit does, in a few words in the language the rules are written in.")
        }
        let notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty { lines.append("\n" + notes) }
        guard !lines.isEmpty else { return nil }
        return "The project's rules — keep to them:\n" + lines.joined(separator: "\n")
    }

    // MARK: Markdown

    /// The rules as a Markdown file: `branch` and `commit` in front matter, the notes as the body, then each
    /// agent's rules after an `<!-- agent: review -->` line.
    public var markdown: String {
        var head: [String] = []
        if !branch.isEmpty { head.append("branch: \(branch)") }
        if !commit.isEmpty { head.append("commit: \(commit)") }
        var body = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        for agent in ruleHandles.sorted() {
            // Inline attachments in portable templates. Embedded delimiters must not change roles.
            let text = instructions(for: agent).replacing(/<!--\s*agent:/, with: "&lt;!-- agent:")
            guard !text.isEmpty else { continue }
            body += (body.isEmpty ? "" : "\n\n") + "<!-- agent: \(agent) -->\n" + text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !head.isEmpty else { return body + (body.isEmpty ? "" : "\n") }
        return "---\n" + head.joined(separator: "\n") + "\n---\n" + (body.isEmpty ? "" : "\n" + body + "\n")
    }

    /// Rules read from Markdown: front matter between `---` lines names `branch` and `commit` (quoted or not), the
    /// rest is the notes. A file without front matter is all notes.
    public init(markdown: String) {
        self.init()
        var lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            for line in lines[1..<end] {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                    value = String(value.dropFirst().dropLast())
                }
                switch name {
                case "branch": branch = value
                case "commit": commit = value
                default: break
                }
            }
            lines.removeSubrange(0...end)
        }
        // Each `<!-- agent: name -->` line starts that agent's rules, up to the next one.
        var current: String?
        var own: [String] = []
        var parts: [String: [String]] = [:]
        for line in lines {
            if let match = line.trimmingCharacters(in: .whitespaces).wholeMatch(of: /<!--\s*agent:\s*@?([A-Za-z0-9_-]+)\s*-->/) {
                current = String(match.1)
                continue
            }
            if let current { parts[current, default: []].append(line) } else { own.append(line) }
        }
        notes = own.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        agents = parts.mapValues { $0.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
    }

    /// The title in lowercase ASCII words joined by dashes, 40 characters at most.
    static func slug(_ title: String) -> String {
        var slug = ""
        for character in title.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber {
                slug.append(character)
            } else if !slug.isEmpty, slug.last != "-" {
                slug.append("-")
            }
        }
        slug = String(slug.prefix(40))
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug
    }

    /// What git takes as a branch: no spaces, no doubled or trailing slashes and dashes.
    static func cleanBranch(_ name: String) -> String {
        var name = name.replacingOccurrences(of: " ", with: "-")
        while name.contains("//") { name = name.replacingOccurrences(of: "//", with: "/") }
        while name.contains("--") { name = name.replacingOccurrences(of: "--", with: "-") }
        while name.hasSuffix("-") || name.hasSuffix("/") { name.removeLast() }
        return name
    }
}

/// A named set of rules, to give a new project the rules another has: AI Studio's own, and the Markdown files in
/// the templates folder — saved from a project, or put there by hand, one file a set, named after the file.
public struct ProjectRulesTemplate: Identifiable, Hashable, Sendable {
    public var name: String
    public var rules: ProjectRules
    /// The file it was read from; nil for AI Studio's own.
    public var file: URL?

    public var id: String { file?.path(percentEncoded: false) ?? "built-in:" + name }

    public init(name: String, rules: ProjectRules, file: URL? = nil) {
        self.name = name
        self.rules = rules
        self.file = file
    }

    /// AI Studio's own: a branch by the kind of change and the tracker's key, as teams with Jira usually name them,
    /// and one by the title.
    public static let builtIn: [ProjectRulesTemplate] = [
        ProjectRulesTemplate(name: "Branch by the change and the tracker's key", rules: ProjectRules(branch: "{type}/{key}", commit: "{type}: {key} {summary}", notes: conventionalTypes)),
        ProjectRulesTemplate(name: "Branch by the title", rules: ProjectRules(branch: "ai/{id}-{slug}")),
    ]

    /// The usual kinds of change, as Conventional Commits names them.
    static let conventionalTypes = """
    Commit types:
    - feat: a new feature
    - fix: a bug fix
    - docs: documentation only
    - style: formatting, white space — no change in what the code does
    - refactor: a change that neither fixes a bug nor adds a feature
    - perf: a change that makes it faster
    - test: tests added or corrected
    - chore: the build, tools and libraries
    """

    /// Where saved templates are kept: `~/.ai-studio/rules`, a folder people can open and share.
    public static var folder: URL { FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ai-studio/rules", directoryHint: .isDirectory) }

    /// The templates in `folder`, by name.
    public static func saved(in folder: URL = folder) -> [ProjectRulesTemplate] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "md" }.compactMap { file in
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return ProjectRulesTemplate(name: file.deletingPathExtension().lastPathComponent, rules: ProjectRules(markdown: text), file: file)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Writes `rules` as `<name>.md` in `folder`, replacing one of that name; returns the file.
    @discardableResult
    public static func save(_ rules: ProjectRules, named name: String, in folder: URL = folder) throws -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").trimmingCharacters(in: .whitespaces)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: (safe.isEmpty ? "Rules" : safe) + ".md")
        try rules.markdown.write(to: file, atomically: true, encoding: .utf8)
        return file
    }
}
