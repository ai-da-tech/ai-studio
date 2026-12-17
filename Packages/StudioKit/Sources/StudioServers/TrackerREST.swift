import Foundation
import MCP

/// JSON over HTTP for AI Studio's own tracker servers — YouTrack, Redmine, OpenProject: one server's address, its
/// auth header, and errors that say what to fix.
struct TrackerREST: Sendable {
    typealias JSON = [String: Any]

    let name: String
    let base: URL
    let headers: [String: String]
    let session: URLSession
    /// The server's own certificate authority, from `<NAME>_CA_SHA256` or `<NAME>_CA_FILE` of the server's settings.
    let trust: ServerTrust

    init(name: String, server: String, path: String, headers: [String: String],
         trust: ServerTrust? = nil) throws {
        var address = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { throw KafkaTools.Problem("Set the \(name) server's address.") }
        if !address.contains("://") { address = "https://" + address }
        while address.hasSuffix("/") { address.removeLast() }
        guard let url = URL(string: address + path) else { throw KafkaTools.Problem("“\(server)” isn’t a \(name) server’s address.") }
        self.name = name
        base = url
        self.headers = headers
        // The server's settings are the program's environment: YOUTRACK_CA_SHA256 and so on.
        let trust = trust ?? ServerTrust.from(environment: ProcessInfo.processInfo.environment, prefix: name.uppercased())
        self.trust = trust
        session = trust.session()
    }

    func data(_ method: String, _ path: String, query: [String: String] = [:], body: Any? = nil) async throws -> Data {
        guard var components = URLComponents(string: base.absoluteString + path) else { throw KafkaTools.Problem("Bad path \(path).") }
        components.setRESTQuery(query)
        guard let url = components.url else { throw KafkaTools.Problem("Bad path \(path).") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await ServerTrust.data(for: request, in: session)
        } catch {
            if let why = trust.explain(error, host: url.host() ?? name, prefix: name.uppercased()) { throw KafkaTools.Problem(why) }
            throw error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let object = try? JSONSerialization.jsonObject(with: data) as? JSON
            let message = (object?["error_description"] ?? object?["message"] ?? object?["error"] ?? (object?["errors"] as? [Any])?.first).map { "\($0)" }
            switch status {
            case 401: throw KafkaTools.Problem("\(name) didn't accept the token\(message.map { ": \($0)" } ?? "").")
            case 403: throw KafkaTools.Problem("\(name) refused: \(message ?? "the token's user may not do this").")
            case 404: throw KafkaTools.Problem("\(name) has no \(path), or the token's user can't see it.")
            default: throw KafkaTools.Problem("\(name) answered \(status)\(message.map { ": \($0)" } ?? "").")
            }
        }
        return data
    }

    func json(_ method: String = "GET", _ path: String, query: [String: String] = [:], body: Any? = nil) async throws -> Any {
        let data = try await data(method, path, query: query, body: body)
        return data.isEmpty ? [:] as JSON : try JSONSerialization.jsonObject(with: data)
    }

    func object(_ method: String = "GET", _ path: String, query: [String: String] = [:], body: Any? = nil) async throws -> JSON {
        guard let object = try await json(method, path, query: query, body: body) as? JSON else { throw KafkaTools.Problem("\(name)'s answer to \(path) isn't an object.") }
        return object
    }

    /// An answer as text for the agent: a string as it is, anything else as JSON, both kept short (`ToolOutput`).
    static func result(_ work: () async throws -> Any) async -> CallTool.Result {
        do {
            let answer = try await work()
            let text = try ToolOutput.text(answer)
            return CallTool.Result(content: [.text(text: text, annotations: nil, _meta: nil)])
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    /// The arguments of one call, read leniently: numbers given as text, `#12` as 12.
    struct Arguments {
        let values: [String: Value]

        func text(_ key: String) -> String? {
            let value = values[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }

        func integer(_ key: String) -> Int? {
            values[key]?.intValue ?? values[key]?.doubleValue.map { Int($0) }
                ?? values[key]?.stringValue.flatMap { Int($0.trimmingCharacters(in: .init(charactersIn: "#! "))) }
        }

        func required(_ key: String) throws -> String {
            guard let value = text(key) else { throw KafkaTools.Problem("Give \(key).") }
            return value
        }

        func number(_ key: String) throws -> Int {
            guard let value = integer(key) else { throw KafkaTools.Problem("Give \(key) as a number.") }
            return value
        }

        func limit(_ fallback: Int = 20) -> Int { min(max(integer("limit") ?? fallback, 1), 100) }
    }

    static func string(_ description: String) -> Value { .object(["type": "string", "description": .string(description)]) }
    static func integer(_ description: String) -> Value { .object(["type": "integer", "description": .string(description)]) }
    static let limit = integer("Up to 100; 20 by default.")
    static let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
    static let write = Tool.Annotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)
}

extension URLComponents {
    mutating func setRESTQuery(_ values: [String: String]) {
        guard !values.isEmpty else { return }
        queryItems = values.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // Form decoders read a literal plus as a space. Escape it after Foundation handles percent signs.
        percentEncodedQuery = percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    }
}
