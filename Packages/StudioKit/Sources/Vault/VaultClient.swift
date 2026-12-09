import Foundation
import Secrets

// HashiCorp Vault over its HTTP API, without the vault CLI: who the token is, the KV mounts it may see, their folders
// and secrets — KV version 2 with its versions, deleted, undeleted and destroyed, and version 1 — and what the token
// may do on a path. The token comes from the server's settings or from the Keychain, where signing in through OIDC
// puts it; it is never written anywhere else.

/// Where a Vault is and how AI Studio signs in to it, from the project's Vault MCP server's settings.
public struct VaultConnection: Sendable, Hashable {
    public enum Auth: Sendable, Hashable {
        /// A token given in the settings or saved in the Keychain.
        case token
        /// Signing in through an OIDC provider (Keycloak and the like), as `vault login -method=oidc` does.
        case oidc(mount: String, role: String)
    }

    public var address: String
    public var namespace: String?
    public var auth: Auth
    /// A PEM file of the authorities that signed the server's certificate, when the system doesn't trust it.
    public var caFile: String?
    /// The server's certificate isn't checked at all.
    public var skipsVerify = false
    /// AI Studio's page and the agents may write: new versions, generated secrets, deletes.
    public var allowsWrites = false
    /// VAULT_TOKEN of the settings, which wins over a saved one.
    public var token: String?

    public init(address: String, namespace: String? = nil, auth: Auth = .token) {
        self.address = Self.normalized(address)
        self.namespace = namespace
        self.auth = auth
    }

    static func normalized(_ address: String) -> String {
        var address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !address.isEmpty, !address.contains("://") { address = "https://" + address }
        while address.hasSuffix("/") { address.removeLast() }
        return address
    }

    /// From an MCP server's environment: VAULT_ADDR, VAULT_NAMESPACE, VAULT_TOKEN, VAULT_AUTH_METHOD (token or oidc),
    /// VAULT_AUTH_MOUNT, VAULT_OIDC_ROLE, VAULT_CACERT, VAULT_SKIP_VERIFY, VAULT_ALLOW_WRITES.
    public static func from(environment: [String: String]) -> VaultConnection? {
        func value(_ name: String) -> String? {
            let value = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        guard let address = value("VAULT_ADDR") else { return nil }
        let method = value("VAULT_AUTH_METHOD")?.lowercased() ?? (value("VAULT_OIDC_ROLE") != nil ? "oidc" : "token")
        var connection = VaultConnection(address: address, namespace: value("VAULT_NAMESPACE"),
                                         auth: method == "oidc" ? .oidc(mount: value("VAULT_AUTH_MOUNT") ?? "oidc", role: value("VAULT_OIDC_ROLE") ?? "") : .token)
        connection.caFile = value("VAULT_CACERT").map { NSString(string: $0).expandingTildeInPath }
        connection.skipsVerify = ["true", "1"].contains(value("VAULT_SKIP_VERIFY")?.lowercased() ?? "")
        connection.allowsWrites = value("VAULT_ALLOW_WRITES")?.lowercased() == "true"
        connection.token = value("VAULT_TOKEN")
        return connection
    }

    /// The Keychain item a signed-in token is kept in, one per server and namespace.
    public var keychainAccount: String { "vault-token " + address + (namespace.map { " ns=" + $0 } ?? "") }

    /// The token to use: the settings' one, else the one saved when signing in.
    public func savedToken() -> String? {
        if let token { return token }
        return try? KeychainSecret(account: keychainAccount).read()
    }

    public func saveToken(_ token: String) throws { try KeychainSecret(account: keychainAccount).save(token) }
    public func forgetToken() throws { try KeychainSecret(account: keychainAccount).delete() }
}

public struct VaultError: LocalizedError, Sendable {
    public let status: Int
    public let messages: [String]

