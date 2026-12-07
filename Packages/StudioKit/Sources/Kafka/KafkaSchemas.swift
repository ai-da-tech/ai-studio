import Foundation

/// Where a Confluent-compatible schema registry is, as mcp-confluent names it: `SCHEMA_REGISTRY_ENDPOINT`, with
/// `SCHEMA_REGISTRY_API_KEY` and `SCHEMA_REGISTRY_API_SECRET` when it signs in.
public struct KafkaSchemaRegistrySettings: Hashable, Sendable {
    public let url: URL
    public let user: String
    public let password: String

    public init(url: URL, user: String = "", password: String = "") {
        self.url = url
        self.user = user
        self.password = password
    }

    public static func from(environment env: [String: String]) -> KafkaSchemaRegistrySettings? {
        guard let text = env["SCHEMA_REGISTRY_ENDPOINT"], !text.isEmpty, let url = URL(string: text) else { return nil }
        return KafkaSchemaRegistrySettings(url: url, user: env["SCHEMA_REGISTRY_API_KEY"] ?? "", password: env["SCHEMA_REGISTRY_API_SECRET"] ?? "")
    }
}

/// A message written with a registry's schema, read back: the schema's id and kind, and the value as JSON.
public struct KafkaDecoded: Hashable, Sendable {
    public let schemaID: Int32
    /// AVRO, PROTOBUF or JSON.
    public let kind: String
    public let value: KafkaJSON
}

/// Messages in Confluent's wire format — a zero byte, the schema's id, the payload — read with their schemas,
/// which are fetched once each.
public actor KafkaSchemaRegistry {
    public let settings: KafkaSchemaRegistrySettings
    private var schemas: [Int32: Task<KafkaSchema, any Error>] = [:]
    private let session: URLSession

    public init(_ settings: KafkaSchemaRegistrySettings) {
        self.settings = settings
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration)
    }

    /// Whether the bytes look like Confluent's wire format.
    public nonisolated static func isFramed(_ data: Data) -> Bool { data.count >= 5 && data.first == 0 }

    /// The message read with its schema; nil when it isn't in the wire format.
    public func decode(_ data: Data) async throws -> KafkaDecoded? {
        guard Self.isFramed(data) else { return nil }
        let id = data.dropFirst().prefix(4).reduce(Int32(0)) { $0 << 8 | Int32($1) }
        let schema = try await schema(id)
        let payload = Data(data.dropFirst(5))
        switch schema {
        case .avro(let type, let names):
            var reader = KafkaAvroReader(data: payload, names: names)
            return KafkaDecoded(schemaID: id, kind: "AVRO", value: try reader.read(type))
        case .json:
            guard let value = KafkaJSON.parse(payload) else { throw KafkaFailure(message: "Message with schema \(id) isn't JSON.") }
            return KafkaDecoded(schemaID: id, kind: "JSON", value: value)
        case .protobuf(let file):
            var reader = KafkaProtoReader(data: payload)
            let path = try reader.messageIndexes()
            guard let message = file.message(at: path) else { throw KafkaFailure(message: "Schema \(id) has no message at \(path).") }
            return KafkaDecoded(schemaID: id, kind: "PROTOBUF", value: try reader.read(message, in: file))
        }
    }

    private func schema(_ id: Int32) async throws -> KafkaSchema {
        if let task = schemas[id] { return try await task.value }
        let task = Task { try await fetch(id) }
        schemas[id] = task
        do {
            return try await task.value
        } catch {
            schemas[id] = nil
            throw error
        }
    }

    private func fetch(_ id: Int32) async throws -> KafkaSchema {
        var request = URLRequest(url: settings.url.appending(path: "schemas/ids/\(id)"))
        request.setValue("application/vnd.schemaregistry.v1+json", forHTTPHeaderField: "Accept")
        if !settings.user.isEmpty {
            request.setValue("Basic " + Data("\(settings.user):\(settings.password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200, let text = answer?["schema"] as? String else {
            let reason = (answer?["message"] as? String) ?? "HTTP \(status)"
            throw KafkaFailure(message: "The schema registry gave no schema \(id): \(reason).")
        }
        return try KafkaSchema.parse(text, kind: (answer?["schemaType"] as? String) ?? "AVRO")
    }
}

enum KafkaSchema: Sendable {
    case avro(KafkaAvroType, [String: KafkaAvroType])
    case json
    case protobuf(KafkaProtoFile)

    static func parse(_ text: String, kind: String) throws -> KafkaSchema {
        switch kind.uppercased() {
        case "JSON": return .json
        case "PROTOBUF": return .protobuf(try KafkaProtoFile.parse(text))
        default:
            guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) else {
                throw KafkaFailure(message: "The Avro schema isn't JSON.")
            }
            var names: [String: KafkaAvroType] = [:]
            let type = try KafkaAvroType.parse(json, namespace: nil, names: &names)
            return .avro(type, names)
        }
    }
}

