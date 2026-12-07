import Foundation

/// A BSON value as MongoDB sends and takes it, every type kept.
public indirect enum BSON: Sendable, Equatable {
    case double(Double)
    case string(String)
    case document(Document)
    case array([BSON])
    case binary(subtype: UInt8, data: Data)
    case undefined
    case objectId(Data)
    case bool(Bool)
    /// Milliseconds since 1970, UTC.
    case date(Int64)
    case null
    case regex(pattern: String, options: String)
    case dbPointer(namespace: String, id: Data)
    case javascript(String)
    case symbol(String)
    case javascriptWithScope(code: String, scope: Document)
    case int32(Int32)
    case timestamp(t: UInt32, i: UInt32)
    case int64(Int64)
    /// IEEE 754-2008 decimal128, its 16 bytes little-endian.
    case decimal128(Data)
    case minKey
    case maxKey

    /// A document: fields in the order they were written.
    public struct Document: Sendable, Equatable, ExpressibleByDictionaryLiteral {
        public var fields: [(key: String, value: BSON)]

        public init(_ fields: [(key: String, value: BSON)] = []) {
            self.fields = fields
        }

        public init(dictionaryLiteral elements: (String, BSON)...) {
            fields = elements.map { (key: $0.0, value: $0.1) }
        }

        public subscript(key: String) -> BSON? {
            get { fields.first { $0.key == key }?.value }
            set {
                if let index = fields.firstIndex(where: { $0.key == key }) {
                    if let newValue { fields[index].value = newValue } else { fields.remove(at: index) }
                } else if let newValue {
                    fields.append((key, newValue))
                }
            }
        }

        public var keys: [String] { fields.map(\.key) }
        public var isEmpty: Bool { fields.isEmpty }

        public static func == (lhs: Document, rhs: Document) -> Bool {
            lhs.fields.count == rhs.fields.count && zip(lhs.fields, rhs.fields).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        }
    }

    // MARK: - Reading values

    public var document: Document? { if case .document(let document) = self { document } else { nil } }
    public var array: [BSON]? { if case .array(let items) = self { items } else { nil } }
    public var stringValue: String? { if case .string(let text) = self { text } else { nil } }

    /// A number of any kind, as a Double.
    public var number: Double? {
        switch self {
        case .double(let value): value
        case .int32(let value): Double(value)
        case .int64(let value): Double(value)
        case .decimal128: Double(Decimal128.string(self) ?? "")
        default: nil
        }
    }

    public var int: Int? { number.flatMap { $0.isFinite ? Int(exactly: $0.rounded(.towardZero)) : nil } }

    public var boolValue: Bool? {
        switch self {
        case .bool(let value): value
        case .int32, .int64, .double: number.map { $0 != 0 }
        default: nil
        }
    }

    /// The type's name as MongoDB's `$type` gives it.
    public var typeName: String {
        switch self {
        case .double: "double"
        case .string: "string"
        case .document: "object"
        case .array: "array"
        case .binary: "binData"
        case .undefined: "undefined"
        case .objectId: "objectId"
        case .bool: "bool"
        case .date: "date"
        case .null: "null"
        case .regex: "regex"
        case .dbPointer: "dbPointer"
        case .javascript: "javascript"
        case .symbol: "symbol"
        case .javascriptWithScope: "javascriptWithScope"
        case .int32: "int"
        case .timestamp: "timestamp"
        case .int64: "long"
        case .decimal128: "decimal"
        case .minKey: "minKey"
        case .maxKey: "maxKey"
        }
    }

    static func newObjectId() -> Data {
        var bytes = Data(count: 12)
        let seconds = UInt32(Date.now.timeIntervalSince1970)
        bytes[0] = UInt8(seconds >> 24)
        bytes[1] = UInt8(seconds >> 16 & 0xFF)
        bytes[2] = UInt8(seconds >> 8 & 0xFF)
        bytes[3] = UInt8(seconds & 0xFF)
        for index in 4..<12 { bytes[index] = UInt8.random(in: 0...255) }
        return bytes
    }
}

// MARK: - Binary encoding

extension BSON.Document {
    public func encoded() -> Data {
        var body = Data()
        for (key, value) in fields {
            body.append(value.tag)
            body.append(BSON.cstring(key))
            value.appendPayload(to: &body)
        }
        var data = Data()
        BSON.append(Int32(body.count + 5), to: &data)
        data.append(body)
        data.append(0)
        return data
    }

    public static func decode(_ data: Data) throws -> BSON.Document {
        var reader = BSONReader(data)
        return try reader.document()
    }
}

