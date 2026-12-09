import Databases
import Foundation

/// A column a CustomResourceDefinition asks its objects to be listed with (`additionalPrinterColumns`), as kubectl
/// get shows them.
public struct KubePrinterColumn: Sendable, Hashable {
    public let name: String
    /// string, integer, number, boolean or date.
    public let type: String
    public let jsonPath: String
    /// 0 is shown by default; more only in kubectl's wide output.
    public let priority: Int
    public let description: String?

    public init(name: String, type: String, jsonPath: String, priority: Int = 0, description: String? = nil) {
        self.name = name
        self.type = type
        self.jsonPath = jsonPath
        self.priority = priority
        self.description = description
    }
}

extension KubeKind {
    /// The kind a CustomResourceDefinition makes, at its stored (else first served) version; nil when it serves none.
    public static func custom(_ definition: JSONNode) -> KubeKind? {
        guard let group = definition.at("spec", "group")?.string, let plural = definition.at("spec", "names", "plural")?.string,
              let kind = definition.at("spec", "names", "kind")?.string else { return nil }
        let versions = (definition.at("spec", "versions")?.items ?? []).filter { $0["served"] != .bool(false) }
        guard let version = versions.first(where: { $0["storage"] == .bool(true) }) ?? versions.first,
              let name = version["name"]?.string else { return nil }
        let columns = (version["additionalPrinterColumns"]?.items ?? []).compactMap { column -> KubePrinterColumn? in
            guard let title = column["name"]?.string, let path = column["jsonPath"]?.string else { return nil }
            return KubePrinterColumn(name: title, type: column["type"]?.string ?? "string", jsonPath: path,
                                     priority: column["priority"]?.int ?? 0, description: column["description"]?.string)
        }
        return KubeKind(id: "\(plural).\(group)", title: kind, group: .custom, base: "/apis/\(group)/\(name)", plural: plural,
                        namespaced: definition.at("spec", "scope")?.string != "Cluster", symbol: "puzzlepiece.extension",
                        apiGroup: group, printerColumns: columns)
    }
}

extension KubeClient {
    /// The cluster's custom kinds, by API group and then title; empty when the user may not list definitions.
    public func customKinds() async throws -> [KubeKind] {
        let list = try await get("/apis/apiextensions.k8s.io/v1/customresourcedefinitions")
        return (list["items"]?.items ?? []).compactMap(KubeKind.custom)
            .sorted { ($0.apiGroup ?? "", $0.title) < ($1.apiGroup ?? "", $1.title) }
    }
}

/// The JSONPath subset printer columns use: `.a.b`, `['a.b']`, `a\.b`, `[0]`, `[-1]`, `[*]`, `..` is not, and filters
/// `[?(@.type=="Ready")]` (also `!=`, and a bare `[?(@.field)]`). Several matches are joined with commas, as
/// kubectl does.
public enum KubeJSONPath {
    enum Step: Equatable {
        case field(String)
        case index(Int)
        case all
        case filter(path: [String], op: String?, value: String?)
    }

    public static func value(_ path: String, in object: JSONNode) -> String? {
        let found = evaluate(path, in: object)
        guard !found.isEmpty else { return nil }
        return found.map(text).joined(separator: ",")
    }

    static func text(_ node: JSONNode) -> String {
        switch node {
        case .string(let text): text
        case .number(let text): text
        case .bool(let value): value ? "true" : "false"
        case .null: ""
        default: node.json
        }
    }

    public static func evaluate(_ path: String, in object: JSONNode) -> [JSONNode] {
        guard let steps = parse(path) else { return [] }
        var nodes = [object]
        for step in steps {
            nodes = nodes.flatMap { node -> [JSONNode] in
                switch step {
                case .field(let key): return node[key].map { [$0] } ?? []
                case .index(let index):
                    let items = node.items
                    let at = index < 0 ? items.count + index : index
                    return items.indices.contains(at) ? [items[at]] : []
                case .all:
                    if case .array(let items) = node { return items }
                    return node.fields.map(\.value)
                case .filter(let path, let op, let value):
                    return node.items.filter { item in
                        var current: JSONNode? = item
                        for key in path { current = current?[key] }
                        guard let current else { return false }
                        guard let op, let value else { return current != .null && current != .bool(false) }
                        let matches = text(current) == value
                        return op == "==" ? matches : !matches
                    }
                }
            }
        }
        return nodes
    }

