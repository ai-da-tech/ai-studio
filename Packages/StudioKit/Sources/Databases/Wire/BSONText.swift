import Foundation

// BSON as text: canonical Extended JSON, which keeps every type, and mongosh's way of writing a value, ported from
// the mongo-compass extension's shellFormat.ts so that its parser reads it back to the same types.

extension BSON {
    // MARK: Canonical Extended JSON

    public var canonicalEJSON: String {
        switch self {
        case .double(let value): return #"{"$numberDouble":"\#(Self.ejsonDouble(value))"}"#
        case .string(let text): return Self.quote(text)
        case .document(let document): return document.canonicalEJSON
        case .array(let items): return "[" + items.map(\.canonicalEJSON).joined(separator: ",") + "]"
        case .binary(let subtype, let data):
            return #"{"$binary":{"base64":"\#(data.base64EncodedString())","subType":"\#(String(format: "%02x", subtype))"}}"#
        case .undefined: return #"{"$undefined":true}"#
        case .objectId(let bytes): return #"{"$oid":"\#(Self.hex(bytes))"}"#
        case .bool(let value): return value ? "true" : "false"
        case .date(let ms): return #"{"$date":{"$numberLong":"\#(ms)"}}"#
        case .null: return "null"
        case .regex(let pattern, let options):
            return #"{"$regularExpression":{"pattern":\#(Self.quote(pattern)),"options":\#(Self.quote(options))}}"#
        case .dbPointer(let namespace, let id):
            return #"{"$dbPointer":{"$ref":\#(Self.quote(namespace)),"$id":{"$oid":"\#(Self.hex(id))"}}}"#
        case .javascript(let code): return #"{"$code":\#(Self.quote(code))}"#
        case .symbol(let text): return #"{"$symbol":\#(Self.quote(text))}"#
        case .javascriptWithScope(let code, let scope): return #"{"$code":\#(Self.quote(code)),"$scope":\#(scope.canonicalEJSON)}"#
        case .int32(let value): return #"{"$numberInt":"\#(value)"}"#
        case .timestamp(let t, let i): return #"{"$timestamp":{"t":\#(t),"i":\#(i)}}"#
        case .int64(let value): return #"{"$numberLong":"\#(value)"}"#
        case .decimal128: return #"{"$numberDecimal":"\#(Decimal128.string(self) ?? "NaN")"}"#
        case .minKey: return #"{"$minKey":1}"#
        case .maxKey: return #"{"$maxKey":1}"#
        }
    }

