import Foundation

/// MCP servers' tools sent only when the agent needs them. Every step sends every tool's description, and a server
/// such as GitHub's brings dozens with long schemas — some 22,000 tokens on every step of a project agent that never
/// touches GitHub. Past `threshold` tokens the deferrable tools go as names with a line each in `load_tools`, and
/// those the agent loads are sent whole from the next step. What is loaded is read from the conversation itself —
/// `load_tools` calls and the tools called — so it holds across turns, and the tools stay the same bytes between
/// loads for the prompt cache.
public enum ToolLoading {
    /// Omit infrastructure listings from the opening note only. Discovery and permissions
    /// remain available if a later request needs the service.
    public static func isService(server: String, tool: String) -> Bool {
        let parts = (server + " " + tool).lowercased().split { !$0.isLetter && !$0.isNumber }
        return parts.contains { serviceNames.contains(String($0)) }
    }

    private static let serviceNames: Set<String> = [
        "kube", "k8s", "kubernetes", "helm", "docker", "postgres", "postgresql", "mysql", "mongo",
        "mongodb", "redis", "sql", "clickhouse", "database", "databases", "kafka", "rabbitmq", "vault"
    ]

    public static let serviceScope = """
    Use project services only when the current task needs them. Never probe or start services merely because \
    their tools are available. Routine source edits, native builds, tests, Git operations and app releases \
    require no service checks unless a requested step depends on one. Use the project's tools for service \
    operations. Never substitute shell commands, install clients, seek credentials or switch engines or targets. \
    For container isolation, recovery or integration tests, discover the built-in docker_* tools first. \
    Check the selected engine through its status tool before reporting it unavailable. Request its approved \
    start if needed, then verify readiness. A missing terminal client does not indicate engine state. \
    If a necessary tool is missing, ask the user.
    """

    public static let name = "load_tools"

    /// Discovery uses the catalog already available to this agent. It never calls a server.
    public static func preference(external: Bool) -> String {
        let discovery = external
            ? "Search the available MCP catalog for the relevant capability, including deferred tools."
            : "Check the provided tools and, if present, load_tools. Load only relevant names."
        return """
        Before choosing how to act on each request, check permitted project MCP tools first. \(discovery) \
        Prefer a matching tool over a browser, shell or other workaround. Use a browser for explicit browser \
        requests, visual checks, or uncovered work only when allowed. Never probe services for discovery \
        or bypass permissions, denials or service rules.
        """
    }

    /// External sessions keep earlier instructions. Send changes once, including a reset on resume.
    public static func preferenceUpdate(enabled: Bool, previous: Bool?, resumed: Bool) -> String? {
        guard previous != enabled else { return nil }
        if enabled { return preference(external: true) }
        guard previous == true || resumed else { return nil }
        return "The general MCP-first preference is now off. All project service rules and permissions still apply."
    }

    /// Keep a large server discoverable without repeating its schemas or all its names.
    public static func catalogHint(_ names: [String], preferMCP: Bool) -> String {
        guard names.count > 12 else { return names.joined(separator: ", ") }
        let count = "\(names.count) tools, see the tool catalog"
        guard preferMCP else { return count }
        let sorted = names.sorted()
        let samples = [sorted[0], sorted[sorted.count / 2], sorted[sorted.count - 1]]
        return count + " (examples: " + samples.map { String($0.prefix(64)) }.joined(separator: ", ") + ")"
    }
    /// Deferrable tools at most this size, in tokens, are all sent as they are.
    static let threshold = 4_000

    /// The tools a step sends: the others, then `load_tools` and the deferrable ones loaded so far — or all as
    /// they are when the deferrable ones are few.
    public static func specs(_ tools: [any Tool], conversation: [ModelMessage]) -> [ToolSpec] {
        Catalog(tools).specs(conversation)
    }

    /// MCP definitions are fixed for a run. Encode large schemas once, while
    /// allowing local tools (such as the task list) to refresh their descriptions.
    struct Catalog {
        private let tools: [any Tool]
        private let schemas: [(spec: ToolSpec, cost: Int)]
        private let listing: ToolSpec?
        private let listingCost: Int

        init(_ tools: [any Tool]) {
            let specs = tools.filter(\.deferrable).map(\.spec)
            let weighted = specs.map { ($0, size([$0])) }
            let listing = weighted.reduce(0) { $0 + $1.1 } > threshold ? spec(listing: specs) : nil
            self.tools = listing == nil ? tools : tools.filter { !$0.deferrable }
            schemas = weighted
            self.listing = listing
            listingCost = listing.map { size([$0]) } ?? 0
        }

        func specs(_ conversation: [ModelMessage]) -> [ToolSpec] {
            specs(loaded: loadedNames(in: conversation))
        }

        func specs(loaded: Set<String>) -> [ToolSpec] {
            let fixed = tools.map(\.spec)
            guard let listing else { return fixed }
            let idleCost = schemas.reduce(0) { $0 + (loaded.contains($1.spec.name) ? 0 : $1.cost) }
            if idleCost <= listingCost { return fixed + schemas.map(\.spec) }
            return fixed + [listing] + schemas.compactMap { loaded.contains($0.spec.name) ? $0.spec : nil }
        }
    }

