import Foundation

/// JSON with its objects' keys in the order they were written, numbers as written: what a database sent, read
/// without losing what JSONSerialization drops.
public indirect enum JSONNode: Sendable, Equatable {
    case object([Field])
    case array([JSONNode])
    case string(String)
    case number(String)
    case bool(Bool)
    case null

    public struct Field: Sendable, Equatable {
        public let key: String
        public let value: JSONNode

        public init(key: String, value: JSONNode) {
            self.key = key
            self.value = value
        }
    }

    public static func parse(_ text: String) -> JSONNode? {
        var reader = Reader(bytes: Array(text.utf8))
        guard let node = reader.value() else { return nil }
        reader.skipSpace()
        return reader.index == reader.bytes.count ? node : nil
    }

    public subscript(key: String) -> JSONNode? {
        if case .object(let fields) = self { return fields.first { $0.key == key }?.value }
        return nil
    }

    /// The node written back as compact JSON.
    public var json: String {
        switch self {
        case .object(let fields): "{" + fields.map { Self.quoted($0.key) + ":" + $0.value.json }.joined(separator: ",") + "}"
        case .array(let items): "[" + items.map(\.json).joined(separator: ",") + "]"
        case .string(let text): Self.quoted(text)
        case .number(let raw): raw
        case .bool(let value): value ? "true" : "false"
        case .null: "null"
        }
    }

    /// The node laid out two spaces a level, its keys in their order.
    public func pretty(_ indent: String = "") -> String {
        let inner = indent + "  "
        switch self {
        case .object(let fields) where !fields.isEmpty:
            return "{\n" + fields.map { inner + Self.quoted($0.key) + ": " + $0.value.pretty(inner) }.joined(separator: ",\n") + "\n" + indent + "}"
        case .array(let items) where !items.isEmpty:
            return "[\n" + items.map { inner + $0.pretty(inner) }.joined(separator: ",\n") + "\n" + indent + "]"
        default:
            return json
        }
    }

    static func quoted(_ text: String) -> String {
        let data = (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
    }

    private struct Reader {
        let bytes: [UInt8]
        var index = 0

        mutating func skipSpace() {
            while index < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[index]) { index += 1 }
        }

        mutating func value() -> JSONNode? {
            skipSpace()
            guard index < bytes.count else { return nil }
            switch bytes[index] {
            case UInt8(ascii: "{"):
                index += 1
                var fields: [Field] = []
                skipSpace()
                if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return .object(fields) }
                while true {
                    skipSpace()
                    guard let key = string() else { return nil }
                    skipSpace()
                    guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { return nil }
                    index += 1
                    guard let value = value() else { return nil }
                    fields.append(Field(key: key, value: value))
                    skipSpace()
                    guard index < bytes.count else { return nil }
                    if bytes[index] == UInt8(ascii: "}") { index += 1; return .object(fields) }
                    guard bytes[index] == UInt8(ascii: ",") else { return nil }
                    index += 1
                }
            case UInt8(ascii: "["):
                index += 1
                var items: [JSONNode] = []
                skipSpace()
                if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                while true {
                    guard let item = value() else { return nil }
                    items.append(item)
                    skipSpace()
                    guard index < bytes.count else { return nil }
                    if bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                    guard bytes[index] == UInt8(ascii: ",") else { return nil }
                    index += 1
                }
            case UInt8(ascii: "\""):
                return string().map(JSONNode.string)
            case UInt8(ascii: "t"): return literal("true", .bool(true))
            case UInt8(ascii: "f"): return literal("false", .bool(false))
            case UInt8(ascii: "n"): return literal("null", .null)
            default:
                let start = index
                while index < bytes.count, "+-.eE0123456789".utf8.contains(bytes[index]) { index += 1 }
                return index > start ? .number(String(decoding: bytes[start..<index], as: UTF8.self)) : nil
            }
        }

        mutating func literal(_ word: String, _ node: JSONNode) -> JSONNode? {
            let end = index + word.utf8.count
            guard end <= bytes.count, Array(bytes[index..<end]) == Array(word.utf8) else { return nil }
            index = end
            return node
        }

        mutating func string() -> String? {
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { return nil }
            let start = index
            index += 1
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if byte == UInt8(ascii: "\\") { index += 1 } else if byte == UInt8(ascii: "\"") {
                    return try? JSONDecoder().decode(String.self, from: Data(bytes[start..<index]))
                }
            }
            return nil
        }
    }
}