    static func ejsonDouble(_ value: Double) -> String {
        if value.isNaN { return "NaN" }
        if value.isInfinite { return value < 0 ? "-Infinity" : "Infinity" }
        if value == 0, value.sign == .minus { return "-0.0" }
        if value == value.rounded(), abs(value) < 1e21 { return JSNumber.format(value) + ".0" }
        return JSNumber.format(value)
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// As JSON.stringify writes a string.
    static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{8}": out += "\\b"
            case "\u{C}": out += "\\f"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    // MARK: mongosh syntax

    /// mongosh's way of writing the value: `ObjectId("…")`, `ISODate("…")`, `NumberLong(…)`, bare keys where they
    /// can be, short containers on one line.
    public func shell(indent: Int = 0, width: Int = 72) -> String {
        let inline = shellText(unit: nil, depth: 0)
        if inline.count + indent <= width { return inline }
        return shellText(unit: "  ", depth: indent)
    }

    func shellText(unit: String?, depth: Int) -> String {
        switch self {
        case .null: return "null"
        case .undefined: return "undefined"
        case .string(let text), .symbol(let text): return Self.quote(text)
        case .bool(let value): return value ? "true" : "false"
        case .int32(let value): return String(value)
        case .double(let value):
            if !value.isFinite { return "Double(\(value.isNaN ? "NaN" : value < 0 ? "-Infinity" : "Infinity"))" }
            // The Double type kept for integral values, which would otherwise be read back as Int32.
            return value == value.rounded() ? "Double(\(JSNumber.format(value)))" : JSNumber.format(value)
        case .int64(let value):
            return abs(value) <= 9_007_199_254_740_991 ? "NumberLong(\(value))" : "NumberLong(\"\(value)\")"
        case .decimal128: return "NumberDecimal(\"\(Decimal128.string(self) ?? "NaN")\")"
        case .objectId(let bytes): return "ObjectId(\"\(Self.hex(bytes))\")"
        case .date(let ms): return "ISODate(\"\(Self.isoDate(ms))\")"
        case .timestamp(let t, let i): return "Timestamp({ t: \(t), i: \(i) })"
        case .binary(let subtype, let data):
            if subtype == 4, data.count == 16 { return "UUID(\"\(Self.uuid(data))\")" }
            return "Binary.createFromBase64(\(Self.quote(data.base64EncodedString())), \(subtype))"
        case .regex(let pattern, let options):
            if options.allSatisfy({ "imsu".contains($0) }) { return "/\(Self.slashEscaped(pattern))/\(options)" }
            return "RegExp(\(Self.quote(pattern)), \(Self.quote(options)))"
        case .minKey: return "MinKey()"
        case .maxKey: return "MaxKey()"
        case .javascript(let code), .javascriptWithScope(let code, _): return "new Code(\(Self.quote(code)))"
        case .dbPointer(let namespace, let id):
            return BSON.document(["$ref": .string(namespace), "$id": .objectId(id)]).shellText(unit: unit, depth: depth)
        case .array(let items):
            return Self.container("[", "]", items.map { $0.shellText(unit: unit, depth: depth + 1) }, unit: unit, depth: depth)
        case .document(let document):
            let entries = document.fields.map { "\(Self.shellKey($0.key)): \($0.value.shellText(unit: unit, depth: depth + 1))" }
            return Self.container("{", "}", entries, unit: unit, depth: depth)
        }
    }

    private static func container(_ open: String, _ close: String, _ items: [String], unit: String?, depth: Int) -> String {
        if items.isEmpty { return open + close }
        let inline = open == "{" ? "{ \(items.joined(separator: ", ")) }" : "[\(items.joined(separator: ", "))]"
        guard let unit, inline.count > 60 || inline.contains("\n") else { return inline }
        let pad = String(repeating: unit, count: depth + 1)
        return open + "\n" + items.map { pad + $0 }.joined(separator: ",\n") + "\n" + String(repeating: unit, count: depth) + close
    }

    private static func shellKey(_ key: String) -> String {
        guard let first = key.unicodeScalars.first,
              first == "_" || first == "$" || (first.isASCII && CharacterSet.letters.contains(first)),
              key.unicodeScalars.allSatisfy({ $0 == "_" || $0 == "$" || ($0.isASCII && CharacterSet.alphanumerics.contains($0)) })
        else { return quote(key) }
        return key
    }

    /// A pattern as RegExp's `source` has it: slashes escaped.
    private static func slashEscaped(_ pattern: String) -> String {
        var out = ""
        var escaped = false
        var inClass = false
        for character in pattern {
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "[" {
                inClass = true
            } else if character == "]" {
                inClass = false
            } else if character == "/", !inClass {
                out += "\\"
            }
            out.append(character)
        }
        return pattern.isEmpty ? "(?:)" : out
    }

    static func isoDate(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        return Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }

    static func uuid(_ data: Data) -> String {
        let hex = Self.hex(data)
        var parts: [Substring] = []
        var index = hex.startIndex
        for length in [8, 4, 4, 4, 12] {
            let end = hex.index(index, offsetBy: length)
            parts.append(hex[index..<end])
            index = end
        }
        return parts.joined(separator: "-")
    }
}

extension BSON.Document {
    public var canonicalEJSON: String {
        "{" + fields.map { BSON.quote($0.key) + ":" + $0.value.canonicalEJSON }.joined(separator: ",") + "}"
    }

