import AgentKit
import Foundation
import Store

/// An agent's memory between conversations: what it was told to keep goes into its instructions every time, and
/// it keeps or drops a note with `remember` and `forget`. Both change what every later conversation starts with,
/// so they go through the permission gate; the user sees all notes in Agents → Rules, Skills & Templates → Memory.
public struct AgentMemory: Sendable {
    let store: MemoryStore
    /// The project the agent works on; nil in a chat.
    let projectID: UUID?
    let agentID: String

    public init(store: MemoryStore, projectID: UUID?, agentID: String) {
        self.store = store
        self.projectID = projectID
        self.agentID = agentID
    }

    public var tools: [any Tool] { [Remember(memory: self), Forget(memory: self)] }

    /// The most of the notes that go into the instructions; the oldest are left out past it.
    static let promptLimit = 12_000

    /// The notes for the agent's instructions, or nil with none yet.
    public func prompt() -> String? {
        var notes = ((try? store.notes(for: projectID)) ?? []).map { note in
            "- [\(note.shortID)]\(note.projectID == nil ? "" : " (this project)") \(note.text)"
        }
        guard !notes.isEmpty else { return nil }
        while notes.joined(separator: "\n").utf8.count > Self.promptLimit, notes.count > 1 { notes.removeFirst() }
        return """
        What you remember from earlier conversations — kept with `remember`; the user sees and edits these in \
        Settings → Memory. Use them, but check one against what you find before acting on it, as it may be out of \
        date; `forget` one that turns out wrong:
        \(notes.joined(separator: "\n"))
        """
    }

    struct Remember: Tool {
        let memory: AgentMemory
        var spec: ToolSpec {
            ToolSpec(
                name: "remember",
                description: """
                Keeps a note for every later conversation: who the user is and how they like to work, what they \
                corrected or confirmed, a project's decisions, constraints and where things are. One fact per note, \
                a sentence or two, in the user's language, with the why when it isn't obvious. Not secrets, not \
                what the code, its docs or git already record, not what matters only to this conversation. To \
                change a note, forget it and keep the new one.
                """,
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "text": .object(["type": .string("string"), "description": .string("The note.")]),
                        "scope": .object([
                            "type": .string("string"),
                            "enum": .array([.string("everywhere"), .string("project")]),
                            "description": .string("everywhere: about the user, for every conversation; project: about this project only.")
                        ])
                    ]),
                    "required": .array([.string("text")])
                ]),
                risk: .write
            )
        }

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            let text = (arguments["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return ToolResult("Give the note's text.", isError: true) }
            let forProject = arguments["scope"]?.stringValue == "project"
            if forProject, memory.projectID == nil { return ToolResult("There is no project here; keep it for everywhere.", isError: true) }
            let note = MemoryNote(projectID: forProject ? memory.projectID : nil, text: text, author: memory.agentID)
            try memory.store.save(note)
            return ToolResult("Kept as \(note.shortID).")
        }
    }

    struct Forget: Tool {
        let memory: AgentMemory
        var spec: ToolSpec {
            ToolSpec(
                name: "forget",
                description: "Drops a note from memory by its id, the 8 characters in brackets before it.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object(["id": .object(["type": .string("string")])]),
                    "required": .array([.string("id")])
                ]),
                risk: .write
            )
        }

        func call(_ arguments: JSONValue) async throws -> ToolResult {
            guard let note = try memory.store.note(arguments["id"]?.stringValue ?? "", for: memory.projectID) else {
                return ToolResult("There is no note with that id.", isError: true)
            }
            try memory.store.delete(note.id)
            return ToolResult("Forgot \(note.shortID).")
        }
    }
}