// MARK: - JSON with its order kept

/// A JSON value whose objects keep their keys in order, as a record's fields go.
public indirect enum KafkaJSON: Hashable, Sendable {
    case null
    case bool(Bool)
    /// A number as it is written.
    case number(String)
    case string(String)
    case array([KafkaJSON])
    case object([(String, KafkaJSON)])

    public static func == (lhs: KafkaJSON, rhs: KafkaJSON) -> Bool { lhs.text() == rhs.text() }
    public func hash(into hasher: inout Hasher) { hasher.combine(text()) }

    /// Laid out with two-space indents, or on one line.
    public func text(pretty: Bool = false, indent: String = "") -> String {
        let inner = indent + "  "
        switch self {
        case .null: return "null"
        case .bool(let value): return value ? "true" : "false"
        case .number(let value): return value
        case .string(let value): return Self.quoted(value)
        case .array(let items):
            if items.isEmpty { return "[]" }
            if !pretty { return "[" + items.map { $0.text() }.joined(separator: ",") + "]" }
            return "[\n" + items.map { inner + $0.text(pretty: true, indent: inner) }.joined(separator: ",\n") + "\n" + indent + "]"
        case .object(let fields):
            if fields.isEmpty { return "{}" }
            if !pretty { return "{" + fields.map { Self.quoted($0.0) + ":" + $0.1.text() }.joined(separator: ",") + "}" }
            return "{\n" + fields.map { inner + Self.quoted($0.0) + ": " + $0.1.text(pretty: true, indent: inner) }.joined(separator: ",\n") + "\n" + indent + "}"
        }
    }

    /// For JSONSerialization: objects become dictionaries.
    public var object: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .number(let value): return Decimal(string: value).map { NSDecimalNumber(decimal: $0) } ?? value
        case .string(let value): return value
        case .array(let items): return items.map(\.object)
        case .object(let fields): return Dictionary(fields.map { ($0.0, $0.1.object) }) { first, _ in first }
        }
    }

    static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// JSON text read with its keys in order.
    static func parse(_ data: Data) -> KafkaJSON? {
        var parser = Parser(bytes: Array(data))
        guard let value = parser.value() else { return nil }
        parser.space()
        return parser.index == parser.bytes.count ? value : nil
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        mutating func space() { while index < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[index]) { index += 1 } }

        mutating func value() -> KafkaJSON? {
            space()
            guard index < bytes.count else { return nil }
            switch bytes[index] {
            case UInt8(ascii: "{"):
                index += 1
                var fields: [(String, KafkaJSON)] = []
                space()
                if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return .object(fields) }
                while true {
                    space()
                    guard case .string(let key)? = string() else { return nil }
                    space()
                    guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { return nil }
                    index += 1
                    guard let item = value() else { return nil }
                    fields.append((key, item))
                    space()
                    guard index < bytes.count else { return nil }
                    if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                    if bytes[index] == UInt8(ascii: "}") { index += 1; return .object(fields) }
                    return nil
                }
            case UInt8(ascii: "["):
                index += 1
                var items: [KafkaJSON] = []
                space()
                if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                while true {
                    guard let item = value() else { return nil }
                    items.append(item)
                    space()
                    guard index < bytes.count else { return nil }
                    if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                    if bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                    return nil
                }
            case UInt8(ascii: "\""):
                return string()
            default:
                for (word, result) in [("true", KafkaJSON.bool(true)), ("false", .bool(false)), ("null", .null)] where bytes[index...].starts(with: Array(word.utf8)) {
                    index += word.utf8.count
                    return result
                }
                let start = index
                while index < bytes.count, "+-0123456789.eE".utf8.contains(bytes[index]) { index += 1 }
                guard index > start else { return nil }
                return .number(String(decoding: bytes[start..<index], as: UTF8.self))
            }
        }

        mutating func string() -> KafkaJSON? {
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { return nil }
            let start = index
            index += 1
            while index < bytes.count, bytes[index] != UInt8(ascii: "\"") { index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1 }
            guard index < bytes.count else { return nil }
            index += 1
            guard let text = try? JSONSerialization.jsonObject(with: Data(bytes[start..<index]), options: .fragmentsAllowed) as? String else { return nil }
            return .string(text)
        }
    }
}