    public var errorDescription: String? {
        let text = messages.joined(separator: "; ")
        if messages.contains("invalid token") { return String(localized: "Vault doesn't know the token: it expired or was revoked.") }
        switch status {
        case 403: return text.isEmpty || text == "permission denied" ? String(localized: "Vault says the token may not do this (403).") : text
        case 503: return text.isEmpty ? String(localized: "Vault is sealed or in standby (503).") : text
        case 0: return text
        default: return text.isEmpty ? String(localized: "Vault answered \(status).") : text
        }
    }

    public var isPermissionDenied: Bool { status == 403 }
    /// The token is missing, expired or revoked.
    public var isSignedOut: Bool { status == 401 || (status == 403 && messages.contains { $0.contains("invalid token") || $0.contains("token") && $0.contains("expired") }) }

    /// Vault's "2 errors occurred:\n\t* permission denied\n\t* invalid token" is taken apart into its errors.
    public init(_ status: Int, _ messages: [String]) {
        self.status = status
        var parts: [String] = []
        for message in messages {
            for line in message.split(whereSeparator: \.isNewline) {
                var line = line.trimmingCharacters(in: .whitespaces)
                if line.hasSuffix("errors occurred:") || line.hasSuffix("error occurred:") { continue }
                if line.hasPrefix("* ") { line.removeFirst(2) }
                if !line.isEmpty, !parts.contains(line) { parts.append(line) }
            }
        }
        self.messages = parts
    }

    public static func message(_ text: String) -> VaultError { VaultError(0, [text]) }
}

/// A KV mount: its path ("secret/"), engine version and description.
public struct VaultMount: Sendable, Hashable, Identifiable {
    public var path: String
    public var version: Int
    public var description: String
    public var id: String { path }
    /// Its path without the slash.
    public var name: String { path.hasSuffix("/") ? String(path.dropLast()) : path }
}

/// Who the token is.
public struct VaultTokenInfo: Sendable, Equatable {
    public var displayName: String
    public var policies: [String]
    /// Seconds left; 0 for a token that doesn't expire.
    public var ttl: Int
    public var renewable: Bool
    public var expires: Date?
}

/// A field of a secret: its key, and its value as text — JSON for anything that isn't a string.
public struct VaultField: Sendable, Hashable, Identifiable {
    public var key: String
    public var value: String
    /// The value is a JSON number, object, list or boolean, written back as JSON.
    public var isJSON = false
    public var id: String { key }

    public init(key: String, value: String, isJSON: Bool = false) {
        self.key = key
        self.value = value
        self.isJSON = isJSON
    }
}

/// A secret's version as Vault keeps it.
public struct VaultVersion: Sendable, Hashable, Identifiable {
    public var number: Int
    public var created: Date?
    public var deleted: Date?
    public var destroyed: Bool
    public var id: Int { number }
    public var isReadable: Bool { deleted == nil && !destroyed }
}

/// What KV version 2 keeps of a secret besides its data.
public struct VaultMetadata: Sendable, Equatable {
    public var currentVersion: Int
    public var versions: [VaultVersion]
    public var custom: [String: String]
    public var maxVersions: Int
    public var casRequired: Bool
    public var created: Date?
    public var updated: Date?
}

/// A secret's fields at one version; nil fields where the version is deleted or destroyed.
public struct VaultSecret: Sendable, Equatable {
    public var fields: [VaultField]?
    public var version: Int?
    public var created: Date?
    public var deleted: Date?
    public var destroyed = false
}

public actor VaultClient {
    /// One HTTP exchange: the answer's body and status.
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, Int)

    public let connection: VaultConnection
    private var token: String?
    private let fetch: Fetch

    public init(_ connection: VaultConnection, token: String? = nil, fetch: Fetch? = nil) {
        self.connection = connection
        self.token = token ?? connection.savedToken()
        self.fetch = fetch ?? VaultTransport(connection).fetch
    }

    public var hasToken: Bool { token?.isEmpty == false }
    public func use(_ token: String?) { self.token = token }

    // MARK: HTTP

    typealias JSON = [String: Any]

