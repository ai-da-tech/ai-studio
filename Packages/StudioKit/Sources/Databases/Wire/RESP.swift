import Foundation

/// A Redis reply, in RESP2 or RESP3.
public indirect enum RedisReply: Sendable, Equatable {
    public struct Pair: Sendable, Equatable {
        public let key: RedisReply
        public let value: RedisReply

        public init(key: RedisReply, value: RedisReply) {
            self.key = key
            self.value = value
        }
    }

    case status(String)
    case error(String)
    case integer(Int64)
    case bulk(Data)
    case null
    case array([RedisReply])
    case map([Pair])
    case set([RedisReply])
    case double(String)
    case boolean(Bool)
    case bigNumber(String)

    /// The reply as a string: a bulk string's text, a status, a number.
    public var string: String? {
        switch self {
        case .bulk(let data): String(decoding: data, as: UTF8.self)
        case .status(let text), .double(let text), .bigNumber(let text): text
        case .integer(let number): String(number)
        case .boolean(let flag): flag ? "1" : "0"
        default: nil
        }
    }

    public var integer: Int64? {
        switch self {
        case .integer(let number): number
        case .bulk, .status: string.flatMap { Int64($0) }
        default: nil
        }
    }

    /// An array's, set's or map's elements, a map's flattened key, value, key, value.
    public var elements: [RedisReply]? {
        switch self {
        case .array(let items), .set(let items): items
        case .map(let pairs): pairs.flatMap { [$0.key, $0.value] }
        default: nil
        }
    }
}

public struct RedisError: LocalizedError, Sendable, Equatable {
    public let message: String
    public var errorDescription: String? { message }
}

/// RESP on the wire: commands as arrays of bulk strings, replies read whole.
public enum RESP {
    public static func encode(_ arguments: [String]) -> Data {
        var data = Data("*\(arguments.count)\r\n".utf8)
        for argument in arguments {
            let bytes = Data(argument.utf8)
            data.append(Data("$\(bytes.count)\r\n".utf8))
            data.append(bytes)
            data.append(Data("\r\n".utf8))
        }
        return data
    }

    public static func read(from socket: DBSocket) async throws -> RedisReply {
        let line = try await socket.readLine()
        guard let kind = line.first else { throw RedisError(message: "Redis sent an empty line.") }
        let text = String(decoding: line.dropFirst(), as: UTF8.self)
        func count() throws -> Int {
            guard let count = Int(text) else { throw RedisError(message: "Redis sent a length that isn't one: \(text)") }
            return count
        }
        func items(_ count: Int) async throws -> [RedisReply] {
            var items: [RedisReply] = []
            items.reserveCapacity(max(count, 0))
            for _ in 0..<max(count, 0) { items.append(try await read(from: socket)) }
            return items
        }
        switch kind {
        case UInt8(ascii: "+"): return .status(text)
        case UInt8(ascii: "-"): return .error(text)
        case UInt8(ascii: ":"):
            guard let number = Int64(text) else { throw RedisError(message: "Redis sent a number that isn't one: \(text)") }
            return .integer(number)
        case UInt8(ascii: "$"), UInt8(ascii: "="), UInt8(ascii: "!"):
            let length = try count()
            if length < 0 { return .null }
            let body = try await socket.read(length + 2).prefix(length)
            switch kind {
            case UInt8(ascii: "!"): return .error(String(decoding: body, as: UTF8.self))
            // A verbatim string starts with its format, "txt:".
            case UInt8(ascii: "="): return .bulk(Data(body.dropFirst(min(4, body.count))))
            default: return .bulk(Data(body))
            }
        case UInt8(ascii: "*"), UInt8(ascii: ">"):
            let length = try count()
            return length < 0 ? .null : .array(try await items(length))
        case UInt8(ascii: "~"): return .set(try await items(try count()))
        case UInt8(ascii: "%"):
            let flat = try await items(try count() * 2)
            return .map(stride(from: 0, to: flat.count, by: 2).map { RedisReply.Pair(key: flat[$0], value: flat[$0 + 1]) })
        case UInt8(ascii: "|"):
            // Attributes describe the reply that follows; it is what is read.
            _ = try await items(try count() * 2)
            return try await read(from: socket)
        case UInt8(ascii: "_"): return .null
        case UInt8(ascii: ","): return .double(text)
        case UInt8(ascii: "#"): return .boolean(text == "t")
        case UInt8(ascii: "("): return .bigNumber(text)
        default:
            throw RedisError(message: "Redis sent something unexpected: \(String(decoding: line.prefix(40), as: UTF8.self))")
        }
    }

