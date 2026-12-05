import AgentKit
import Foundation

/// The models a provider has, from its own list: `GET /models` on servers that speak OpenAI's API, `GET /v1/models`
/// on Claude's, which also gives each model's context window and efforts.
public enum ModelCatalog {
    public struct Failure: LocalizedError {
        public let status: Int
        public let body: String
        public var errorDescription: String? { "The provider answered \(status): \(body.prefix(300))" }
    }

    public static func models(on server: OpenAICompatibleBackend.Server, apiKey: String?, session: URLSession = .shared) async throws -> [ModelChoice] {
        var request = URLRequest(url: server.baseURL.appending(path: "models"))
        if let apiKey, !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "authorization") }
        return openAIModels(try await fetch(request, session: session))
    }

    public static func anthropicModels(apiKey: String, baseURL: URL = URL(string: "https://api.anthropic.com")!, session: URLSession = .shared) async throws -> [ModelChoice] {
        var models: [ModelChoice] = []
        var after: String?
        repeat {
            var components = URLComponents(url: baseURL.appending(path: "v1/models"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "limit", value: "1000")] + (after.map { [URLQueryItem(name: "after_id", value: $0)] } ?? [])
            var request = URLRequest(url: components.url!)
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue(AnthropicBackend.apiVersion, forHTTPHeaderField: "anthropic-version")
            let page = try await fetch(request, session: session)
            models += anthropicModels(page)
            after = page["has_more"] == .bool(true) ? page["last_id"]?.stringValue : nil
        } while after != nil
        return models
    }

    /// `{"data": [{"id": …}]}`, with OpenRouter's `name` and `context_length` when there. Gemini names its
    /// models `models/…`, which its chat endpoint takes without the prefix too.
    static func openAIModels(_ list: JSONValue) -> [ModelChoice] {
        (list["data"]?.arrayValue ?? []).compactMap { model in
            guard var id = model["id"]?.stringValue, !id.isEmpty else { return nil }
            if id.hasPrefix("models/") { id.removeFirst("models/".count) }
            return ModelChoice(id: id, name: model["name"]?.stringValue, context: model["context_length"]?.numberValue.map { Int($0) })
        }
        .sorted { $0.id < $1.id }
    }

    /// Claude's levels, in order, as far as the model's capabilities name them.
    static let anthropicEfforts = ["low", "medium", "high", "xhigh", "max"]

    static func anthropicModels(_ page: JSONValue) -> [ModelChoice] {
        (page["data"]?.arrayValue ?? []).compactMap { model in
            guard let id = model["id"]?.stringValue else { return nil }
            let effort = model["capabilities"]?["effort"]
            let efforts = effort.map { effort in
                effort["supported"] == .bool(true) ? anthropicEfforts.filter { effort[$0]?["supported"] == .bool(true) } : []
            }
            return ModelChoice(id: id, name: model["display_name"]?.stringValue,
                               context: model["max_input_tokens"]?.numberValue.map { Int($0) }, efforts: efforts)
        }
    }

    static func fetch(_ request: URLRequest, session: URLSession) async throws -> JSONValue {
        var request = request
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure(status: status, body: String(decoding: data, as: UTF8.self)) }
        return try JSONValue(json: data)
    }
}