// MARK: - Avro

indirect enum KafkaAvroType: Sendable {
    case null, boolean, int, long, float, double, bytes, string
    case record(name: String, fields: [(String, KafkaAvroType)])
    case enumeration(symbols: [String])
    case array(KafkaAvroType)
    case map(KafkaAvroType)
    case union([KafkaAvroType])
    case fixed(size: Int)
    /// A named type defined elsewhere in the schema.
    case named(String)
    /// decimal, date, time-millis, time-micros, timestamp-millis, timestamp-micros, local-timestamp-…; others read as their base.
    case logical(String, KafkaAvroType, scale: Int)

    static func parse(_ json: Any, namespace: String?, names: inout [String: KafkaAvroType]) throws -> KafkaAvroType {
        if let name = json as? String {
            switch name {
            case "null": return .null
            case "boolean": return .boolean
            case "int": return .int
            case "long": return .long
            case "float": return .float
            case "double": return .double
            case "bytes": return .bytes
            case "string": return .string
            default: return .named(name.contains(".") || namespace == nil ? name : "\(namespace!).\(name)")
            }
        }
        if let branches = json as? [Any] { return .union(try branches.map { try parse($0, namespace: namespace, names: &names) }) }
        guard let object = json as? [String: Any], let type = object["type"] else { throw KafkaFailure(message: "An Avro schema isn't understood.") }
        let name = object["name"] as? String
        let space = (object["namespace"] as? String) ?? (name?.contains(".") == true ? name.map { String($0[..<$0.lastIndex(of: ".")!]) } : nil) ?? namespace
        let fullName = name.map { $0.contains(".") || space == nil ? $0 : "\(space!).\($0)" }
        func register(_ result: KafkaAvroType) -> KafkaAvroType {
            if let fullName {
                names[fullName] = result
                names[String(fullName.split(separator: ".").last ?? Substring(fullName))] = result
            }
            return result
        }
        let base: KafkaAvroType
        switch type as? String {
        case "record", "error":
            // Registered before its fields, which may refer back to it.
            _ = register(.record(name: fullName ?? "", fields: []))
            let fields = try ((object["fields"] as? [[String: Any]]) ?? []).map { field in
                ((field["name"] as? String) ?? "", try parse(field["type"] ?? "null", namespace: space, names: &names))
            }
            base = register(.record(name: fullName ?? "", fields: fields))
        case "enum": base = register(.enumeration(symbols: (object["symbols"] as? [String]) ?? []))
        case "array": base = .array(try parse(object["items"] ?? "null", namespace: space, names: &names))
        case "map": base = .map(try parse(object["values"] ?? "null", namespace: space, names: &names))
        case "fixed": base = register(.fixed(size: (object["size"] as? Int) ?? 0))
        default: base = try parse(type, namespace: space, names: &names)
        }
        if let logical = object["logicalType"] as? String {
            return .logical(logical, base, scale: (object["scale"] as? Int) ?? 0)
        }
        return base
    }
}