extension BSON {
    var tag: UInt8 {
        switch self {
        case .double: 0x01
        case .string: 0x02
        case .document: 0x03
        case .array: 0x04
        case .binary: 0x05
        case .undefined: 0x06
        case .objectId: 0x07
        case .bool: 0x08
        case .date: 0x09
        case .null: 0x0A
        case .regex: 0x0B
        case .dbPointer: 0x0C
        case .javascript: 0x0D
        case .symbol: 0x0E
        case .javascriptWithScope: 0x0F
        case .int32: 0x10
        case .timestamp: 0x11
        case .int64: 0x12
        case .decimal128: 0x13
        case .minKey: 0xFF
        case .maxKey: 0x7F
        }
    }

    static func cstring(_ text: String) -> Data {
        Data(text.utf8.filter { $0 != 0 }) + [0]
    }

    static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    static func appendString(_ text: String, to data: inout Data) {
        let bytes = Data(text.utf8)
        append(Int32(bytes.count + 1), to: &data)
        data.append(bytes)
        data.append(0)
    }

    func appendPayload(to data: inout Data) {
        switch self {
        case .double(let value): Self.append(value.bitPattern, to: &data)
        case .string(let text), .javascript(let text), .symbol(let text): Self.appendString(text, to: &data)
        case .document(let document): data.append(document.encoded())
        case .array(let items):
            data.append(BSON.Document(items.enumerated().map { (String($0.offset), $0.element) }).encoded())
        case .binary(let subtype, let bytes):
            Self.append(Int32(bytes.count), to: &data)
            data.append(subtype)
            data.append(bytes)
        case .undefined, .null, .minKey, .maxKey: break
        case .objectId(let bytes): data.append(bytes.prefix(12) + Data(count: max(0, 12 - bytes.count)))
        case .bool(let value): data.append(value ? 1 : 0)
        case .date(let value): Self.append(value, to: &data)
        case .regex(let pattern, let options):
            data.append(Self.cstring(pattern))
            data.append(Self.cstring(String(options.sorted())))
        case .dbPointer(let namespace, let id):
            Self.appendString(namespace, to: &data)
            data.append(id.prefix(12))
        case .javascriptWithScope(let code, let scope):
            var inner = Data()
            Self.appendString(code, to: &inner)
            inner.append(scope.encoded())
            Self.append(Int32(inner.count + 4), to: &data)
            data.append(inner)
        case .int32(let value): Self.append(value, to: &data)
        case .timestamp(let t, let i):
            Self.append(i, to: &data)
            Self.append(t, to: &data)
        case .int64(let value): Self.append(value, to: &data)
        case .decimal128(let bytes): data.append(bytes.prefix(16))
        }
    }
}

struct BSONReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    var isAtEnd: Bool { offset >= data.endIndex }

    private mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.endIndex else { throw BSONError("A BSON document ended early.") }
        defer { offset += count }
        return data[offset..<offset + count]
    }

    mutating func little<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let bytes = try take(MemoryLayout<T>.size)
        return bytes.reversed().reduce(T.zero) { $0 << 8 | T($1) }
    }

    mutating func cstring() throws -> String {
        guard let end = data[offset...].firstIndex(of: 0) else { throw BSONError("A BSON name has no end.") }
        defer { offset = end + 1 }
        return String(decoding: data[offset..<end], as: UTF8.self)
    }

    mutating func string() throws -> String {
        let length = Int(try little(Int32.self))
        guard length >= 1 else { throw BSONError("A BSON string has a wrong length.") }
        return String(decoding: try take(length).dropLast(), as: UTF8.self)
    }

    mutating func document() throws -> BSON.Document {
        let start = offset
        let length = Int(try little(Int32.self))
        guard length >= 5, start + length <= data.endIndex else { throw BSONError("A BSON document has a wrong length.") }
        var fields: [(key: String, value: BSON)] = []
        while offset < start + length - 1 {
            let tag = try take(1).first!
            let key = try cstring()
            fields.append((key, try value(tag)))
        }
        offset = start + length
        return BSON.Document(fields)
    }

    mutating func value(_ tag: UInt8) throws -> BSON {
        switch tag {
        case 0x01: return .double(Double(bitPattern: try little(UInt64.self)))
        case 0x02: return .string(try string())
        case 0x03: return .document(try document())
        case 0x04: return .array(try document().fields.map(\.value))
        case 0x05:
            let length = Int(try little(Int32.self))
            let subtype = try take(1).first!
            var bytes = Data(try take(length))
            // The old binary subtype carries its own length first.
            if subtype == 0x02, bytes.count >= 4 { bytes = bytes.dropFirst(4) }
            return .binary(subtype: subtype, data: bytes)
        case 0x06: return .undefined
        case 0x07: return .objectId(Data(try take(12)))
        case 0x08: return .bool(try take(1).first! != 0)
        case 0x09: return .date(try little(Int64.self))
        case 0x0A: return .null
        case 0x0B: return .regex(pattern: try cstring(), options: try cstring())
        case 0x0C: return .dbPointer(namespace: try string(), id: Data(try take(12)))
        case 0x0D: return .javascript(try string())
        case 0x0E: return .symbol(try string())
        case 0x0F:
            _ = try little(Int32.self)
            return .javascriptWithScope(code: try string(), scope: try document())
        case 0x10: return .int32(try little(Int32.self))
        case 0x11:
            let i = try little(UInt32.self)
            return .timestamp(t: try little(UInt32.self), i: i)
        case 0x12: return .int64(try little(Int64.self))
        case 0x13: return .decimal128(Data(try take(16)))
        case 0xFF: return .minKey
        case 0x7F: return .maxKey
        default: throw BSONError("BSON type \(tag) isn't known.")
        }
    }
}