    public func shell(indent: Int = 0, width: Int = 72) -> String {
        BSON.document(self).shell(indent: indent, width: width)
    }
}

// MARK: - Extended JSON in

extension BSON {
    /// Extended JSON, canonical or relaxed, as MongoDB's tools write it; nil when the text isn't JSON.
    public static func fromEJSON(_ text: String) -> BSON? {
        JSONNode.parse(text).map(fromEJSON)
    }

    static func fromEJSON(_ node: JSONNode) -> BSON {
        switch node {
        case .null: return .null
        case .bool(let value): return .bool(value)
        case .string(let text): return .string(text)
        case .number(let raw): return number(raw)
        case .array(let items): return .array(items.map(fromEJSON))
        case .object(let fields):
            if let special = wrapper(fields) { return special }
            return .document(Document(fields.map { ($0.key, fromEJSON($0.value)) }))
        }
    }

    /// A JSON number as the shell takes it: an integer that fits 32 bits as Int32, one that fits 64 as Int64.
    static func number(_ raw: String) -> BSON {
        if !raw.contains(where: { $0 == "." || $0 == "e" || $0 == "E" }) {
            if let value = Int32(raw) { return .int32(value) }
            if let value = Int64(raw) { return .int64(value) }
        }
        return .double(Double(raw) ?? .nan)
    }

    private static func wrapper(_ fields: [JSONNode.Field]) -> BSON? {
        guard let first = fields.first, first.key.hasPrefix("$") else { return nil }
        func text(_ node: JSONNode?) -> String? { if case .string(let value)? = node { value } else { nil } }
        func integer(_ node: JSONNode?) -> Int64? {
            switch node {
            case .number(let raw)?: Int64(raw) ?? Double(raw).flatMap { Int64(exactly: $0) }
            case .string(let raw)?: Int64(raw)
            default: nil
            }
        }
        let value = first.value
        switch (first.key, fields.count) {
        case ("$oid", 1):
            guard let hex = text(value), let bytes = Data(hex: hex), bytes.count == 12 else { return nil }
            return .objectId(bytes)
        case ("$date", 1):
            if let text = text(value) { return parseISODate(text).map { .date($0) } }
            if let ms = integer(value) ?? integer(value["$numberLong"]) { return .date(ms) }
            return nil
        case ("$numberInt", 1): return text(value).flatMap(Int32.init).map { .int32($0) }
        case ("$numberLong", 1): return text(value).flatMap(Int64.init).map { .int64($0) }
        case ("$numberDouble", 1):
            guard let raw = text(value) else { return nil }
            switch raw {
            case "Infinity": return .double(.infinity)
            case "-Infinity": return .double(-.infinity)
            case "NaN": return .double(.nan)
            default: return Double(raw).map { .double($0) }
            }
        case ("$numberDecimal", 1): return text(value).flatMap { Decimal128.parse($0) }
        case ("$binary", 1):
            guard let base64 = text(value["base64"]), let data = Data(base64Encoded: base64),
                  let subtype = text(value["subType"]).flatMap({ UInt8($0, radix: 16) }) else { return nil }
            return .binary(subtype: subtype, data: data)
        case ("$uuid", 1):
            guard let hex = text(value)?.replacingOccurrences(of: "-", with: ""), let bytes = Data(hex: hex), bytes.count == 16 else { return nil }
            return .binary(subtype: 4, data: bytes)
        case ("$regularExpression", 1):
            guard let pattern = text(value["pattern"]), let options = text(value["options"]) else { return nil }
            return .regex(pattern: pattern, options: options)
        case ("$timestamp", 1):
            guard let t = integer(value["t"]), let i = integer(value["i"]) else { return nil }
            return .timestamp(t: UInt32(truncatingIfNeeded: t), i: UInt32(truncatingIfNeeded: i))
        case ("$minKey", 1): return .minKey
        case ("$maxKey", 1): return .maxKey
        case ("$undefined", 1): return .undefined
        case ("$symbol", 1): return text(value).map { .symbol($0) }
        case ("$code", 1): return text(value).map { .javascript($0) }
        case ("$code", 2):
            guard let code = text(value), fields[1].key == "$scope", case .document(let scope) = fromEJSON(fields[1].value) else { return nil }
            return .javascriptWithScope(code: code, scope: scope)
        default: return nil
        }
    }