struct KafkaAvroReader {
    let data: Data
    let names: [String: KafkaAvroType]
    var index: Int

    init(data: Data, names: [String: KafkaAvroType]) {
        self.data = data
        self.names = names
        index = data.startIndex
    }

    func short() -> KafkaFailure { KafkaFailure(message: "The Avro message ends early.") }

    mutating func long() throws -> Int64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard index < data.endIndex, shift < 64 else { throw short() }
            let byte = data[index]
            index += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { break }
            shift += 7
        }
        return Int64(bitPattern: result >> 1) ^ -Int64(bitPattern: result & 1)
    }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, index + count <= data.endIndex else { throw short() }
        defer { index += count }
        return Data(data[index..<index + count])
    }

    mutating func read(_ type: KafkaAvroType) throws -> KafkaJSON {
        switch type {
        case .null: return .null
        case .boolean: return .bool(try take(1).first == 1)
        case .int, .long: return .number(String(try long()))
        case .float:
            let bits = try take(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return .number(Self.number(Double(Float(bitPattern: bits))))
        case .double:
            let bits = try take(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return .number(Self.number(Double(bitPattern: bits)))
        case .bytes: return .string(try take(Int(long())).base64EncodedString())
        case .string: return .string(String(decoding: try take(Int(long())), as: UTF8.self))
        case .record(_, let fields): return .object(try fields.map { ($0.0, try read($0.1)) })
        case .enumeration(let symbols):
            let position = Int(try long())
            return .string(symbols.indices.contains(position) ? symbols[position] : "#\(position)")
        case .array(let items):
            var values: [KafkaJSON] = []
            while case let count = try block(), count > 0 {
                for _ in 0..<count { values.append(try read(items)) }
            }
            return .array(values)
        case .map(let items):
            var fields: [(String, KafkaJSON)] = []
            while case let count = try block(), count > 0 {
                for _ in 0..<count {
                    let key = String(decoding: try take(Int(long())), as: UTF8.self)
                    fields.append((key, try read(items)))
                }
            }
            return .object(fields)
        case .union(let branches):
            let branch = Int(try long())
            guard branches.indices.contains(branch) else { throw KafkaFailure(message: "An Avro union has no branch \(branch).") }
            return try read(branches[branch])
        case .fixed(let size): return .string(try take(size).base64EncodedString())
        case .named(let name):
            guard let found = names[name] ?? names[String(name.split(separator: ".").last ?? "")] else {
                throw KafkaFailure(message: "The Avro schema doesn't define \(name).")
            }
            return try read(found)
        case .logical(let kind, let base, let scale):
            return try logical(kind, base, scale: scale)
        }
    }

    /// Arrays and maps come in blocks: a count (negative: followed by the block's size), the items, and 0 at the end.
    mutating func block() throws -> Int64 {
        let count = try long()
        guard count < 0 else { return count }
        _ = try long()
        return -count
    }

    mutating func logical(_ kind: String, _ base: KafkaAvroType, scale: Int) throws -> KafkaJSON {
        var underlying = base
        if case .named(let name) = base, let found = names[name] { underlying = found }
        switch (kind, underlying) {
        case ("decimal", .bytes), ("decimal", .fixed):
            let raw: Data
            if case .fixed(let size) = underlying { raw = try take(size) } else { raw = try take(Int(long())) }
            return .string(Self.decimal(raw, scale: scale))
        case ("date", .int):
            return .string(Self.format(Date(timeIntervalSince1970: Double(try long()) * 86_400), withTime: false))
        case ("timestamp-millis", .long), ("local-timestamp-millis", .long):
            return .string(Self.format(Date(timeIntervalSince1970: Double(try long()) / 1000), withTime: true))
        case ("timestamp-micros", .long), ("local-timestamp-micros", .long):
            return .string(Self.format(Date(timeIntervalSince1970: Double(try long()) / 1_000_000), withTime: true))
        default:
            return try read(base)
        }
    }

    static func number(_ value: Double) -> String {
        guard value.isFinite else { return "\"\(value)\"" }
        return value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }

    static func format(_ date: Date, withTime: Bool) -> String {
        withTime ? date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)) : date.formatted(Date.ISO8601FormatStyle().year().month().day())
    }

    /// A big-endian two's-complement integer with `scale` digits after the point.
    static func decimal(_ bytes: Data, scale: Int) -> String {
        guard !bytes.isEmpty else { return "0" }
        let negative = bytes.first! & 0x80 != 0
        var magnitude = negative ? Array(bytes.map { ~$0 }) : Array(bytes)
        if negative {
            // Two's complement: invert and add one.
            var index = magnitude.count - 1
            while index >= 0 { magnitude[index] &+= 1; if magnitude[index] != 0 { break }; index -= 1 }
        }
        // Base-256 to base-10 by repeated division.
        var digits: [UInt8] = []
        var number = magnitude.drop { $0 == 0 }.map { Int($0) }
        while !number.isEmpty {
            var remainder = 0
            var next: [Int] = []
            for byte in number {
                let value = remainder * 256 + byte
                if !next.isEmpty || value / 10 > 0 { next.append(value / 10) }
                remainder = value % 10
            }
            digits.append(UInt8(remainder))
            number = next
        }
        var text = digits.isEmpty ? "0" : String(digits.reversed().map { Character(String($0)) })
        if scale > 0 {
            if text.count <= scale { text = String(repeating: "0", count: scale - text.count + 1) + text }
            text.insert(".", at: text.index(text.endIndex, offsetBy: -scale))
        }
        return (negative ? "-" : "") + text
    }
}

