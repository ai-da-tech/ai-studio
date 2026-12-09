import Foundation
import Databases

/// A manifest of one or more YAML documents, each an object to apply as `kubectl apply --server-side` does. Only what
/// names the object is read here — apiVersion, kind, metadata's name and namespace —; the document itself goes to the
/// API server as it was written, and the server reads the YAML.
public struct KubeManifest: Sendable {
    public struct Document: Sendable, Hashable, Identifiable {
        public let text: String
        public let apiVersion: String
        public let kind: String
        public let name: String
        public let namespace: String?
        public var id: String { "\(apiVersion)|\(kind)|\(namespace ?? "")|\(name)" }

        /// `Deployment web (shop)`, as the review lists it.
        public var title: String { namespace.map { "\(kind) \(name) (\($0))" } ?? "\(kind) \(name)" }
    }

    public enum Problem: Error, LocalizedError, Equatable {
        case empty
        /// A document without apiVersion, kind or metadata.name; its number counts from 1.
        case unnamed(Int)
        case list

        public var errorDescription: String? {
            switch self {
            case .empty: String(localized: "There are no objects in the YAML.")
            case .unnamed(let number): String(localized: "Document \(number) needs apiVersion, kind and metadata.name.")
            case .list: String(localized: "Write a List's items as documents of their own, apart by ---.")
            }
        }
    }

    public let documents: [Document]

    public init(_ text: String) throws {
        var documents: [Document] = []
        for (number, part) in Self.split(text).enumerated() {
            let fields = Self.fields(part)
            guard let apiVersion = fields.apiVersion, let kind = fields.kind else {
                throw Problem.unnamed(number + 1)
            }
            if kind == "List" || kind.hasSuffix("List") && fields.name == nil { throw Problem.list }
            guard let name = fields.name else { throw Problem.unnamed(number + 1) }
            documents.append(Document(text: part, apiVersion: apiVersion, kind: kind, name: name, namespace: fields.namespace))
        }
        guard !documents.isEmpty else { throw Problem.empty }
        self.documents = documents
    }

    /// A manifest without its Secrets, as a dry run with `--hide-secret` prints it: what Helm's review compares.
    public static func withoutSecrets(_ text: String) -> String {
        split(text).filter { fields($0).kind != "Secret" }.joined(separator: "---\n")
    }

