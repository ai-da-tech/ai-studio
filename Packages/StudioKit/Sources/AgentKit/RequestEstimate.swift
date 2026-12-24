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
    public var total: Int { system + tools + history + results }

    public init() {}

    init(_ request: ModelRequest, retry: Bool, summary: Bool) {
        system = ContextBudget.tokens(request.system)
        tools = ContextBudget.size([], system: request.system, tools: request.tools) - system
        for message in request.messages {
            if message.role == .tool { results += ContextBudget.tokens(message) }
            else { history += ContextBudget.tokens(message) }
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
    }
}