// MARK: - Protobuf

/// A .proto file as far as reading messages takes: messages with their fields, nested ones and enums.
struct KafkaProtoFile: Sendable {
    struct Field: Sendable {
        let name: String
        let number: Int
        let type: String
        let repeated: Bool
        /// map<K, V>: the key's and value's types.
        let map: (key: String, value: String)?
    }

    final class Message: Sendable {
        let name: String
        let fullName: String
        let fields: [Field]
        let nested: [Message]

        init(name: String, fullName: String, fields: [Field], nested: [Message]) {
            self.name = name
            self.fullName = fullName
            self.fields = fields
            self.nested = nested
        }
    }

    let package: String
    let messages: [Message]
    let enums: [String: [Int: String]]
    let all: [String: Message]

    /// The message at Confluent's message indexes: the top-level one, then nested ones within it.
    func message(at path: [Int]) -> Message? {
        guard let first = path.first, messages.indices.contains(first) else { return nil }
        var message = messages[first]
        for index in path.dropFirst() {
            guard message.nested.indices.contains(index) else { return nil }
            message = message.nested[index]
        }
        return message
    }

    /// A type named in `scope`: searched from the innermost scope out, as protoc does.
    func resolve(_ type: String, from scope: String) -> String {
        let name = type.hasPrefix(".") ? String(type.dropFirst()) : type
        var parts = scope.split(separator: ".").map(String.init)
        while true {
            let candidate = (parts + [name]).joined(separator: ".")
            if all[candidate] != nil || enums[candidate] != nil { return candidate }
            if parts.isEmpty { return name }
            parts.removeLast()
        }
    }

    static func parse(_ text: String) throws -> KafkaProtoFile {
        var tokens = Tokens(text)
        var package = ""
        var messages: [Message] = []
        var enums: [String: [Int: String]] = [:]
        var all: [String: Message] = [:]
        while let token = tokens.next() {
            switch token {
            case "package":
                package = tokens.next() ?? ""
                tokens.skip(past: ";")
            case "message":
                let name = tokens.next() ?? ""
                messages.append(try message(name, scope: package, tokens: &tokens, enums: &enums, all: &all))
            case "enum":
                let name = tokens.next() ?? ""
                enums[package.isEmpty ? name : "\(package).\(name)"] = enumeration(&tokens)
            case "service", "extend":
                tokens.skipBlock()
            default:
                tokens.skip(past: ";")
            }
        }
        return KafkaProtoFile(package: package, messages: messages, enums: enums, all: all)
    }