    /// `path` after /v1/. A 404 answers nil unless `keepsNotFound`, for KV's deleted versions that answer 404 with metadata.
    func request(_ method: String, _ path: String, query: [URLQueryItem] = [], body: JSON? = nil, signedIn: Bool = true,
                 keepsNotFound: Bool = false) async throws -> JSON? {
        guard var components = URLComponents(string: connection.address + "/v1/" + path) else { throw VaultError.message("Not an address: \(connection.address)") }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw VaultError.message("Not a path: \(path)") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        if signedIn {
            guard let token, !token.isEmpty else { throw VaultError(401, [String(localized: "Not signed in to Vault.")]) }
            request.setValue(token, forHTTPHeaderField: "X-Vault-Token")
        }
        if let namespace = connection.namespace { request.setValue(namespace, forHTTPHeaderField: "X-Vault-Namespace") }
        request.setValue("true", forHTTPHeaderField: "X-Vault-Request")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, status) = try await fetch(request)
        let json = data.isEmpty ? nil : (try? JSONSerialization.jsonObject(with: data)) as? JSON
        if status == 404 { return keepsNotFound ? json : nil }
        guard (200..<300).contains(status) else {
            throw VaultError(status, (json?["errors"] as? [String]) ?? [String(decoding: data.prefix(300), as: UTF8.self)].filter { !$0.isEmpty })
        }
        return json
    }

    /// The answer as JSON text, for what the typed calls don't cover; "" when there is none.
    func requestText(_ method: String, _ path: String, body: sending JSON? = nil) async throws -> String {
        guard let answer = try await request(method, path, body: body) else { return "" }
        return String(decoding: try JSONSerialization.data(withJSONObject: answer), as: UTF8.self)
    }

    static func path(_ parts: String...) -> String {
        parts.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }.filter { !$0.isEmpty }
            .map { $0.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "?#"))) ?? String($0) }.joined(separator: "/") }
            .joined(separator: "/")
    }

    static func date(_ value: Any?) -> Date? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date.timeIntervalSince1970 > 0 ? date : nil }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
    }

    // MARK: Token

    public func tokenInfo() async throws -> VaultTokenInfo {
        let data = try await request("GET", "auth/token/lookup-self")?["data"] as? JSON ?? [:]
        return VaultTokenInfo(displayName: data["display_name"] as? String ?? "", policies: data["policies"] as? [String] ?? [],
                              ttl: data["ttl"] as? Int ?? 0, renewable: data["renewable"] as? Bool ?? false, expires: Self.date(data["expire_time"]))
    }

    /// Renews the token as far as its role allows; seconds it now has.
    @discardableResult
    public func renew() async throws -> Int {
        let auth = try await request("POST", "auth/token/renew-self", body: [:])?["auth"] as? JSON
        return auth?["lease_duration"] as? Int ?? 0
    }

    /// Revokes the token on the server.
    public func revoke() async throws {
        _ = try await request("POST", "auth/token/revoke-self", body: [:])
        token = nil
    }

    // MARK: Mounts

    /// The KV mounts the token may see: the list Vault's own UI reads, filtered by the token's rights; sys/mounts
    /// where that isn't there.
    public func mounts() async throws -> [VaultMount] {
        var secret = (try? await request("GET", "sys/internal/ui/mounts"))??["data"] as? JSON
        secret = secret?["secret"] as? JSON
        if secret == nil {
            let all = try await request("GET", "sys/mounts")
            secret = (all?["data"] as? JSON) ?? all
        }
        return (secret ?? [:]).compactMap { path, value -> VaultMount? in
            guard let mount = value as? JSON, ["kv", "generic"].contains(mount["type"] as? String ?? "") else { return nil }
            let options = mount["options"] as? JSON
            let version = Int(options?["version"] as? String ?? "") ?? (options?["version"] as? Int) ?? 1
            return VaultMount(path: path, version: version, description: mount["description"] as? String ?? "")
        }
        .sorted { $0.path < $1.path }
    }

    // MARK: KV

    /// The keys under a folder: secrets, and folders ending with "/"; empty where there is nothing.
    public func list(_ mount: VaultMount, _ folder: String) async throws -> [String] {
        let path = mount.version == 2 ? Self.path(mount.path, "metadata", folder) : Self.path(mount.path, folder)
        let answer = try await request("GET", path + (folder.isEmpty ? "/" : ""), query: [URLQueryItem(name: "list", value: "true")])
        let keys = (answer?["data"] as? JSON)?["keys"] as? [String] ?? []
        return keys.sorted { ($0.hasSuffix("/") ? 0 : 1, $0.lowercased()) < ($1.hasSuffix("/") ? 0 : 1, $1.lowercased()) }
    }

    /// The secret's fields, at a version of KV 2 (the current one when nil).
    public func read(_ mount: VaultMount, _ path: String, version: Int? = nil) async throws -> VaultSecret? {
        if mount.version == 1 {
            guard let data = try await request("GET", Self.path(mount.path, path))?["data"] as? JSON else { return nil }
            return VaultSecret(fields: Self.fields(data))
        }
        let query = version.map { [URLQueryItem(name: "version", value: String($0))] } ?? []
        guard let answer = try await request("GET", Self.path(mount.path, "data", path), query: query, keepsNotFound: true),
              let data = answer["data"] as? JSON else { return nil }
        let metadata = data["metadata"] as? JSON ?? [:]
        return VaultSecret(fields: (data["data"] as? JSON).map(Self.fields), version: metadata["version"] as? Int, created: Self.date(metadata["created_time"]),
                           deleted: Self.date(metadata["deletion_time"]), destroyed: metadata["destroyed"] as? Bool ?? false)
    }

    static func fields(_ data: JSON) -> [VaultField] {
        data.map { key, value in
            if let text = value as? String { return VaultField(key: key, value: text) }
            let json = (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
            return VaultField(key: key, value: json, isJSON: true)
        }
        .sorted { $0.key.lowercased() < $1.key.lowercased() }
    }

    static func data(_ fields: [VaultField]) -> JSON {
        var data: JSON = [:]
        for field in fields where !field.key.isEmpty {
            if field.isJSON, let value = try? JSONSerialization.jsonObject(with: Data(field.value.utf8), options: [.fragmentsAllowed]) {
                data[field.key] = value
            } else {
                data[field.key] = field.value
            }
        }
        return data
    }

    public func metadata(_ mount: VaultMount, _ path: String) async throws -> VaultMetadata? {
        guard mount.version == 2, let data = try await request("GET", Self.path(mount.path, "metadata", path))?["data"] as? JSON else { return nil }
        let versions = (data["versions"] as? JSON ?? [:]).compactMap { key, value -> VaultVersion? in
            guard let number = Int(key), let version = value as? JSON else { return nil }
            return VaultVersion(number: number, created: Self.date(version["created_time"]), deleted: Self.date(version["deletion_time"]),
                                destroyed: version["destroyed"] as? Bool ?? false)
        }
        return VaultMetadata(currentVersion: data["current_version"] as? Int ?? 0, versions: versions.sorted { $0.number > $1.number },
                             custom: (data["custom_metadata"] as? JSON ?? [:]).compactMapValues { $0 as? String },
                             maxVersions: data["max_versions"] as? Int ?? 0, casRequired: data["cas_required"] as? Bool ?? false,
                             created: Self.date(data["created_time"]), updated: Self.date(data["updated_time"]))
    }

    /// Writes the fields as the secret's new version; with `cas`, only if the current version is still that one
    /// (0: only if there is none). The new version's number; nil on KV 1.
    @discardableResult
    public func write(_ mount: VaultMount, _ path: String, _ fields: [VaultField], cas: Int? = nil) async throws -> Int? {
        if mount.version == 1 {
            _ = try await request("POST", Self.path(mount.path, path), body: Self.data(fields))
            return nil
        }
        var body: JSON = ["data": Self.data(fields)]
        if let cas { body["options"] = ["cas": cas] }
        let answer = try await request("POST", Self.path(mount.path, "data", path), body: body)
        return (answer?["data"] as? JSON)?["version"] as? Int
    }

    /// KV 2: versions deleted (recoverable), undeleted, or destroyed for good.
    public enum VersionChange: String, Sendable { case delete, undelete, destroy }

    public func change(_ change: VersionChange, _ mount: VaultMount, _ path: String, versions: [Int]) async throws {
        _ = try await request(change == .destroy ? "PUT" : "POST", Self.path(mount.path, change.rawValue, path), body: ["versions": versions])
    }

    /// The secret with every version and its metadata (KV 2), or the secret (KV 1), gone for good.
    public func deleteAll(_ mount: VaultMount, _ path: String) async throws {
        _ = try await request("DELETE", mount.version == 2 ? Self.path(mount.path, "metadata", path) : Self.path(mount.path, path))
    }

    /// What the token may do on API paths: read, list, create, update, delete, sudo, deny, root.
    public func capabilities(_ paths: [String]) async throws -> [String: [String]] {
        guard let answer = try await request("POST", "sys/capabilities-self", body: ["paths": paths]) else { return [:] }
        let data = answer["data"] as? JSON ?? answer
        var result: [String: [String]] = [:]
        for path in paths { result[path] = data[path] as? [String] ?? [] }
        return result
    }

    /// The API path a secret's data is written to, for `capabilities`.
    public static func dataPath(_ mount: VaultMount, _ path: String) -> String {
        mount.version == 2 ? Self.path(mount.path, "data", path) : Self.path(mount.path, path)
    }

    /// Secrets whose path contains `text`, walking the mounts' folders breadth-first up to `limit` folders read.
    public func search(_ text: String, in mounts: [VaultMount], limit: Int = 500) async throws -> [(mount: VaultMount, path: String)] {
        let needle = text.lowercased()
        var found: [(VaultMount, String)] = []
        var queue = mounts.map { ($0, "") }
        var read = 0
        while !queue.isEmpty, read < limit {
            let (mount, folder) = queue.removeFirst()
            read += 1
            guard let keys = try? await list(mount, folder) else { continue }
            for key in keys {
                let path = folder + key
                if key.hasSuffix("/") {
                    queue.append((mount, path))
                } else if needle.isEmpty || path.lowercased().contains(needle) {
                    found.append((mount, path))
                }
            }
        }
        return found
    }
}

