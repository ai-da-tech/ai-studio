import Foundation

/// The query bar's text as mongosh reads it — `{ _id: ObjectId("…"), when: ISODate("…"), n: NumberLong(12) }` —
/// ported from the mongo-compass extension's bsonParser.ts. The text is parsed and evaluated node by node: literals,
/// objects, arrays, arithmetic, the BSON helpers and a few side-effect-free methods; nothing is ever run as code.
public enum MongoShell {
    public struct ParseError: LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// A document; empty text is `fallback`.
    public static func document(_ text: String, fallback: BSON = .document([:])) throws -> BSON {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        // Strict JSON is read as Extended JSON, as MongoDB's tools write it.
        if let node = JSONNode.parse(trimmed), case .object = node { return BSON.fromEJSON(node) }
        if let node = JSONNode.parse(trimmed), case .array = node { return BSON.fromEJSON(node) }
        let value: Value
        do {
            var parser = Parser(trimmed)
            value = try parser.expression()
            parser.skipSpace()
            if !parser.atEnd {
                throw ParseError(message: "Unexpected \"\(parser.rest.prefix(20))\" after the expression")
            }
        } catch let error as ParseError {
            throw ParseError(message: "Could not parse expression: \(error.message)")
        }
        switch value {
        case .undefined, .null: return fallback
        case .object, .array: return value.bson
        default: throw ParseError(message: "Expression must evaluate to an object")
        }
    }