    static func message(_ name: String, scope: String, tokens: inout Tokens, enums: inout [String: [Int: String]], all: inout [String: Message]) throws -> Message {
        let fullName = scope.isEmpty ? name : "\(scope).\(name)"
        guard tokens.next() == "{" else { throw KafkaFailure(message: "The Protobuf schema isn't understood near \(name).") }
        var fields: [Field] = []
        var nested: [Message] = []
        func field(_ first: String, tokens: inout Tokens) {
            var repeated = false
            var type = first
            if ["optional", "required", "repeated"].contains(type) {
                repeated = type == "repeated"
                type = tokens.next() ?? ""
            }
            var map: (String, String)?
            if type == "map" {
                _ = tokens.next() // <
                let key = tokens.next() ?? ""
                _ = tokens.next() // ,
                let value = tokens.next() ?? ""
                _ = tokens.next() // >
                map = (key, value)
                repeated = true
            }
            let name = tokens.next() ?? ""
            _ = tokens.next() // =
            let number = Int(tokens.next() ?? "") ?? 0
            tokens.skip(past: ";")
            fields.append(Field(name: name, number: number, type: type, repeated: repeated, map: map))
        }
        while let token = tokens.next(), token != "}" {
            switch token {
            case "message":
                let inner = tokens.next() ?? ""
                nested.append(try message(inner, scope: fullName, tokens: &tokens, enums: &enums, all: &all))
            case "enum":
                let inner = tokens.next() ?? ""
                enums["\(fullName).\(inner)"] = enumeration(&tokens)
            case "oneof":
                _ = tokens.next()
                _ = tokens.next() // {
                while let inner = tokens.next(), inner != "}" {
                    if inner == "option" { tokens.skip(past: ";") } else { field(inner, tokens: &tokens) }
                }
            case "option", "reserved", "extensions":
                tokens.skip(past: ";")
            case "extend":
                tokens.skipBlock()
            case ";":
                continue
            default:
                field(token, tokens: &tokens)
            }
        }
        let result = Message(name: name, fullName: fullName, fields: fields, nested: nested)
        all[fullName] = result
        return result
    }

    static func enumeration(_ tokens: inout Tokens) -> [Int: String] {
        var values: [Int: String] = [:]
        guard tokens.next() == "{" else { return values }
        while let token = tokens.next(), token != "}" {
            if token == "option" || token == "reserved" { tokens.skip(past: ";"); continue }
            if token == ";" { continue }
            _ = tokens.next() // =
            if let number = Int(tokens.next() ?? "") { values[number] = values[number] ?? token }
            tokens.skip(past: ";")
        }
        return values
    }

    /// Words, numbers, strings and single symbols, comments left out.
    struct Tokens {
        private var items: [String]
        private var position = 0

        init(_ text: String) {
            var items: [String] = []
            let scalars = Array(text.unicodeScalars)
            var index = 0
            while index < scalars.count {
                let scalar = scalars[index]
                if CharacterSet.whitespacesAndNewlines.contains(scalar) { index += 1; continue }
                if scalar == "/", index + 1 < scalars.count, scalars[index + 1] == "/" {
                    while index < scalars.count, scalars[index] != "\n" { index += 1 }
                    continue
                }
                if scalar == "/", index + 1 < scalars.count, scalars[index + 1] == "*" {
                    index += 2
                    while index + 1 < scalars.count, !(scalars[index] == "*" && scalars[index + 1] == "/") { index += 1 }
                    index += 2
                    continue
                }
                if scalar == "\"" || scalar == "'" {
                    var end = index + 1
                    while end < scalars.count, scalars[end] != scalar { end += scalars[end] == "\\" ? 2 : 1 }
                    items.append(String(String.UnicodeScalarView(scalars[index..<min(end + 1, scalars.count)])))
                    index = end + 1
                    continue
                }
                if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "." || scalar == "-" {
                    var end = index
                    while end < scalars.count, CharacterSet.alphanumerics.contains(scalars[end]) || "_.-+".unicodeScalars.contains(scalars[end]) { end += 1 }
                    items.append(String(String.UnicodeScalarView(scalars[index..<end])))
                    index = end
                    continue
                }
                items.append(String(scalar))
                index += 1
            }
            self.items = items
        }