/// URLSession for one Vault: the system's trust, or the server's own authority, or none when asked.
struct VaultTransport: Sendable {
    let fetch: VaultClient.Fetch

    init(_ connection: VaultConnection) {
        let anchors = connection.caFile.flatMap { try? Self.certificates(pem: String(contentsOfFile: $0, encoding: .utf8)) } ?? []
        let delegate = TrustDelegate(anchors: anchors, skipsVerify: connection.skipsVerify)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        fetch = { request in
            let (data, response) = try await session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }

    static func certificates(pem: String) -> [SecCertificate] {
        pem.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().compactMap { block in
            guard let body = block.components(separatedBy: "-----END CERTIFICATE-----").first,
                  let der = Data(base64Encoded: body.filter { !$0.isWhitespace }) else { return nil }
            return SecCertificateCreateWithData(nil, der as CFData)
        }
    }

    final class TrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
        let anchors: [SecCertificate]
        let skipsVerify: Bool

        init(anchors: [SecCertificate], skipsVerify: Bool) {
            self.anchors = anchors
            self.skipsVerify = skipsVerify
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = challenge.protectionSpace.serverTrust,
                  skipsVerify || !anchors.isEmpty else { return (.performDefaultHandling, nil) }
            if skipsVerify { return (.useCredential, URLCredential(trust: trust)) }
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, false)
            return SecTrustEvaluateWithError(trust, nil) ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
        }
    }
}
