import AgentKit
import Foundation

/// Lets an agent pass its task on to another project — the code done, to the project that deploys it — when its
/// role or the project's rules say so. A new task is made there with what was done, given to one of that project's
/// agents, who starts on it at once; this task stays here. It asks the user every time, in every mode: it starts work
/// in another project, and two projects passing a task back and forth on their own would never end.
public struct PassToProjectTool: Tool {
    /// Another project and the agents it has.
    public struct Target: Sendable, Equatable {
        public let name: String
        public let agents: [String]

        public init(name: String, agents: [String]) {
            self.name = name
            self.agents = agents
        }
    }

    /// Makes and starts the task there; returns what to tell the model, or throws why it couldn't.
    public typealias Pass = @Sendable (_ project: String, _ agent: String, _ note: String) async throws -> String

    public static let name = "pass_to_project"

    let targets: [Target]
    let pass: Pass

    public init(targets: [Target], pass: @escaping Pass) {
        self.targets = targets
        self.pass = pass
    }

    var listing: String {
        targets.map { "\($0.name) (\($0.agents.map { "@" + $0 }.joined(separator: ", ")))" }.joined(separator: "; ")
    }

    public var spec: ToolSpec {
        ToolSpec(
            name: Self.name,
            description: "Pass this task on to another project, such as from the code to the project that deploys it, when your instructions or the project's rules say to, or the user asks. A new task is made there with this task's description, its commits and pull requests and your last answer, given to the agent you name, which starts at once; it sees none of this project's files, so say in the note exactly what to do — which branch, commit, tag or version, which environment. Projects: \(listing).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "project": .object(["type": .string("string"), "description": .string("The project's name.")]),
                    "agent": .object(["type": .string("string"), "description": .string("The handle of one of its agents.")]),
                    "note": .object(["type": .string("string"), "description": .string("What to do there.")]),
                ]),
                "required": .array([.string("project"), .string("agent"), .string("note")]),
            ]),
            risk: .write,
            alwaysAsks: true
        )
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        let name = (arguments["project"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        guard let target = targets.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            return ToolResult("No project \(name). Projects: \(listing).", isError: true)
        }
        let handle = (arguments["agent"]?.stringValue ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        guard let agent = target.agents.first(where: { $0.caseInsensitiveCompare(handle) == .orderedSame }) else {
            return ToolResult("No agent @\(handle) in \(target.name). Its agents: \(target.agents.map { "@" + $0 }.joined(separator: ", ")).", isError: true)
        }
        let note = (arguments["note"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return ToolResult("Say in `note` what to do there.", isError: true) }
        do {
            return ToolResult(try await pass(target.name, agent, note))
        } catch {
            return ToolResult("It couldn't be passed on: \(error.localizedDescription)", isError: true)
        }
    }
}