        mutating func next() -> String? {
            guard position < items.count else { return nil }
            defer { position += 1 }
            return items[position]
        }

        mutating func skip(past symbol: String) {
            var depth = 0
            while let token = next() {
                if token == "{" || token == "[" { depth += 1 }
                if token == "}" || token == "]" { depth -= 1 }
                if token == symbol, depth <= 0 { return }
            }
        }

        mutating func skipBlock() {
            while let token = next(), token != "{" {}
            var depth = 1
            while depth > 0, let token = next() {
                if token == "{" { depth += 1 }
                if token == "}" { depth -= 1 }
            }
        }
    }
}

struct KafkaProtoReader {
    let data: Data
    var index: Int

    init(data: Data) {
        self.data = data
        index = data.startIndex
    }

    func short() -> KafkaFailure { KafkaFailure(message: "The Protobuf message ends early.") }

    mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard index < data.endIndex, shift < 64 else { throw short() }
            let byte = data[index]
            index += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
    }

    mutating func zigzag() throws -> Int64 {
        let raw = try varint()
        return Int64(bitPattern: raw >> 1) ^ -Int64(bitPattern: raw & 1)
    }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, index + count <= data.endIndex else { throw short() }
        defer { index += count }
        return Data(data[index..<index + count])
    }

    /// Confluent's message indexes before the payload: a count, then that many indexes; none means the first message.
    mutating func messageIndexes() throws -> [Int] {
        let count = try zigzag()
        guard count > 0 else { return [0] }
        return try (0..<count).map { _ in Int(try zigzag()) }
    }

    mutating func read(_ message: KafkaProtoFile.Message, in file: KafkaProtoFile) throws -> KafkaJSON {
        var values: [(key: String, value: KafkaJSON, repeated: Bool)] = []
        func add(_ name: String, _ value: KafkaJSON, repeated: Bool) {
            if let at = values.firstIndex(where: { $0.key == name }), repeated, case .array(let items) = values[at].value {
                values[at].value = .array(items + (value.flatten ?? [value]))
            } else if let at = values.firstIndex(where: { $0.key == name }) {
                values[at].value = value
            } else {
                values.append((name, repeated ? .array(value.flatten ?? [value]) : value, repeated))
            }
        }
        while index < data.endIndex {
            let tag = try varint()
            let number = Int(tag >> 3)
            let wire = Int(tag & 7)
            guard let field = message.fields.first(where: { $0.number == number }) else {
                add(String(number), try raw(wire), repeated: false)
                continue
            }
            if let map = field.map {
                guard wire == 2 else { throw KafkaFailure(message: "A map entry of \(field.name) isn't length-delimited.") }
                var entry = KafkaProtoReader(data: try take(Int(varint())))
                var key = KafkaJSON.null, value = KafkaJSON.null
                while entry.index < entry.data.endIndex {
                    let inner = try entry.varint()
                    let item = try entry.value(Int(inner & 7), type: inner >> 3 == 1 ? map.key : map.value, scope: message.fullName, file: file)
                    if inner >> 3 == 1 { key = item } else { value = item }
                }
                let name: String = switch key { case .string(let text): text; case .number(let text): text; case .bool(let flag): flag ? "true" : "false"; default: "" }
                if let at = values.firstIndex(where: { $0.key == field.name }), case .object(var fields) = values[at].value {
                    fields.append((name, value))
                    values[at].value = .object(fields)
                } else {
                    values.append((field.name, .object([(name, value)]), false))
                }
                continue
            }
            // Packed repeated scalars: one length-delimited run of values.
            if wire == 2, field.repeated, Self.packable(field.type, resolved: file.resolve(field.type, from: message.fullName), file: file) {
                var run = KafkaProtoReader(data: try take(Int(varint())))
                var items: [KafkaJSON] = []
                let inner = Self.wireType(of: field.type)
                while run.index < run.data.endIndex { items.append(try run.value(inner, type: field.type, scope: message.fullName, file: file)) }
                add(field.name, .array(items), repeated: true)
                continue
            }
            add(field.name, try value(wire, type: field.type, scope: message.fullName, file: file), repeated: field.repeated)
        }
        return .object(values.map { ($0.key, $0.value) })
    }

    static func wireType(of type: String) -> Int {
        switch type {
        case "fixed64", "sfixed64", "double": 1
        case "fixed32", "sfixed32", "float": 5
        default: 0
        }
    }

    static func packable(_ type: String, resolved: String, file: KafkaProtoFile) -> Bool {
        ["int32", "int64", "uint32", "uint64", "sint32", "sint64", "bool", "fixed32", "fixed64", "sfixed32", "sfixed64", "float", "double"].contains(type)
            || file.enums[resolved] != nil
    }

    mutating func value(_ wire: Int, type: String, scope: String, file: KafkaProtoFile) throws -> KafkaJSON {
        switch (wire, type) {
        case (0, "int32"): return .number(String(Int32(truncatingIfNeeded: Int64(bitPattern: try varint()))))
        case (0, "int64"): return .number(String(Int64(bitPattern: try varint())))
        case (0, "uint32"), (0, "uint64"): return .number(String(try varint()))
        case (0, "sint32"), (0, "sint64"): return .number(String(try zigzag()))
        case (0, "bool"): return .bool(try varint() != 0)
        case (5, "float"):
            return .number(KafkaAvroReader.number(Double(Float(bitPattern: try take(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }))))
        case (1, "double"):
            return .number(KafkaAvroReader.number(Double(bitPattern: try take(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) })))
        case (5, "fixed32"): return .number(String(try take(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }))
        case (5, "sfixed32"): return .number(String(Int32(bitPattern: try take(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) })))
        case (1, "fixed64"): return .number(String(try take(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }))
        case (1, "sfixed64"): return .number(String(Int64(bitPattern: try take(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) })))
        case (2, "string"): return .string(String(decoding: try take(Int(varint())), as: UTF8.self))
        case (2, "bytes"): return .string(try take(Int(varint())).base64EncodedString())
        default:
            let resolved = file.resolve(type, from: scope)
            if wire == 0, let names = file.enums[resolved] {
                let number = Int(Int64(bitPattern: try varint()))
                return .string(names[number] ?? String(number))
            }
            if wire == 2, let message = file.all[resolved] {
                var inner = KafkaProtoReader(data: try take(Int(varint())))
                return try inner.read(message, in: file)
            }
            return try raw(wire)
        }
    }

    /// A field the schema doesn't know (or of a type defined in another file): as the wire has it.
    mutating func raw(_ wire: Int) throws -> KafkaJSON {
        switch wire {
        case 0: return .number(String(try varint()))
        case 1: return .number(String(try take(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }))
        case 5: return .number(String(try take(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }))
        case 2:
            let bytes = try take(Int(varint()))
            if !bytes.contains(0), let text = String(data: bytes, encoding: .utf8), !text.isEmpty { return .string(text) }
            return .string(bytes.base64EncodedString())
        default: throw KafkaFailure(message: "The Protobuf message has wire type \(wire), which isn't read.")
        }
    }
}

private extension KafkaJSON {
    var flatten: [KafkaJSON]? {
        if case .array(let items) = self { return items }
        return nil
    }
}