/// A MongoDB value read from canonical Extended JSON, as the documents view shows it: what it is and how it
/// reads — `ObjectId('…')`, a date, a number without its wrapper.
public struct BSONValue: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case document = "Object", array = "Array", string = "String", int32 = "Int32", int64 = "Int64"
        case double = "Double", decimal = "Decimal128", objectId = "ObjectId", date = "Date", bool = "Boolean"
        case null = "Null", binary = "Binary", regex = "RegExp", timestamp = "Timestamp", other = "Other"
    }

    public let kind: Kind
    public let node: JSONNode

    public init(_ node: JSONNode) {
        self.node = node
        kind = Self.kind(of: node)
    }

    /// The fields of a document or the items of an array, as values.
    public var children: [(key: String, value: BSONValue)] {
        switch (kind, node) {
        case (.document, .object(let fields)): fields.map { ($0.key, BSONValue($0.value)) }
        case (.array, .array(let items)): items.enumerated().map { (String($0.offset), BSONValue($0.element)) }
        default: []
        }
    }

    /// One line: a scalar as mongosh would write it, a document or an array by its size.
    public var summary: String {
        switch kind {
        case .document: "Object (\(children.count))"
        case .array: "Array (\(children.count))"
        default: scalar
        }
    }

    /// A scalar's text, a container's JSON.
    public var scalar: String {
        switch kind {
        case .string: if case .string(let text) = node { return text }
        case .int32: return wrapped("$numberInt") ?? node.json
        case .int64: return wrapped("$numberLong") ?? node.json
        case .double: return wrapped("$numberDouble") ?? node.json
        case .decimal: return wrapped("$numberDecimal") ?? node.json
        case .objectId: return "ObjectId('\(wrapped("$oid") ?? "")')"
        case .date: return Self.dateText(node["$date"])
        case .bool: if case .bool(let value) = node { return value ? "true" : "false" }
        case .null: return "null"
        case .binary:
            let subtype = node["$binary"]?["subType"].flatMap { if case .string(let s) = $0 { s } else { nil } } ?? ""
            let base64 = node["$binary"]?["base64"].flatMap { if case .string(let s) = $0 { s } else { nil } } ?? ""
            return subtype == "04" ? "UUID('\(Self.uuid(base64))')" : "Binary('\(base64.prefix(40))\(base64.count > 40 ? "…" : "")', \(subtype))"
        case .regex:
            let pattern = node["$regularExpression"]?["pattern"].flatMap { if case .string(let s) = $0 { s } else { nil } } ?? ""
            let options = node["$regularExpression"]?["options"].flatMap { if case .string(let s) = $0 { s } else { nil } } ?? ""
            return "/\(pattern)/\(options)"
        case .timestamp:
            let t = node["$timestamp"]?["t"]?.json ?? "0", i = node["$timestamp"]?["i"]?.json ?? "0"
            return "Timestamp({ t: \(t), i: \(i) })"
        case .document, .array, .other: break
        }
        return node.json
    }

    private func wrapped(_ key: String) -> String? {
        if case .string(let text)? = node[key] { return text }
        return nil
    }

    private static func kind(of node: JSONNode) -> Kind {
        switch node {
        case .string: return .string
        case .bool: return .bool
        case .null: return .null
        case .number(let raw): return raw.contains(".") || raw.contains("e") ? .double : .int32
        case .array: return .array
        case .object(let fields):
            guard fields.count >= 1, let first = fields.first?.key, first.hasPrefix("$") else { return .document }
            switch first {
            case "$oid": return .objectId
            case "$date": return .date
            case "$numberInt": return .int32
            case "$numberLong": return .int64
            case "$numberDouble": return .double
            case "$numberDecimal": return .decimal
            case "$binary": return .binary
            case "$regularExpression": return .regex
            case "$timestamp": return .timestamp
            case "$uuid": return .binary
            default: return fields.count == 1 ? .other : .document
            }
        }
    }

    /// `{"$numberLong": "…"}` milliseconds, or an ISO text: as ISO 8601 with milliseconds, in UTC.
    private static func dateText(_ value: JSONNode?) -> String {
        var milliseconds: Double?
        switch value {
        case .object?: if case .string(let raw)? = value?["$numberLong"] { milliseconds = Double(raw) }
        case .string(let text)?: return text
        case .number(let raw)?: milliseconds = Double(raw)
        default: break
        }
        guard let milliseconds else { return value?.json ?? "" }
        return Date(timeIntervalSince1970: milliseconds / 1000).formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: true).timeSeparator(.colon)) + "Z"
    }

    private static func uuid(_ base64: String) -> String {
        guard let data = Data(base64Encoded: base64), data.count == 16 else { return base64 }
        let hex = data.map { String(format: "%02x", $0) }.joined()
        let parts = [hex.prefix(8), hex.dropFirst(8).prefix(4), hex.dropFirst(12).prefix(4), hex.dropFirst(16).prefix(4), hex.dropFirst(20)]
        return parts.joined(separator: "-")
    }
}

/// A document as the helper sent it: canonical Extended JSON, which keeps every type, and mongosh's way of
/// writing it, to read and edit.
public struct BSONDocument: Sendable, Equatable, Identifiable {
    public let ejson: String
    public let shell: String
    public let value: BSONValue

    public var id: String { ejson }

    public init(ejson: String, shell: String) {
        self.ejson = ejson
        self.shell = shell
        value = BSONValue(JSONNode.parse(ejson) ?? .object([]))
    }

    public var fields: [(key: String, value: BSONValue)] { value.children }

    /// Its `_id` as canonical Extended JSON, to pick it out again; nil when it has none.
    public var idJSON: String? { value.node["_id"]?.json }

    /// The `_id` as the list shows it.
    public var idText: String {
        value.node["_id"].map { BSONValue($0).scalar } ?? "(no _id)"
    }

    /// The columns of a set of documents: every top-level field, in the order they first come.
    public static func columns(of documents: [BSONDocument]) -> [String] {
        var seen = Set<String>()
        var columns: [String] = []
        for document in documents {
            for field in document.fields where seen.insert(field.key).inserted { columns.append(field.key) }
        }
        return columns
    }
}