    /// The documents, apart by `---` lines; those with nothing but comments left out.
    static func split(_ text: String) -> [String] {
        var parts: [[Substring]] = [[]]
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line == "---" || line.hasPrefix("--- ") || line.hasPrefix("---\t") || line == "..." {
                parts.append([])
            } else {
                parts[parts.count - 1].append(line)
            }
        }
        return parts.compactMap { lines in
            let meaningful = lines.contains { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !trimmed.isEmpty && !trimmed.hasPrefix("#")
            }
            return meaningful ? lines.joined(separator: "\n") + "\n" : nil
        }
    }

    /// apiVersion and kind at the top, name and namespace right under metadata, in block style or `{ … }` on one line.
    static func fields(_ document: String) -> (apiVersion: String?, kind: String?, name: String?, namespace: String?) {
        var apiVersion: String?, kind: String?, name: String?, namespace: String?
        var inMetadata = false
        var metadataIndent: Int?
        for raw in document.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = line.prefix { $0 == " " }.count
            if indent == 0 {
                inMetadata = false
                guard let (key, value) = pair(trimmed) else { continue }
                switch key {
                case "apiVersion": apiVersion = value
                case "kind": kind = value
                case "metadata":
                    if let value, value.hasPrefix("{") {
                        let inner = flow(value)
                        name = inner["name"]
                        namespace = inner["namespace"]
                    } else {
                        inMetadata = true
                        metadataIndent = nil
                    }
                default: break
                }
            } else if inMetadata {
                if metadataIndent == nil { metadataIndent = indent }
                guard indent == metadataIndent, let (key, value) = pair(trimmed) else { continue }
                if key == "name" { name = value }
                if key == "namespace" { namespace = value }
            }
        }
        return (apiVersion, kind, name, namespace)
    }

    /// `key: value` with the value unquoted and its comment dropped; nil value when nothing follows the colon.
    private static func pair(_ line: String) -> (String, String?)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let key = unquote(String(line[..<colon]).trimmingCharacters(in: .whitespaces))
        var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        if let quote = value.first, quote == "\"" || quote == "'" {
            if let end = value.dropFirst().firstIndex(of: quote) { value = String(value[...end]) }
        } else if let hash = value.range(of: " #") {
            value = String(value[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        return (key, value.isEmpty ? nil : unquote(value))
    }

    /// `{name: a, namespace: b}` as a dictionary, one level only.
    private static func flow(_ text: String) -> [String: String] {
        let inner = text.trimmingCharacters(in: CharacterSet(charactersIn: "{} "))
        var result: [String: String] = [:]
        for item in inner.split(separator: ",") {
            if let (key, value) = pair(item.trimmingCharacters(in: .whitespaces)), let value { result[key] = value }
        }
        return result
    }

    private static func unquote(_ text: String) -> String {
        if text.count >= 2, let first = text.first, first == "\"" || first == "'", text.last == first {
            return String(text.dropFirst().dropLast())
        }
        return text
    }
}

/// Where the API server keeps a kind: its plural and whether it lives in a namespace, found by discovery.
public struct KubeResource: Sendable, Hashable {
    public let apiVersion: String
    public let plural: String
    public let namespaced: Bool

    var base: String { apiVersion.contains("/") ? "/apis/\(apiVersion)" : "/api/\(apiVersion)" }

    func path(name: String, namespace: String?) -> String {
        let escaped = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? name
        if namespaced, let namespace { return "\(base)/namespaces/\(namespace)/\(plural)/\(escaped)" }
        return "\(base)/\(plural)/\(escaped)"
    }
}

/// What applying a document did, or would do.
public struct KubeApplied: Sendable, Identifiable {
    public let document: KubeManifest.Document
    /// Its kind's plural, the id of a built-in kind's list.
    public let plural: String
    /// The namespace it went to: its own or the one given; nil for a cluster-wide kind.
    public let namespace: String?
    /// What the object was, as YAML without managed fields; nil when it is new.
    public let before: String?
    /// What it is, or would be, after.
    public let after: String
    public var id: String { document.id }
}

public enum KubeApplyError: Error, LocalizedError {
    case unknownKind(String, String)
    case failed(String, String)

    public var errorDescription: String? {
        switch self {
        case .unknownKind(let kind, let apiVersion): String(localized: "The cluster doesn't serve \(kind) in \(apiVersion).")
        case .failed(let title, let message): "\(title): \(message)"
        }
    }
}

extension KubeClient {
    /// Where a kind is kept, from the API server's discovery of its group and version.
    public func resource(apiVersion: String, kind: String) async throws -> KubeResource {
        let base = apiVersion.contains("/") ? "/apis/\(apiVersion)" : "/api/\(apiVersion)"
        let data: Data
        do {
            data = try await fetch(base, query: [:])
        } catch let failure as KubeClient.Failure where failure.status == 404 {
            throw KubeApplyError.unknownKind(kind, apiVersion)
        }
        guard let list = JSONNode.parse(String(decoding: data, as: UTF8.self)),
              let found = list["resources"]?.items.first(where: { $0["kind"]?.string == kind && $0["name"]?.string?.contains("/") == false }),
              let plural = found["name"]?.string else {
            throw KubeApplyError.unknownKind(kind, apiVersion)
        }
        return KubeResource(apiVersion: apiVersion, plural: plural, namespaced: found["namespaced"] == .bool(true))
    }

    /// Applies each document as `kubectl apply --server-side --force-conflicts` does, under AI Studio's field
    /// manager; one without a namespace goes to `namespace`. With `dryRun` the server checks and defaults them and
    /// keeps nothing — what Review Changes shows. Stops at the first the server refuses, saying which.
    public func apply(_ manifest: KubeManifest, namespace: String, dryRun: Bool) async throws -> [KubeApplied] {
        var resources: [String: KubeResource] = [:]
        var applied: [KubeApplied] = []
        for document in manifest.documents {
            let key = "\(document.apiVersion)|\(document.kind)"
            let resource: KubeResource
            if let known = resources[key] {
                resource = known
            } else {
                resource = try await self.resource(apiVersion: document.apiVersion, kind: document.kind)
                resources[key] = resource
            }
            let target = resource.namespaced ? (document.namespace ?? (namespace.isEmpty ? "default" : namespace)) : nil
            let path = resource.path(name: document.name, namespace: target)
            let before = try? await fetch(path, query: [:], accept: "application/yaml")
            var query = ["fieldManager": "ai-studio", "force": "true"]
            if dryRun { query["dryRun"] = "All" }
            do {
                let data = try await change("PATCH", path, query: query, body: Data(document.text.utf8),
                                            type: "application/apply-patch+yaml", accept: "application/yaml")
                // A Secret's values are shown as dots, as its YAML tab shows them.
                let shown = { (data: Data) in
                    let text = KubeYAML.withoutManagedFields(String(decoding: data, as: UTF8.self))
                    return document.kind == "Secret" && resource.apiVersion == "v1" ? KubeYAML.maskingSecretValues(text) : text
                }
                applied.append(KubeApplied(document: document, plural: resource.plural, namespace: target, before: before.map(shown), after: shown(data)))
            } catch {
                throw KubeApplyError.failed(document.title, error.localizedDescription)
            }
        }
        return applied
    }
}
