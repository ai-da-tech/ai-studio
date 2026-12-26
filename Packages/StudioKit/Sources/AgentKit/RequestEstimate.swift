/// Estimated input sent over the wire. Retries and summaries overlap the input
/// categories. These figures never replace provider usage for billing or limits.
public struct RequestEstimate: Sendable, Equatable, Codable {
    public private(set) var system = 0
    public private(set) var tools = 0
    public private(set) var history = 0
    public private(set) var results = 0
    public private(set) var retries = 0
    public private(set) var summaries = 0
    public private(set) var delegated = 0
    /// Tool results by the tool that returned them, to show where the input goes.
    public private(set) var byTool: [String: Int] = [:]
    public var total: Int { system + tools + history + results }

    public init() {}

    init(_ request: ModelRequest, retry: Bool, summary: Bool) {
        system = ContextBudget.tokens(request.system)
        tools = ContextBudget.size([], system: request.system, tools: request.tools) - system
        var names: [String: String] = [:]
        for message in request.messages {
            if message.role == .tool {
                results += ContextBudget.tokens(message)
                var overhead = ContextBudget.tokens(ModelMessage(role: .tool, parts: []))
                let envelope = overhead
                for part in message.parts {
                    guard case .toolResult(let id, _) = part else { continue }
                    byTool[names[id] ?? "?", default: 0] += ContextBudget.tokens(ModelMessage(role: .tool, parts: [part])) - envelope + overhead
                    overhead = 0
                }
            } else {
                history += ContextBudget.tokens(message)
                for case .toolCall(let call) in message.parts { names[call.id] = call.name }
            }
        }
        if retry { retries = total }
        if summary { summaries = total }
    }

    public mutating func add(_ input: Self, subagent: Bool = false) {
        system += input.system
        tools += input.tools
        history += input.history
        results += input.results
        retries += input.retries
        summaries += input.summaries
        delegated += subagent ? input.total : input.delegated
        byTool.merge(input.byTool, uniquingKeysWith: +)
    }

    /// The tools whose results took the most input, largest first.
    public func topTools(_ count: Int = 5) -> [(name: String, tokens: Int)] {
        byTool.sorted { $0.value > $1.value || $0.value == $1.value && $0.key < $1.key }.prefix(count).map { ($0.key, $0.value) }
    }

    private enum CodingKeys: String, CodingKey { case system, tools, history, results, retries, summaries, delegated, byTool }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        system = try c.decodeIfPresent(Int.self, forKey: .system) ?? 0
        tools = try c.decodeIfPresent(Int.self, forKey: .tools) ?? 0
        history = try c.decodeIfPresent(Int.self, forKey: .history) ?? 0
        results = try c.decodeIfPresent(Int.self, forKey: .results) ?? 0
        retries = try c.decodeIfPresent(Int.self, forKey: .retries) ?? 0
        summaries = try c.decodeIfPresent(Int.self, forKey: .summaries) ?? 0
        delegated = try c.decodeIfPresent(Int.self, forKey: .delegated) ?? 0
        byTool = try c.decodeIfPresent([String: Int].self, forKey: .byTool) ?? [:]
    }
}