public struct BSONError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// MARK: - Decimal128

enum Decimal128 {
    static func string(_ value: BSON) -> String? {
        guard case .decimal128(let bytes) = value, bytes.count == 16 else { return nil }
        let start = bytes.startIndex
        let low = (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[start + $1]) << (8 * $1) }
        let high = (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[start + 8 + $1]) << (8 * $1) }
        let negative = high >> 63 == 1
        let combination = (high >> 58) & 0x1F
        if combination == 0x1E { return negative ? "-Infinity" : "Infinity" }
        if combination == 0x1F { return "NaN" }
        var exponent: Int
        var coefficient: UInt128
        if combination >> 3 == 3 {
            exponent = Int((high >> 47) & 0x3FFF) - 6176
            coefficient = 0
        } else {
            exponent = Int((high >> 49) & 0x3FFF) - 6176
            coefficient = UInt128(high & 0x1_FFFF_FFFF_FFFF) << 64 | UInt128(low)
            if coefficient > UInt128("9999999999999999999999999999999999")! { coefficient = 0 }
        }
        let digits = String(coefficient)
        let adjusted = exponent + digits.count - 1
        var text: String
        if exponent <= 0, adjusted >= -6 {
            if exponent == 0 {
                text = digits
            } else {
                let scale = -exponent
                let padded = String(repeating: "0", count: max(0, scale - digits.count + 1)) + digits
                text = String(padded.dropLast(scale)) + "." + String(padded.suffix(scale))
            }
        } else {
            text = String(digits.prefix(1))
            if digits.count > 1 { text += "." + digits.dropFirst() }
            text += "E" + (adjusted >= 0 ? "+" : "") + String(adjusted)
        }
        return (negative ? "-" : "") + text
    }

    static func parse(_ text: String) -> BSON? {
        var source = text.trimmingCharacters(in: .whitespaces)
        var negative = false
        if source.hasPrefix("-") || source.hasPrefix("+") {
            negative = source.hasPrefix("-")
            source.removeFirst()
        }
        func encode(high: UInt64, low: UInt64) -> BSON {
            var data = Data()
            BSON.append(low, to: &data)
            BSON.append(high | (negative ? 1 << 63 : 0), to: &data)
            return .decimal128(data)
        }
        switch source.lowercased() {
        case "infinity", "inf": return encode(high: 0x7800_0000_0000_0000, low: 0)
        case "nan": return .decimal128(Data(repeating: 0, count: 15) + [0x7C])
        default: break
        }
        var mantissa = source
        var exponent = 0
        if let e = source.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            guard let value = Int(source[source.index(after: e)...]) else { return nil }
            exponent = value
            mantissa = String(source[..<e])
        }
        if let dot = mantissa.firstIndex(of: ".") {
            exponent -= mantissa.distance(from: dot, to: mantissa.endIndex) - 1
            mantissa.remove(at: dot)
        }
        guard !mantissa.isEmpty, mantissa.allSatisfy(\.isASCII), mantissa.allSatisfy(\.isNumber) else { return nil }
        var digits = String(mantissa.drop { $0 == "0" })
        if digits.isEmpty { digits = "0" }
        // Trailing zeros go into the exponent while there are too many digits.
        while digits.count > 34, digits.hasSuffix("0") {
            digits.removeLast()
            exponent += 1
        }
        guard digits.count <= 34, let coefficient = UInt128(digits) else { return nil }
        guard (-6176...6111).contains(exponent) else { return nil }
        let biased = UInt64(exponent + 6176)
        return encode(high: biased << 49 | UInt64(coefficient >> 64), low: UInt64(truncatingIfNeeded: coefficient))
    }
}
