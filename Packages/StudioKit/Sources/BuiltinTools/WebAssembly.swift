import Foundation

/// Read-only subset of WebAssembly v1. No imports or module instantiation.
public enum WebAssembly {
    public static func pseudocode(in url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 8 * 1024 * 1024
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit,
              let result = decode(data) else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    private struct Reader {
        var bytes: Data
        mutating func number() -> Int? {
            var n = 0
            for shift in stride(from: 0, through: 28, by: 7) {
                guard let b = bytes.popFirst(), shift < 28 || b < 16 else { return nil }
                n |= Int(b & 127) << shift
                if b < 128 { return n }
            }
            return nil
        }

        mutating func chunk() -> Reader? {
            guard let count = number(), count <= bytes.count else { return nil }
            defer { bytes.removeFirst(count) }
            return Reader(bytes: bytes.prefix(count))
        }
    }

    static func decode(_ data: Data) -> String? {
        guard data.starts(with: [0, 97, 115, 109, 1, 0, 0, 0]) else { return nil }
        var input = Reader(bytes: data.dropFirst(8))
        var types = [Int]()
        var functions = [Int]()
        var output = [String]()
        var last: UInt8 = 0
        while let id = input.bytes.popFirst() {
            guard var section = input.chunk() else { return nil }
            if id == 0 { continue }
            guard id > last else { return nil }
            last = id
            if id == 7 { continue } // Export names are not used as identifiers.
            guard let count = section.number(), count <= 256 else { return nil }
            switch id {
            case 1:
                for _ in 0..<count {
                    guard section.bytes.popFirst() == 0x60, let args = section.number(), args <= 32 else { return nil }
                    for _ in 0..<args where section.bytes.popFirst() != 0x7f { return nil }
                    guard section.number() == 1, section.bytes.popFirst() == 0x7f else { return nil }
                    types.append(args)
                }
            case 3:
                for _ in 0..<count {
                    guard let index = section.number(), types.indices.contains(index) else { return nil }
                    functions.append(types[index])
                }
            case 10:
                guard count == functions.count else { return nil }
                for (i, args) in functions.enumerated() {
                    guard var code = section.chunk(), code.number() == 0, code.bytes.count <= 512,
                          let expression = expression(&code, args: args, functions: functions, end: 0x0b, depth: 0), code.bytes.isEmpty else { return nil }
                    let parameters = (0..<args).map { "uint32_t arg\($0)" }.joined(separator: ", ")
                    output.append("uint32_t f\(i)(\(parameters)) {\n    return \(expression);\n}")
                }
            default: return nil
            }
            guard section.bytes.isEmpty else { return nil }
        }
        return output.isEmpty ? nil : output.joined(separator: "\n\n")
    }

    private static func expression(_ code: inout Reader, args: Int, functions: [Int], end: UInt8, depth: Int) -> String? {
        guard depth <= 32 else { return nil }
        let ops: [UInt8: String] = [0x46: "==", 0x47: "!=", 0x49: "<", 0x4b: ">", 0x4d: "<=", 0x4f: ">=", 0x6a: "+", 0x6b: "-", 0x6c: "*", 0x71: "&", 0x72: "|", 0x73: "^"]
        var stack = [String]()
        while let op = code.bytes.popFirst() {
            switch op {
            case 0x05, 0x0b: return op == end && stack.count == 1 ? stack.first : nil
            case 0x04:
                guard code.bytes.popFirst() == 0x7f, let test = stack.popLast(),
                      let yes = expression(&code, args: args, functions: functions, end: 0x05, depth: depth + 1),
                      let no = expression(&code, args: args, functions: functions, end: 0x0b, depth: depth + 1) else { return nil }
                stack.append("(\(test) ? \(yes) : \(no))")
            case 0x10:
                guard let target = code.number(), functions.indices.contains(target) else { return nil }
                let count = functions[target]
                guard stack.count >= count else { return nil }
                let arguments = stack.suffix(count).joined(separator: ", ")
                stack.removeLast(count)
                stack.append("f\(target)(\(arguments))")
            case 0x45:
                guard let value = stack.popLast() else { return nil }
                stack.append("(\(value) == 0)")
            case 0x74, 0x76:
                guard let shift = stack.popLast(), let value = stack.popLast() else { return nil }
                stack.append("(\(value) \(op == 0x74 ? "<<" : ">>") (\(shift) & 31U))")
            case 0x20:
                guard let i = code.number(), i < args else { return nil }
                stack.append("arg\(i)")
            case 0x41:
                guard let value = code.bytes.popFirst(), value < 128 else { return nil }
                let signed = value < 64 ? Int(value) : Int(value) - 128
                stack.append("\(UInt32(truncatingIfNeeded: signed))U")
            default:
                guard let symbol = ops[op], let rhs = stack.popLast(), let lhs = stack.popLast() else { return nil }
                stack.append("(\(lhs) \(symbol) \(rhs))")
            }
        }
        return nil
    }
}