    /// An ISO 8601 date as JavaScript's Date reads one: a date alone is UTC, a time without a zone is local.
    static func parseISODate(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let pattern = #"^([+-]\d{6}|\d{4})(?:-(\d{2})(?:-(\d{2}))?)?(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:[.,](\d+))?)?)?\s*(Z|[+-]\d{2}:?\d{2})?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) else { return nil }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: trimmed).map { String(trimmed[$0]) }
        }
        var components = DateComponents()
        components.year = Int(group(1) ?? "")
        components.month = Int(group(2) ?? "1")
        components.day = Int(group(3) ?? "1")
        components.hour = Int(group(4) ?? "0")
        components.minute = Int(group(5) ?? "0")
        components.second = Int(group(6) ?? "0")
        let fraction = group(7).map { Double("0." + $0) ?? 0 } ?? 0
        var calendar = Calendar(identifier: .gregorian)
        if let zone = group(8) {
            if zone == "Z" {
                calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            } else {
                let digits = zone.dropFirst().replacingOccurrences(of: ":", with: "")
                let seconds = (Int(digits.prefix(2)) ?? 0) * 3600 + (Int(digits.suffix(2)) ?? 0) * 60
                calendar.timeZone = TimeZone(secondsFromGMT: zone.hasPrefix("-") ? -seconds : seconds)!
            }
        } else {
            calendar.timeZone = group(4) == nil ? TimeZone(secondsFromGMT: 0)! : .current
        }
        guard let date = calendar.date(from: components) else { return nil }
        return Int64(((date.timeIntervalSince1970 + fraction) * 1000).rounded())
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

/// Numbers as JavaScript's String(number) writes them.
enum JSNumber {
    static func format(_ value: Double) -> String {
        if value.isNaN { return "NaN" }
        if value.isInfinite { return value < 0 ? "-Infinity" : "Infinity" }
        if value == 0 { return "0" }
        // Swift's shortest digits, laid out by JavaScript's rules.
        let text = "\(abs(value))"
        var mantissa = text
        var exponent = 0
        if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            mantissa = String(text[..<e])
            exponent = Int(text[text.index(after: e)...]) ?? 0
        }
        var integer = mantissa
        var fraction = ""
        if let dot = mantissa.firstIndex(of: ".") {
            integer = String(mantissa[..<dot])
            fraction = String(mantissa[mantissa.index(after: dot)...])
        }
        var digits = integer + fraction
        var point = integer.count + exponent
        let leading = digits.prefix { $0 == "0" }.count
        digits.removeFirst(leading)
        point -= leading
        while digits.hasSuffix("0") { digits.removeLast() }
        if digits.isEmpty { return "0" }
        let sign = value < 0 ? "-" : ""
        let k = digits.count, n = point
        if k <= n, n <= 21 { return sign + digits + String(repeating: "0", count: n - k) }
        if 0 < n, n <= 21 { return sign + digits.prefix(n) + "." + digits.dropFirst(n) }
        if -6 < n, n <= 0 { return sign + "0." + String(repeating: "0", count: -n) + digits }
        let e = n - 1
        let body = k == 1 ? digits : digits.prefix(1) + "." + digits.dropFirst()
        return sign + body + "e" + (e >= 0 ? "+" : "-") + String(abs(e))
    }
}