    /// The list an agent's own program gets over the tool bridge: the core tools, `load_tools` with a line for each
    /// of the rest, and the rest loaded so far. Byte-stable until `loading` changes.
    public static func bridged(_ tools: [any Tool], loading: BridgeLoading) -> [ToolSpec] {
        Catalog(tools).specs(loaded: loading.names)
    }

    /// Programs known to read `tools/list` again on `notifications/tools/list_changed`: only for these may the deferred
    /// tools wait behind `load_tools`. Others (Codex) read the list once, as they start, and get all of it.
    public static func refetchesOnListChange(program: String?) -> Bool {
        guard let program else { return false }
        return ["claude", "claude-acp"].contains(program)
    }

    /// Whether the deferred tools were put behind `load_tools` for these tools.
    public static func defers(_ tools: [any Tool]) -> Bool {
        Catalog(tools).specs(loaded: []).contains { $0.name == name }
    }

    /// How a summary names the tools loaded in the turns it replaced, so they stay loaded after it.
    static let keptPrefix = "[Tools loaded before this summary: "

    /// The line a summary carries for the tools loaded or called in the turns it replaces; nil when there were none.
    static func keptLine(for folded: [ModelMessage]) -> String? {
        let names = loadedNames(in: folded)
        return names.isEmpty ? nil : keptPrefix + names.sorted().joined(separator: ", ") + "]"
    }

    /// The names loaded or called in the conversation, and those a summary says were.
    static func loadedNames(in conversation: [ModelMessage]) -> Set<String> {
        var names: Set<String> = []
        // Retire idle schemas in batches at user boundaries to avoid invalidating the
        // prompt cache in the middle of a tool loop. They remain in load_tools.
        let start = conversation.indices.reversed().lazy.filter { conversation[$0].role == .user }.dropFirst(7).first ?? 0
        for message in conversation[start...] {
            for part in message.parts {
                switch part {
                case .toolCall(let call):
                    if call.name == name { names.formUnion(requested(call.arguments)) } else { names.insert(call.name) }
                case .text(let text) where message.role == .user && text.contains(keptPrefix):
                    for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix(keptPrefix) {
                        let list = line.dropFirst(keptPrefix.count).trimmingCharacters(in: CharacterSet(charactersIn: "]"))
                        names.formUnion(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
                    }
                default:
                    break
                }
            }
        }
        return names
    }

    public static func requested(_ arguments: JSONValue) -> [String] {
        arguments["names"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    /// `load_tools`, listing what it loads: each tool's name and the start of its description.
    static func spec(listing tools: [ToolSpec]) -> ToolSpec {
        let lines = tools.map { tool in
            let about = tool.description.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return "- \(tool.name): \(about.count > 100 ? about.prefix(100) + "…" : about)"
        }
        return ToolSpec(
            name: name,
            description: """
            Load tools of the project's MCP servers before using them; from the next step they are among your tools. \
            Load only what the work needs. Reload tools after eight user turns without use. The tools:
            \(lines.joined(separator: "\n"))
            """,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object(["names": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                                         "description": .string("The tools' names, as listed.")])]),
                "required": .array([.string("names")]),
            ]),
            risk: .read
        )
    }

    /// What a `load_tools` call answers.
    public static func result(_ arguments: JSONValue, among tools: [any Tool]) -> ToolResult {
        let names = requested(arguments)
        let known = Set(tools.filter(\.deferrable).map(\.spec.name))
        let unknown = names.filter { !known.contains($0) }
        guard unknown.isEmpty, !names.isEmpty else {
            return ToolResult(names.isEmpty ? "Name the tools to load." : "No such tools: \(unknown.joined(separator: ", ")). Use the names load_tools lists.", isError: true)
        }
        return ToolResult("Loaded: \(names.joined(separator: ", ")). They are among your tools from the next step.")
    }

    static func size(_ specs: [ToolSpec]) -> Int {
        specs.reduce(0) { $0 + ($1.name.utf8.count + $1.description.utf8.count + $1.inputSchema.json().count) / 3 }
    }
}

/// What an agent's program has loaded through `load_tools` on the bridge. There is no conversation to read it from,
/// so it is kept by turn: a tool loaded or called stays among the program's tools for the next seven turns after
/// its last use, as in AI Studio's own loop, and the list changes only when this does.
public struct BridgeLoading: Sendable, Equatable {
    public static let retainedTurns = 7
    private var used: [String: Int] = [:]
    private var turn = 0

    public init() {}

    public var names: Set<String> { Set(used.keys) }

    /// A new user turn; true when tools went idle and so the list changed.
    public mutating func beginTurn() -> Bool {
        turn += 1
        let before = used.count
        used = used.filter { turn - $0.value <= Self.retainedTurns }
        return used.count != before
    }

    /// Tools loaded or called; true when one was not loaded and so the list changed.
    public mutating func use(_ names: [String]) -> Bool {
        var changed = false
        for name in names {
            if used.updateValue(turn, forKey: name) == nil { changed = true }
        }
        return changed
    }
}
