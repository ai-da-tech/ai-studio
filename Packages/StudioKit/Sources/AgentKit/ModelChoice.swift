/// A model a provider offers, as its list of models describes it: what to pick from in Settings.
public struct ModelChoice: Sendable, Equatable, Hashable, Codable, Identifiable {
    /// What the provider expects in a request.
    public var id: String
    /// Its own name for people, when it has one.
    public var name: String?
    /// Its context window in tokens, when the provider says.
    public var context: Int?
    /// The largest window it can be given, when that is more than its own (Codex).
    public var maxContext: Int?
    /// The efforts it takes, in the provider's words, when the provider says; empty when it takes none.
    public var efforts: [String]?
    public var defaultEffort: String?

    public init(id: String, name: String? = nil, context: Int? = nil, maxContext: Int? = nil, efforts: [String]? = nil, defaultEffort: String? = nil) {
        self.id = id
        self.name = name
        self.context = context
        self.maxContext = maxContext
        self.efforts = efforts
        self.defaultEffort = defaultEffort
    }
}