    /// `[ { $match: … }, … ]`.
    public static func pipeline(_ text: String) throws -> [BSON] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        guard case .array(let stages) = try document(text, fallback: .array([])) else {
            throw ParseError(message: "A pipeline must be an array of stage documents")
        }
        return stages
    }

    /// `{ a: 1 }`, or `a` / `-a`.
    public static func sort(_ text: String) throws -> BSON {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .document([:]) }
        if trimmed.range(of: #"^-?[\w.]+$"#, options: .regularExpression) != nil {
            let descending = trimmed.hasPrefix("-")
            return .document([(descending ? String(trimmed.dropFirst()) : trimmed): .int32(descending ? -1 : 1)])
        }
        return try document(trimmed)
    }

    // MARK: - Values while evaluating

    indirect enum Value {
        case number(Double)
        case string(String)
        case bool(Bool)
        case null
        case undefined
        case array([Value])
        case object([(String, Value)])
        /// A JavaScript Date: milliseconds, NaN when invalid.
        case date(Double)
        case bson(BSON)
        /// A helper named but not called, such as `ObjectId` before `.createFromHexString(…)`.
        case function(String)

        var bson: BSON {
            switch self {
            case .number(let value):
                if value == value.rounded(), abs(value) <= Double(Int32.max), !(value == 0 && value.sign == .minus) {
                    return .int32(Int32(value))
                }
                return .double(value)
            case .string(let text): return .string(text)
            case .bool(let value): return .bool(value)
            case .null: return .null
            case .undefined: return .undefined
            case .array(let items): return .array(items.map(\.bson))
            case .object(let fields): return .document(BSON.Document(fields.map { ($0.0, $0.1.bson) }))
            case .date(let ms): return .date(ms.isFinite ? Int64(ms) : 0)
            case .bson(let value): return value
            // MinKey and MaxKey stand bare in mongosh, as the docs' zone ranges write them: { zipcode: MinKey }.
            case .function("MinKey"): return .minKey
            case .function("MaxKey"): return .maxKey
            case .function(let name): return .string(name)
            }
        }

        func number() throws -> Double {
            switch self {
            case .number(let value), .date(let value): return value
            case .bson(.int32(let value)): return Double(value)
            case .bson(.int64(let value)): return Double(value)
            case .bson(.double(let value)): return value
            case .bool(let value): return value ? 1 : 0
            case .null: return 0
            default: throw ParseError(message: "Arithmetic needs numbers")
            }
        }

        var text: String {
            switch self {
            case .string(let text): return text
            case .number(let value): return JSNumber.format(value)
            case .bool(let value): return value ? "true" : "false"
            case .null: return "null"
            case .undefined: return "undefined"
            case .date(let ms): return ms.isFinite ? BSON.isoDate(Int64(ms)) : "Invalid Date"
            case .bson(let value): return value.stringValue ?? value.shell()
            default: return bson.shell()
            }
        }

        var truthy: Bool {
            switch self {
            case .bool(let value): return value
            case .number(let value): return value != 0 && !value.isNaN
            case .string(let text): return !text.isEmpty
            case .null, .undefined: return false
            default: return true
            }
        }
    }

    // MARK: - Parser

    struct Parser {
        let scalars: [Unicode.Scalar]
        var index = 0

        init(_ text: String) {
            scalars = Array(text.unicodeScalars)
        }

        var atEnd: Bool { index >= scalars.count }
        var rest: String { String(String.UnicodeScalarView(scalars[min(index, scalars.count)...])) }
        var current: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }

        func peek(_ offset: Int = 0) -> Unicode.Scalar? {
            index + offset < scalars.count ? scalars[index + offset] : nil
        }

        mutating func skipSpace() {
            while let scalar = current {
                if scalar.properties.isWhitespace || scalar == "\u{FEFF}" {
                    index += 1
                } else if scalar == "/", peek(1) == "/" {
                    while let next = current, next != "\n" { index += 1 }
                } else if scalar == "/", peek(1) == "*" {
                    index += 2
                    while !atEnd, !(current == "*" && peek(1) == "/") { index += 1 }
                    index = min(index + 2, scalars.count)
                } else {
                    return
                }
            }
        }

        mutating func eat(_ text: String) -> Bool {
            skipSpace()
            let wanted = Array(text.unicodeScalars)
            guard index + wanted.count <= scalars.count, Array(scalars[index..<index + wanted.count]) == wanted else { return false }
            // A word isn't the start of a longer one.
            if let last = wanted.last, Self.isIdentifierPart(last), let next = peek(wanted.count), Self.isIdentifierPart(next) { return false }
            index += wanted.count
            return true
        }

        mutating func expect(_ text: String) throws {
            guard eat(text) else { throw ParseError(message: "Expected \"\(text)\" at \"\(rest.prefix(20))\"") }
        }

        static func isIdentifierStart(_ scalar: Unicode.Scalar) -> Bool {
            scalar == "_" || scalar == "$" || scalar.properties.isAlphabetic
        }

        static func isIdentifierPart(_ scalar: Unicode.Scalar) -> Bool {
            isIdentifierStart(scalar) || scalar.properties.numericType != nil
        }

        // expression := additive
        mutating func expression() throws -> Value {
            try additive()
        }

        mutating func additive() throws -> Value {
            var left = try multiplicative()
            while true {
                skipSpace()
                if current == "+", peek(1) != "+" {
                    index += 1
                    left = try Self.arithmetic("+", left, try multiplicative())
                } else if current == "-", peek(1) != "-" {
                    index += 1
                    left = try Self.arithmetic("-", left, try multiplicative())
                } else {
                    return left
                }
            }
        }

        mutating func multiplicative() throws -> Value {
            var left = try exponential()
            while true {
                skipSpace()
                if current == "*", peek(1) != "*" {
                    index += 1
                    left = try Self.arithmetic("*", left, try exponential())
                } else if current == "/", peek(1) != "/", peek(1) != "*" {
                    index += 1
                    left = try Self.arithmetic("/", left, try exponential())
                } else if current == "%" {
                    index += 1
                    left = try Self.arithmetic("%", left, try exponential())
                } else {
                    return left
                }
            }
        }

        mutating func exponential() throws -> Value {
            let base = try unary()
            skipSpace()
            if current == "*", peek(1) == "*" {
                index += 2
                return try Self.arithmetic("**", base, try exponential())
            }
            return base
        }

        mutating func unary() throws -> Value {
            skipSpace()
            if current == "-" {
                index += 1
                let value = try unary()
                if case .bson(.int64(let long)) = value { return .bson(.int64(-long)) }
                return .number(-(try value.number()))
            }
            if current == "+" {
                index += 1
                return .number(try unary().number())
            }
            if current == "!" {
                index += 1
                return .bool(!(try unary().truthy))
            }
            if eat("void") {
                _ = try unary()
                return .undefined
            }
            return try postfix()
        }

        mutating func postfix() throws -> Value {
            skipSpace()
            var isNew = false
            if eat("new") { isNew = true }
            var value = try primary()
            var name: String? = if case .function(let function) = value { function } else { nil }
            while true {
                skipSpace()
                if current == "(" {
                    index += 1
                    let arguments = try argumentList(")")
                    guard let function = name else { throw ParseError(message: "Only BSON helpers such as ObjectId(…) can be called") }
                    value = try Helpers.call(function, arguments)
                    name = nil
                    isNew = false
                } else if current == ".", peek(1) != "." {
                    index += 1
                    skipSpace()
                    let member = try identifier()
                    if case .function(let target) = value {
                        value = .function(target + "." + member)
                        name = target + "." + member
                    } else {
                        skipSpace()
                        guard current == "(" else { throw ParseError(message: "Only methods can be read from a value (.\(member))") }
                        index += 1
                        let arguments = try argumentList(")")
                        value = try Helpers.method(value, member, arguments)
                        name = nil
                    }
                } else {
                    break
                }
            }
            if isNew, let function = name { value = try Helpers.call(function, []) }
            return value
        }

        mutating func argumentList(_ close: Unicode.Scalar) throws -> [Value] {
            var items: [Value] = []
            while true {
                skipSpace()
                if current == close {
                    index += 1
                    return items
                }
                if eat("...") {
                    guard case .array(let spread) = try expression() else { throw ParseError(message: "Only arrays can be spread") }
                    items += spread
                } else {
                    items.append(try expression())
                }
                skipSpace()
                if current == "," {
                    index += 1
                } else if current != close {
                    throw ParseError(message: "Expected \",\" or \"\(Character(close))\" at \"\(rest.prefix(20))\"")
                }
            }
        }

        mutating func identifier() throws -> String {
            guard let first = current, Self.isIdentifierStart(first) else { throw ParseError(message: "Expected a name at \"\(rest.prefix(20))\"") }
            let start = index
            while let scalar = current, Self.isIdentifierPart(scalar) { index += 1 }
            return String(String.UnicodeScalarView(scalars[start..<index]))
        }

        mutating func primary() throws -> Value {
            skipSpace()
            guard let scalar = current else { throw ParseError(message: "The expression ends too early") }
            switch scalar {
            case "{": index += 1; return try object()
            case "[": index += 1; return .array(try argumentList("]"))
            case "(":
                index += 1
                let value = try expression()
                try expect(")")
                return value
            case "\"", "'": return .string(try string(scalar))
            case "`": return .string(try template())
            case "/": return .bson(try regex())
            case "0"..."9", ".": return try number()
            default:
                guard Self.isIdentifierStart(scalar) else { throw ParseError(message: "Unexpected \"\(Character(scalar))\"") }
                let name = try identifier()
                switch name {
                case "true": return .bool(true)
                case "false": return .bool(false)
                case "null": return .null
                case "undefined": return .undefined
                case "NaN": return .number(.nan)
                case "Infinity": return .number(.infinity)
                default:
                    guard Helpers.known.contains(name) else { throw ParseError(message: "Unknown identifier \"\(name)\"") }
                    return .function(name)
                }
            }
        }

        mutating func object() throws -> Value {
            var fields: [(String, Value)] = []
            func set(_ key: String, _ value: Value) {
                if let at = fields.firstIndex(where: { $0.0 == key }) { fields[at].1 = value } else { fields.append((key, value)) }
            }
            while true {
                skipSpace()
                if current == "}" {
                    index += 1
                    return .object(fields)
                }
                if eat("...") {
                    if case .object(let spread) = try expression() { for (key, value) in spread { set(key, value) } }
                } else {
                    let key: String
                    switch current {
                    case "\"", "'": key = try string(current!)
                    case "[":
                        index += 1
                        key = try expression().text
                        try expect("]")
                    case let scalar? where ("0"..."9").contains(scalar): key = try number().text
                    default: key = try identifier()
                    }
                    try expect(":")
                    set(key, try expression())
                }
                skipSpace()
                if current == "," {
                    index += 1
                } else if current != "}" {
                    throw ParseError(message: "Expected \",\" or \"}\" at \"\(rest.prefix(20))\"")
                }
            }
        }

        mutating func string(_ quote: Unicode.Scalar) throws -> String {
            index += 1
            var out = String.UnicodeScalarView()
            while let scalar = current {
                index += 1
                if scalar == quote { return String(out) }
                if scalar == "\\" {
                    try escape(into: &out)
                } else {
                    out.append(scalar)
                }
            }
            throw ParseError(message: "A string has no end")
        }

        mutating func template() throws -> String {
            index += 1
            var out = String.UnicodeScalarView()
            while let scalar = current {
                index += 1
                if scalar == "`" { return String(out) }
                if scalar == "\\" {
                    try escape(into: &out)
                } else if scalar == "$", current == "{" {
                    index += 1
                    out.append(contentsOf: try expression().text.unicodeScalars)
                    try expect("}")
                } else {
                    out.append(scalar)
                }
            }
            throw ParseError(message: "A template has no end")
        }

        mutating func escape(into out: inout String.UnicodeScalarView) throws {
            guard let next = current else { throw ParseError(message: "A string has no end") }
            index += 1
            func hex(_ count: Int) throws -> UInt32 {
                guard index + count <= scalars.count, let value = UInt32(String(String.UnicodeScalarView(scalars[index..<index + count])), radix: 16)
                else { throw ParseError(message: "Bad escape in a string") }
                index += count
                return value
            }
            switch next {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "r": out.append("\r")
            case "b": out.append("\u{8}")
            case "f": out.append("\u{C}")
            case "v": out.append("\u{B}")
            case "0" where !(peek().map { ("0"..."9").contains($0) } ?? false): out.append("\0")
            case "x": out.append(Unicode.Scalar(try hex(2)) ?? "?")
            case "u":
                var code: UInt32
                if current == "{" {
                    index += 1
                    let start = index
                    while let scalar = current, scalar != "}" { index += 1 }
                    code = UInt32(String(String.UnicodeScalarView(scalars[start..<index])), radix: 16) ?? 0xFFFD
                    index += 1
                } else {
                    code = try hex(4)
                    // A surrogate pair written as two escapes.
                    if (0xD800...0xDBFF).contains(code), current == "\\", peek(1) == "u" {
                        index += 2
                        let low = try hex(4)
                        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                    }
                }
                out.append(Unicode.Scalar(code) ?? "\u{FFFD}")
            case "\r":
                if current == "\n" { index += 1 }
            case "\n", "\u{2028}", "\u{2029}": break
            default: out.append(next)
            }
        }

        mutating func regex() throws -> BSON {
            index += 1
            var pattern = String.UnicodeScalarView()
            var inClass = false
            while let scalar = current {
                index += 1
                if scalar == "\\" {
                    pattern.append(scalar)
                    if let next = current {
                        pattern.append(next)
                        index += 1
                    }
                    continue
                }
                if scalar == "[" { inClass = true }
                if scalar == "]" { inClass = false }
                if scalar == "/", !inClass {
                    var flags = ""
                    while let flag = current, Self.isIdentifierPart(flag) {
                        flags.unicodeScalars.append(flag)
                        index += 1
                    }
                    return Helpers.regex(String(pattern), flags)
                }
                if scalar == "\n" { break }
                pattern.append(scalar)
            }
            throw ParseError(message: "A regular expression has no end")
        }

        mutating func number() throws -> Value {
            let start = index
            func digits(_ allowed: (Unicode.Scalar) -> Bool) -> String {
                var text = ""
                while let scalar = current, allowed(scalar) || scalar == "_" {
                    if scalar != "_" { text.unicodeScalars.append(scalar) }
                    index += 1
                }
                return text
            }
            let decimal: (Unicode.Scalar) -> Bool = { ("0"..."9").contains($0) }
            if current == "0", let kind = peek(1), "xXoObB".unicodeScalars.contains(kind) {
                index += 2
                let radix = kind == "x" || kind == "X" ? 16 : kind == "o" || kind == "O" ? 8 : 2
                let body = digits { $0.properties.isASCIIHexDigit }
                if current == "n" {
                    index += 1
                    guard let value = Int64(body, radix: radix) else { throw ParseError(message: "A BigInt is too large") }
                    return .bson(.int64(value))
                }
                guard let value = UInt64(body, radix: radix) else { throw ParseError(message: "Bad number") }
                return .number(Double(value))
            }
            var text = digits(decimal)
            if current == "n" {
                index += 1
                guard let value = Int64(text) else { throw ParseError(message: "A BigInt is too large") }
                return .bson(.int64(value))
            }
            if current == "." {
                index += 1
                text += "." + digits(decimal)
            }
            if let e = current, e == "e" || e == "E" {
                index += 1
                text += "e"
                if let sign = current, sign == "+" || sign == "-" {
                    text.unicodeScalars.append(sign)
                    index += 1
                }
                text += digits(decimal)
            }
            guard let value = Double(text.hasPrefix(".") ? "0" + text : text) else {
                index = start
                throw ParseError(message: "Bad number at \"\(rest.prefix(20))\"")
            }
            return .number(value)
        }

        static func arithmetic(_ operation: String, _ left: Value, _ right: Value) throws -> Value {
            if operation == "+" {
                switch (left, right) {
                case (.string, _), (_, .string): return .string(left.text + right.text)
                default: break
                }
            }
            let a = try left.number(), b = try right.number()
            switch operation {
            case "+": return .number(a + b)
            case "-": return .number(a - b)
            case "*": return .number(a * b)
            case "/": return .number(a / b)
            case "%": return .number(a.truncatingRemainder(dividingBy: b))
            default: return .number(pow(a, b))
            }
        }
    }

    // MARK: - The helpers mongosh offers

    enum Helpers {
        static let known: Set<String> = [
            "ObjectId", "ObjectID", "ISODate", "Date", "NumberLong", "NumberInt", "NumberDecimal", "Double", "Int32", "Long",
            "Decimal128", "Binary", "UUID", "Timestamp", "DBRef", "MinKey", "MaxKey", "Code", "RegExp", "Symbol", "Math"
        ]

        static let statics: [String: Set<String>] = [
            "Date": ["now", "UTC", "parse"],
            "ObjectId": ["createFromHexString", "createFromBase64", "createFromTime", "isValid"],
            "ObjectID": ["createFromHexString", "createFromBase64", "createFromTime", "isValid"],
            "Long": ["fromString", "fromNumber", "fromBits", "fromBigInt"],
            "Decimal128": ["fromString"],
            "Binary": ["createFromBase64", "createFromHexString"],
            "UUID": ["createFromHexString", "createFromBase64", "isValid"],
            "Math": ["abs", "ceil", "floor", "max", "min", "pow", "random", "round", "sign", "trunc"]
        ]

        static func call(_ name: String, _ arguments: [Value]) throws -> Value {
            let parts = name.split(separator: ".").map(String.init)
            if parts.count == 2 {
                guard statics[parts[0]]?.contains(parts[1]) == true else { throw ParseError(message: "\(name)() is not supported") }
                return try staticCall(parts[0], parts[1], arguments)
            }
            let first = arguments.first
            switch name {
            case "ObjectId", "ObjectID":
                guard let first, case .string(let hex) = first else { return .bson(.objectId(BSON.newObjectId())) }
                return .bson(.objectId(try objectId(hex)))
            case "ISODate", "Date":
                if arguments.count > 1 { return .date(try localDate(arguments)) }
                guard let first else { return .date((Date.now.timeIntervalSince1970 * 1000).rounded(.down)) }
                return .date(try date(from: first))
            case "NumberLong", "Long":
                return .bson(.int64(try long(first ?? .number(0))))
            case "NumberInt", "Int32":
                let value = try Double((first ?? .number(0)).text).map { $0 } ?? (first ?? .number(0)).number()
                return .bson(.int32(Int32(truncatingIfNeeded: Int64(value.isFinite ? value.rounded(.towardZero) : 0))))
            case "NumberDecimal", "Decimal128":
                guard let decimal = Decimal128.parse((first ?? .string("0")).text) else { throw ParseError(message: "Not a decimal: \((first ?? .null).text)") }
                return .bson(decimal)
            case "Double":
                guard let first else { return .bson(.double(0)) }
                if case .string(let text) = first { return .bson(.double(Double(text) ?? .nan)) }
                return .bson(.double(try first.number()))
            case "UUID":
                guard let first else {
                    let bytes = withUnsafeBytes(of: UUID().uuid) { Data($0) }
                    return .bson(.binary(subtype: 4, data: bytes))
                }
                return .bson(.binary(subtype: 4, data: try uuid(first.text)))
            case "Timestamp":
                if case .object(let fields)? = first {
                    let t = try fields.first { $0.0 == "t" }?.1.number() ?? 0
                    let i = try fields.first { $0.0 == "i" }?.1.number() ?? 0
                    return .bson(.timestamp(t: UInt32(t), i: UInt32(i)))
                }
                let t = try first?.number() ?? 0
                let i = try arguments.dropFirst().first?.number() ?? 0
                return .bson(.timestamp(t: UInt32(t), i: UInt32(i)))
            case "DBRef":
                guard arguments.count >= 2 else { throw ParseError(message: "DBRef needs a collection and an id") }
                var fields: [(String, Value)] = [("$ref", arguments[0]), ("$id", arguments[1])]
                if arguments.count > 2 { fields.append(("$db", arguments[2])) }
                return .object(fields)
            case "MinKey": return .bson(.minKey)
            case "MaxKey": return .bson(.maxKey)
            case "Code": return .bson(.javascript((first ?? .string("")).text))
            case "RegExp":
                if case .bson(.regex(let pattern, let options))? = first { return .bson(.regex(pattern: pattern, options: arguments.count > 1 ? arguments[1].text : options)) }
                return .bson(regex((first ?? .string("")).text, arguments.count > 1 ? arguments[1].text : ""))
            case "Symbol": return .string((first ?? .string("")).text)
            case "Binary":
                throw ParseError(message: "Use Binary.createFromBase64(…) or Binary.createFromHexString(…)")
            default:
                throw ParseError(message: "\"\(name)\" is not a known function")
            }
        }

        static func staticCall(_ target: String, _ method: String, _ arguments: [Value]) throws -> Value {
            let first = arguments.first ?? .undefined
            let numbers = arguments.map { (try? $0.number()) ?? .nan }
            switch (target, method) {
            case ("Date", "now"): return .number((Date.now.timeIntervalSince1970 * 1000).rounded(.down))
            case ("Date", "UTC"): return .number(try utcDate(numbers))
            case ("Date", "parse"): return .number(try date(from: first))
            case (_, "createFromHexString") where target.hasPrefix("ObjectI"): return .bson(.objectId(try objectId(first.text)))
            case (_, "createFromBase64") where target.hasPrefix("ObjectI"):
                guard let data = Data(base64Encoded: first.text), data.count == 12 else { throw ParseError(message: "Not an ObjectId in base64") }
                return .bson(.objectId(data))
            case (_, "createFromTime") where target.hasPrefix("ObjectI"):
                let seconds = UInt32(try first.number())
                return .bson(.objectId(Data([UInt8(seconds >> 24), UInt8(seconds >> 16 & 0xFF), UInt8(seconds >> 8 & 0xFF), UInt8(seconds & 0xFF)]) + Data(count: 8)))
            case (_, "isValid") where target.hasPrefix("ObjectI"): return .bool((try? objectId(first.text)) != nil)
            case ("Long", "fromString"), ("Long", "fromNumber"), ("Long", "fromBigInt"): return .bson(.int64(try long(first)))
            case ("Long", "fromBits"):
                let low = UInt32(truncatingIfNeeded: Int64(numbers.first ?? 0)), high = UInt32(truncatingIfNeeded: Int64(numbers.dropFirst().first ?? 0))
                return .bson(.int64(Int64(bitPattern: UInt64(high) << 32 | UInt64(low))))
            case ("Decimal128", "fromString"): return try call("NumberDecimal", [first])
            case ("Binary", "createFromBase64"):
                guard let data = Data(base64Encoded: first.text) else { throw ParseError(message: "Not base64") }
                return .bson(.binary(subtype: UInt8(numbers.dropFirst().first ?? 0), data: data))
            case ("Binary", "createFromHexString"):
                guard let data = Data(hex: first.text) else { throw ParseError(message: "Not hex") }
                return .bson(.binary(subtype: UInt8(numbers.dropFirst().first ?? 0), data: data))
            case ("UUID", "createFromHexString"): return .bson(.binary(subtype: 4, data: try uuid(first.text)))
            case ("UUID", "createFromBase64"):
                guard let data = Data(base64Encoded: first.text), data.count == 16 else { throw ParseError(message: "Not a UUID in base64") }
                return .bson(.binary(subtype: 4, data: data))
            case ("UUID", "isValid"): return .bool((try? uuid(first.text)) != nil)
            case ("Math", "abs"): return .number(abs(numbers.first ?? .nan))
            case ("Math", "ceil"): return .number((numbers.first ?? .nan).rounded(.up))
            case ("Math", "floor"): return .number((numbers.first ?? .nan).rounded(.down))
            case ("Math", "round"): return .number(((numbers.first ?? .nan) + 0.5).rounded(.down))
            case ("Math", "trunc"): return .number((numbers.first ?? .nan).rounded(.towardZero))
            case ("Math", "sign"): return .number((numbers.first ?? .nan).sign == .minus ? -1 : numbers.first == 0 ? 0 : 1)
            case ("Math", "max"): return .number(numbers.max() ?? -.infinity)
            case ("Math", "min"): return .number(numbers.min() ?? .infinity)
            case ("Math", "pow"): return .number(pow(numbers.first ?? .nan, numbers.dropFirst().first ?? .nan))
            case ("Math", "random"): return .number(Double.random(in: 0..<1))
            default: throw ParseError(message: "\(target).\(method)() is not supported")
            }
        }

        /// Side-effect-free methods on a value: a Date's getters and formatters, an ObjectId's time and hex.
        static func method(_ value: Value, _ name: String, _ arguments: [Value]) throws -> Value {
            switch value {
            case .date(let ms):
                let date = Date(timeIntervalSince1970: ms / 1000)
                var calendar = Calendar(identifier: .gregorian)
                let utc = name.hasPrefix("getUTC")
                calendar.timeZone = utc ? TimeZone(secondsFromGMT: 0)! : .current
                let part = utc ? String(name.dropFirst(6)) : name.hasPrefix("get") ? String(name.dropFirst(3)) : ""
                func component(_ unit: Calendar.Component) -> Value { .number(Double(calendar.component(unit, from: date))) }
                switch name {
                case "getTime", "valueOf": return .number(ms)
                case "toISOString", "toJSON": return .string(BSON.isoDate(Int64(ms)))
                case "toString", "toUTCString", "toDateString", "toTimeString", "toLocaleString", "toLocaleDateString", "toLocaleTimeString":
                    return .string(BSON.isoDate(Int64(ms)))
                case "getTimezoneOffset": return .number(Double(-TimeZone.current.secondsFromGMT(for: date) / 60))
                default: break
                }
                switch part {
                case "FullYear": return component(.year)
                case "Month": return .number(Double(calendar.component(.month, from: date) - 1))
                case "Date": return component(.day)
                case "Day": return .number(Double(calendar.component(.weekday, from: date) - 1))
                case "Hours": return component(.hour)
                case "Minutes": return component(.minute)
                case "Seconds": return component(.second)
                case "Milliseconds": return .number(Double(Int64(ms) % 1000 + (ms < 0 ? 1000 : 0)).truncatingRemainder(dividingBy: 1000))
                default: throw ParseError(message: ".\(name)() is not supported here")
                }
            case .bson(.objectId(let bytes)):
                switch name {
                case "getTimestamp":
                    let seconds = bytes.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                    return .date(Double(seconds) * 1000)
                case "toHexString", "toString": return .string(BSON.hex(bytes))
                default: throw ParseError(message: ".\(name)() is not supported here")
                }
            default:
                throw ParseError(message: ".\(name)() is not supported here")
            }
        }

        static func regex(_ pattern: String, _ flags: String) -> BSON {
            // JavaScript's flags MongoDB keeps; g and y mean nothing to a query.
            .regex(pattern: pattern, options: String(flags.filter { "imsux".contains($0) }.sorted()))
        }

        static func objectId(_ hex: String) throws -> Data {
            guard hex.count == 24, let data = Data(hex: hex) else { throw ParseError(message: "\"\(hex)\" is not an ObjectId: 24 hex digits are") }
            return data
        }

        static func uuid(_ text: String) throws -> Data {
            let hex = text.replacingOccurrences(of: "-", with: "")
            guard hex.count == 32, let data = Data(hex: hex) else { throw ParseError(message: "\"\(text)\" is not a UUID") }
            return data
        }

        static func long(_ value: Value) throws -> Int64 {
            if case .string(let text) = value {
                guard let long = Int64(text.trimmingCharacters(in: .whitespaces)) else { throw ParseError(message: "\"\(text)\" is not a long") }
                return long
            }
            if case .bson(.int64(let long)) = value { return long }
            let number = try value.number()
            guard number.isFinite else { return 0 }
            return Int64(clamping: Int64(exactly: number.rounded(.towardZero)) ?? (number < 0 ? .min : .max))
        }

        static func date(from value: Value) throws -> Double {
            switch value {
            case .string(let text):
                guard let ms = BSON.parseISODate(text) else { throw ParseError(message: "\"\(text)\" is not a date") }
                return Double(ms)
            case .date(let ms): return ms
            default: return try value.number()
            }
        }

        static func utcDate(_ parts: [Double]) throws -> Double {
            var components = DateComponents()
            components.year = Int(parts.first ?? 1970)
            components.month = Int(parts.count > 1 ? parts[1] : 0) + 1
            components.day = Int(parts.count > 2 ? parts[2] : 1)
            components.hour = Int(parts.count > 3 ? parts[3] : 0)
            components.minute = Int(parts.count > 4 ? parts[4] : 0)
            components.second = Int(parts.count > 5 ? parts[5] : 0)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            guard let date = calendar.date(from: components) else { throw ParseError(message: "Not a date") }
            return date.timeIntervalSince1970 * 1000 + (parts.count > 6 ? parts[6] : 0)
        }

        /// `new Date(year, month, …)`, in the Mac's time zone as JavaScript has it.
        static func localDate(_ arguments: [Value]) throws -> Double {
            let parts = try arguments.map { try $0.number() }
            let utc = try utcDate(parts)
            return utc - Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: utc / 1000))) * 1000
        }
    }
}