    static func parse(_ path: String) -> [Step]? {
        var text = path.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("{"), text.hasSuffix("}") { text = String(text.dropFirst().dropLast()) }
        if text.hasPrefix("$") { text.removeFirst() }
        var steps: [Step] = []
        var characters = Array(text)[...]
        func field() -> String {
            var name = ""
            while let next = characters.first, next != ".", next != "[" {
                characters.removeFirst()
                if next == "\\", let escaped = characters.first {
                    characters.removeFirst()
                    name.append(escaped)
                } else {
                    name.append(next)
                }
            }
            return name
        }
        while let next = characters.first {
            if next == "." {
                characters.removeFirst()
                if characters.first == "." { return nil }
                let name = field()
                if name == "*" { steps.append(.all) } else if !name.isEmpty { steps.append(.field(name)) }
            } else if next == "[" {
                guard let close = closing(characters) else { return nil }
                let inner = String(characters[characters.index(after: characters.startIndex)..<close]).trimmingCharacters(in: .whitespaces)
                characters = characters[characters.index(after: close)...]
                if inner == "*" {
                    steps.append(.all)
                } else if let index = Int(inner) {
                    steps.append(.index(index))
                } else if inner.hasPrefix("'") || inner.hasPrefix("\"") {
                    steps.append(.field(String(inner.dropFirst().dropLast())))
                } else if inner.hasPrefix("?("), inner.hasSuffix(")") {
                    guard let filter = filter(String(inner.dropFirst(2).dropLast())) else { return nil }
                    steps.append(filter)
                } else {
                    return nil
                }
            } else {
                let name = field()
                guard !name.isEmpty else { return nil }
                steps.append(.field(name))
            }
        }
        return steps
    }

    /// The `]` that closes the bracket at the start, past quotes inside it.
    static func closing(_ characters: ArraySlice<Character>) -> ArraySlice<Character>.Index? {
        var quote: Character?
        var index = characters.index(after: characters.startIndex)
        while index < characters.endIndex {
            let character = characters[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character == "]" {
                return index
            }
            index = characters.index(after: index)
        }
        return nil
    }

    /// `@.a.b=="x"`, `@.a!='x'` or `@.a`.
    static func filter(_ text: String) -> Step? {
        let parts: [String]
        let op: String?
        if let range = text.range(of: "==") {
            parts = [String(text[..<range.lowerBound]), String(text[range.upperBound...])]
            op = "=="
        } else if let range = text.range(of: "!=") {
            parts = [String(text[..<range.lowerBound]), String(text[range.upperBound...])]
            op = "!="
        } else {
            parts = [text]
            op = nil
        }
        let left = parts[0].trimmingCharacters(in: .whitespaces)
        guard left.hasPrefix("@") else { return nil }
        let path = left.dropFirst().split(separator: ".").map(String.init)
        var value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : nil
        if let quoted = value, quoted.count >= 2, let first = quoted.first, first == "'" || first == "\"", quoted.last == first {
            value = String(quoted.dropFirst().dropLast())
        }
        return .filter(path: path, op: op, value: value)
    }
}

/// An object found by Go to Resource: its kind, name and namespace.
public struct KubeObjectName: Sendable, Hashable, Identifiable {
    public let kind: String
    public let name: String
    public let namespace: String?
    public var id: String { "\(kind)|\(namespace ?? "")|\(name)" }

    public init(kind: String, name: String, namespace: String?) {
        self.kind = kind
        self.name = name
        self.namespace = namespace
    }
}

extension KubeClient {
    /// The names of a kind's objects, as metadata alone: what Go to Resource searches, without reading whole objects.
    public func names(_ kind: KubeKind, namespace: String?) async throws -> [KubeObjectName] {
        let data = try await fetch(kind.path(namespace: namespace), query: [:],
                                   accept: "application/json;as=PartialObjectMetadataList;g=meta.k8s.io;v=v1, application/json")
        guard let list = JSONNode.parse(String(decoding: data, as: UTF8.self)) else { return [] }
        return list["items"]?.items.compactMap { item in
            item.at("metadata", "name")?.string.map { KubeObjectName(kind: kind.id, name: $0, namespace: item.at("metadata", "namespace")?.string) }
        } ?? []
    }

    /// The Helm releases' names, from their Secrets' labels.
    public func helmNames(namespace: String?) async throws -> [KubeObjectName] {
        let data = try await fetch(KubeKind.secrets.path(namespace: namespace), query: ["labelSelector": "owner=helm"],
                                   accept: "application/json;as=PartialObjectMetadataList;g=meta.k8s.io;v=v1, application/json")
        guard let list = JSONNode.parse(String(decoding: data, as: UTF8.self)) else { return [] }
        var seen = Set<String>()
        return list["items"]?.items.compactMap { item -> KubeObjectName? in
            guard let name = item.at("metadata", "labels", "name")?.string else { return nil }
            let namespace = item.at("metadata", "namespace")?.string
            guard seen.insert("\(namespace ?? "")/\(name)").inserted else { return nil }
            return KubeObjectName(kind: "helm", name: name, namespace: namespace)
        } ?? []
    }
}

/// Go to Resource's matching: every word of the query in the name, kind or namespace, names starting with the
/// first word first, then shorter names.
public enum KubeSearch {
    public static func matches(_ objects: [KubeObjectName], query: String, title: (String) -> String) -> [KubeObjectName] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        let found = objects.filter { object in
            let text = "\(object.name) \(object.namespace ?? "") \(title(object.kind))".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
        return found.sorted { a, b in
            let aStarts = a.name.lowercased().hasPrefix(words[0]), bStarts = b.name.lowercased().hasPrefix(words[0])
            if aStarts != bStarts { return aStarts }
            return (a.name.count, a.name) < (b.name.count, b.name)
        }
    }
}