    /// Words, and quoted strings with their escapes, as redis-cli reads a line.
    public static func split(_ line: String) -> [String] {
        var arguments: [String] = []
        var characters = line[...]
        while true {
            characters = characters.drop(while: \.isWhitespace)
            guard let first = characters.first else { return arguments }
            if first == "\"" || first == "'" {
                characters = characters.dropFirst()
                var word = ""
                var closed = false
                while let character = characters.first {
                    characters = characters.dropFirst()
                    if character == first {
                        closed = true
                        break
                    }
                    if character == "\\", let next = characters.first {
                        characters = characters.dropFirst()
                        if first == "'" {
                            word += next == "'" ? "'" : "\\\(next)"
                        } else if next == "x", characters.count >= 2, let byte = UInt8(String(characters.prefix(2)), radix: 16) {
                            characters = characters.dropFirst(2)
                            word.unicodeScalars.append(Unicode.Scalar(byte))
                        } else {
                            word += ["n": "\n", "t": "\t", "r": "\r", "b": "\u{8}", "a": "\u{7}"][next] ?? String(next)
                        }
                    } else {
                        word.append(character)
                    }
                }
                if !closed { word = String(first) + word }
                arguments.append(word)
            } else {
                let word = characters.prefix { !$0.isWhitespace }
                characters = characters.dropFirst(word.count)
                arguments.append(String(word))
            }
        }
    }

    /// A reply as redis-cli prints it.
    public static func format(_ reply: RedisReply, indent: String = "") -> String {
        func list(_ lines: [String]) -> String {
            lines.enumerated().map { index, line in "\(index == 0 ? "" : indent)\(line)" }.joined(separator: "\n")
        }
        let deeper = indent + "   "
        switch reply {
        case .status(let text): return text
        case .error(let text): return "(error) \(text)"
        case .integer(let number): return "(integer) \(number)"
        case .bulk(let data): return quoted(data)
        case .null: return "(nil)"
        case .double(let text): return "(double) \(text)"
        case .boolean(let flag): return flag ? "(true)" : "(false)"
        case .bigNumber(let text): return "(big number) \(text)"
        case .array(let items), .set(let items):
            if items.isEmpty { return "(empty array)" }
            return list(items.enumerated().map { "\($0.offset + 1)) \(format($0.element, indent: deeper))" })
        case .map(let pairs):
            if pairs.isEmpty { return "(empty hash)" }
            return list(pairs.enumerated().map { index, pair in
                "\(index + 1)# \(format(pair.key, indent: deeper)) => \(format(pair.value, indent: deeper))"
            })
        }
    }

    /// In quotes, with what isn't printable escaped; bytes that aren't UTF-8 as \x escapes.
    static func quoted(_ data: Data) -> String {
        var text = "\""
        if let string = String(data: data, encoding: .utf8) {
            for scalar in string.unicodeScalars {
                switch scalar {
                case "\"": text += "\\\""
                case "\\": text += "\\\\"
                case "\n": text += "\\n"
                case "\r": text += "\\r"
                case "\t": text += "\\t"
                case _ where scalar.value < 0x20 || scalar.value == 0x7F: text += String(format: "\\x%02x", scalar.value)
                default: text.unicodeScalars.append(scalar)
                }
            }
        } else {
            for byte in data {
                switch byte {
                case UInt8(ascii: "\""): text += "\\\""
                case UInt8(ascii: "\\"): text += "\\\\"
                case 0x20..<0x7F: text.unicodeScalars.append(Unicode.Scalar(byte))
                default: text += String(format: "\\x%02x", byte)
                }
            }
        }
        return text + "\""
    }
}
