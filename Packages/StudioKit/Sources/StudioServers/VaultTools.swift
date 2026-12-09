import Foundation
import MCP
import Vault

/// AI Studio's own Vault MCP server's tools. Agents learn what is in Vault and where — mounts, folders, a secret's
/// field names, versions, metadata and what the token may do there — but never a value: whatever a tool answers
/// goes into the model's context. Where writes are allowed, a secret's field can be set to a value AI Studio
/// generates, which the agent doesn't see either.
public struct VaultTools: Sendable {
    let client: VaultClient
    let allowsWrites: Bool

    public init(connection: VaultConnection) {
        client = VaultClient(connection)
        allowsWrites = connection.allowsWrites
    }

    init(client: VaultClient, allowsWrites: Bool) {
        self.client = client
        self.allowsWrites = allowsWrites
    }

    private static func string(_ description: String) -> Value { .object(["type": "string", "description": .string(description)]) }

    public var tools: [Tool] {
        let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        let mount = Self.string("The KV mount, as vault_mounts lists it, such as secret.")
        let path = Self.string("The secret's path inside the mount, such as apps/billing/db.")
        var tools = [
            Tool(name: "vault_whoami", description: "Who the token is: its name, policies and how long it lasts.",
                 inputSchema: KafkaTools.schema([:]), annotations: read),
            Tool(name: "vault_mounts", description: "The KV mounts the token sees, with their KV version and description.",
                 inputSchema: KafkaTools.schema([:]), annotations: read),
            Tool(name: "vault_list", description: "The secrets and folders (ending with /) under a folder of a mount.",
                 inputSchema: KafkaTools.schema(["mount": mount, "path": Self.string("The folder, such as apps/; the mount's top when empty.")], required: ["mount"]),
                 annotations: read),
            Tool(name: "vault_describe", description: "A secret without its values: the names of its fields, its versions with when they were made, deleted or destroyed, its custom metadata, and what the token may do with it. Values are never given to agents; the user sees them on AI Studio's Vault page.",
                 inputSchema: KafkaTools.schema(["mount": mount, "path": path], required: ["mount", "path"]), annotations: read),
            Tool(name: "vault_search", description: "Secrets whose path contains a text, in one mount or all, up to 500 folders read.",
                 inputSchema: KafkaTools.schema(["text": Self.string("Part of the path, such as db or billing."), "mount": Self.string("Only this mount.")], required: ["text"]),
                 annotations: read),
        ]
        if allowsWrites {
            tools.append(Tool(name: "vault_generate", description: "Sets a field of a secret to a random value AI Studio makes, as the secret's next version; the other fields stay. The value isn't shown to the agent: an application reads it from Vault, the user on AI Studio's Vault page.",
                              inputSchema: KafkaTools.schema([
                                "mount": mount, "path": path, "field": Self.string("The field, such as password."),
                                "length": .object(["type": "integer", "description": "32 by default, 8 to 128."]),
                                "alphabet": .object(["type": "string", "enum": ["alphanumeric", "symbols", "hex"], "description": "alphanumeric by default."]),
                              ], required: ["mount", "path", "field"]),
                              annotations: Tool.Annotations(readOnlyHint: false, destructiveHint: false, openWorldHint: true)))
        }
        return tools
    }

    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            let answer = try await answer(name, arguments)
            let data = try JSONSerialization.data(withJSONObject: answer, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            return CallTool.Result(content: [.text(text: String(decoding: data, as: UTF8.self), annotations: nil, _meta: nil)])
        } catch let error as VaultError where error.isSignedOut {
            return CallTool.Result(content: [.text(text: "Not signed in to Vault, or the token expired: the user signs in on AI Studio's Databases page, under the Vault connection.", annotations: nil, _meta: nil)], isError: true)
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    private func text(_ arguments: [String: Value], _ name: String) -> String {
        arguments[name]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func mount(_ arguments: [String: Value]) async throws -> VaultMount {
        let name = text(arguments, "mount").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let mounts = try await client.mounts()
        guard let mount = mounts.first(where: { $0.name == name }) else {
            throw VaultError.message("No KV mount \(name). The token sees: \(mounts.map(\.name).joined(separator: ", ")).")
        }
        return mount
    }

    private static func time(_ date: Date?) -> Any { date.map { ISO8601DateFormatter().string(from: $0) } ?? NSNull() }

    func answer(_ name: String, _ arguments: [String: Value]) async throws -> Any {
        switch name {
        case "vault_whoami":
            let info = try await client.tokenInfo()
            return ["name": info.displayName, "policies": info.policies, "ttl_seconds": info.ttl, "renewable": info.renewable]
        case "vault_mounts":
            return try await client.mounts().map { ["mount": $0.name, "kv_version": $0.version, "description": $0.description] }
        case "vault_list":
            let mount = try await mount(arguments)
            var folder = text(arguments, "path")
            if !folder.isEmpty, !folder.hasSuffix("/") { folder += "/" }
            return try await client.list(mount, folder)
        case "vault_describe":
            let mount = try await mount(arguments)
            let path = text(arguments, "path")
            guard let secret = try await client.read(mount, path) else { throw VaultError.message("No secret \(mount.name)/\(path).") }
            var answer: [String: Any] = ["mount": mount.name, "path": path, "kv_version": mount.version,
                                         "fields": secret.fields?.map(\.key) ?? [],
                                         "capabilities": try await client.capabilities([VaultClient.dataPath(mount, path)]).values.first ?? []]
            if secret.fields == nil { answer["note"] = secret.destroyed ? "The current version is destroyed." : "The current version is deleted; it can be undeleted." }
            if let metadata = try await client.metadata(mount, path) {
                answer["current_version"] = metadata.currentVersion
                answer["versions"] = metadata.versions.map { ["version": $0.number, "created": Self.time($0.created), "deleted": Self.time($0.deleted), "destroyed": $0.destroyed] }
                answer["custom_metadata"] = metadata.custom
                answer["updated"] = Self.time(metadata.updated)
            }
            return answer
        case "vault_search":
            var mounts = try await client.mounts()
            if !text(arguments, "mount").isEmpty { mounts = [try await mount(arguments)] }
            return try await client.search(text(arguments, "text"), in: mounts).map { $0.mount.name + "/" + $0.path }
        case "vault_generate":
            guard allowsWrites else { throw VaultError.message("This Vault server doesn't allow writes.") }
            let mount = try await mount(arguments)
            let path = text(arguments, "path")
            let field = text(arguments, "field")
            guard !path.isEmpty, !field.isEmpty else { throw VaultError.message("Give the secret's path and the field.") }
            let length = min(max(arguments["length"]?.intValue ?? 32, 8), 128)
            let current = try await client.read(mount, path)
            if current != nil, current?.fields == nil { throw VaultError.message("The secret's current version is deleted or destroyed; the user restores it first.") }
            var fields = current?.fields ?? []
            fields.removeAll { $0.key == field }
            fields.append(VaultField(key: field, value: Self.generated(length: length, alphabet: text(arguments, "alphabet"))))
            let version = try await client.write(mount, path, fields, cas: mount.version == 2 ? (current?.version ?? 0) : nil)
            var answer: [String: Any] = ["mount": mount.name, "path": path, "field": field, "fields": fields.map(\.key).sorted(), "value": "set, not shown"]
            if let version { answer["version"] = version }
            return answer
        default:
            throw VaultError.message("No tool \(name).")
        }
    }

    static func generated(length: Int, alphabet: String) -> String {
        let characters: [Character] = switch alphabet {
        case "hex": Array("0123456789abcdef")
        case "symbols": Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789!#%+-=_~^")
        default: Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        }
        var generator = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in characters[Int.random(in: 0..<characters.count, using: &generator)] })
    }
}
