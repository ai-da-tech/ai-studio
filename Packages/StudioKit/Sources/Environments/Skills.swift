import AgentKit
import BuiltinTools
import Foundation

/// A skill: instructions for one kind of work in a folder with a `SKILL.md` — Claude Code's format, so the
/// skills a user already has work here. Its front matter gives a name and when to use it; agents see that list
/// and load a skill's instructions with `use_skill` when the work matches.
public struct Skill: Sendable {
    public let name: String
    public let description: String
    /// The `SKILL.md`, on `host`.
    public let path: String
    public let host: any ProjectHost
    /// Where it comes from, for people: "~/.claude/skills", "lime/.claude/skills".
    public let origin: String
}

public enum Skills {
    /// Folders of skills in a repository.
    public static let projectFolders = [".claude/skills", ".ai-studio/skills"]

    /// AI Studio's own folder of skills on this Mac.
    public static var studioFolder: URL {
        URL.applicationSupportDirectory.appending(path: "AI Studio/Skills", directoryHint: .isDirectory)
    }

    /// The folders of skills on this Mac: Claude Code's and AI Studio's.
    public static var macFolders: [String] {
        [NSHomeDirectory() + "/.claude/skills", studioFolder.path(percentEncoded: false)]
    }

    /// Front matter's `name` and `description` (a plain, quoted or folded `>`/`|` value) and the text after it.
    static func parse(_ text: String) -> (name: String?, description: String?, body: String) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            return (nil, nil, text)
        }
        var fields: [String: String] = [:]
        var index = 1
        while index < end {
            let line = lines[index]
            index += 1
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if [">", "|", ">-", "|-", ""].contains(value) {
                var folded: [String] = []
                while index < end, lines[index].hasPrefix(" ") || lines[index].hasPrefix("\t") || lines[index].isEmpty {
                    folded.append(lines[index].trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                value = folded.filter { !$0.isEmpty }.joined(separator: value.hasPrefix("|") ? "\n" : " ")
            } else if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                value = String(value.dropFirst().dropLast())
            }
            fields[key] = value
        }
        let body = lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (fields["name"], fields["description"], body)
    }

    /// The skills in `folders` on `host` — each a folder with a `SKILL.md` — named for people by `origin(folder)`.
    public static func find(in folders: [String], on host: any ProjectHost, origin: (String) -> String) async -> [Skill] {
        guard !folders.isEmpty else { return [] }
        let globs = folders.map { Shell.quote($0) + "/*/SKILL.md" }.joined(separator: " ")
        // In sh: a login zsh stops at a pattern that matches nothing.
        let loop = #"for f in \#(globs); do [ -f "$f" ] && printf '%s\n' "$f"; done; true"#
        guard let listed = try? await host.run("sh -c " + Shell.quote(loop), in: "/", timeout: .seconds(20)) else { return [] }
        var skills: [Skill] = []
        for path in listed.output.split(separator: "\n").map(String.init) where path.hasPrefix("/") && path.hasSuffix("/SKILL.md") {
            guard let data = try? await host.read(path) else { continue }
            let (name, description, _) = parse(String(decoding: data.prefix(16_000), as: UTF8.self))
            let folder = (path as NSString).deletingLastPathComponent
            let root = (folder as NSString).deletingLastPathComponent
            skills.append(Skill(name: name ?? (folder as NSString).lastPathComponent, description: description ?? "",
                                path: path, host: host, origin: origin(root)))
        }
        return skills
    }

    /// This Mac's skills.
    public static func onMac() async -> [Skill] {
        await find(in: macFolders, on: LocalHost()) { $0.replacingOccurrences(of: NSHomeDirectory(), with: "~") }
    }

    /// A project's skills, in its repositories' folders of skills.
    public static func inProject(_ folders: [String], on host: any ProjectHost) async -> [Skill] {
        await find(in: folders.flatMap { folder in projectFolders.map { (folder as NSString).appendingPathComponent($0) } }, on: host) { root in
            let parts = root.split(separator: "/")
            return parts.suffix(3).joined(separator: "/")
        }
    }
}

/// The skills an agent has: their list for its instructions and `use_skill` to load one. A project's skill wins
/// over one of the same name on this Mac.
public struct SkillBook: Sendable {
    public let skills: [Skill]

    public init(_ skills: [Skill]) {
        var seen = Set<String>()
        self.skills = skills.filter { seen.insert($0.name.lowercased()).inserted }
    }

    /// The most of the list that goes into the instructions.
    static let promptLimit = 10_000

    public func prompt() -> String? {
        guard !skills.isEmpty else { return nil }
        var lines: [String] = []
        var size = 0
        for skill in skills {
            let line = "- \(skill.name): \(skill.description.prefix(400)) (\(skill.origin))"
            size += line.utf8.count
            if size > Self.promptLimit { break }
            lines.append(line)
        }
        return """
        Skills — instructions for particular kinds of work. When what you are asked to do matches one, call \
        use_skill with its name before starting, and follow what it says:
        \(lines.joined(separator: "\n"))
        """
    }

    public var tools: [any Tool] { skills.isEmpty ? [] : [UseSkill(book: self)] }

    struct UseSkill: Tool {
        let book: SkillBook
        var spec: ToolSpec {
            ToolSpec(
                name: "use_skill",
                description: "Loads a skill's instructions by its name, from the list of skills in your instructions.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object(["name": .object(["type": .string("string")])]),
                    "required": .array([.string("name")])
                ]),
                risk: .read
            )
        }

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            let name = (arguments["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            guard let skill = book.skills.first(where: { $0.name.lowercased() == name }) else {
                return ToolResult("There is no skill named \(name). The skills: " + book.skills.map(\.name).joined(separator: ", "), isError: true)
            }
            let text = String(decoding: try await skill.host.read(skill.path), as: UTF8.self)
            let folder = (skill.path as NSString).deletingLastPathComponent
            return ToolResult("""
            Skill \(skill.name), from \(skill.path). Files it names are in \(folder)\(skill.host is LocalHost ? " on this Mac" : ""); read them when it says to.

            \(Skills.parse(text).body)
            """)
        }
    }
}
