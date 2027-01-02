import Foundation

/// Read-only subset of WebAssembly v1. No imports or module instantiation.
public enum WebAssembly {
    /// Pseudocode when the module fits the decoded subset, otherwise its section layout.
    public static func inspect(in url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 256 * 1024 * 1024
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
            throw CocoaError(.fileReadTooLarge)
        }
        if data.count <= 8 * 1024 * 1024, let code = decode(data) { return code }
        guard let text = layout(data) else { throw CocoaError(.fileReadCorruptFile) }
        return text
    }

    private static let sectionNames = [1: "type", 2: "import", 3: "function", 4: "table", 5: "memory", 6: "global",
                                       7: "export", 8: "start", 9: "element", 10: "code", 11: "data", 12: "dataCount", 13: "tag"]

    /// Section sizes, counts and import/export names. Function bodies are not decoded.
    static func layout(_ data: Data, nameLimit: Int = 200) -> String? {
        guard data.starts(with: [0, 97, 115, 109, 1, 0, 0, 0]) else { return nil }
        var input = Reader(bytes: data.dropFirst(8))
        var rows = ["Function bodies not decoded: outside the supported subset.", "bytes = \(data.count)"]
        var names = [String]()
        var truncated = 0
        let kinds = ["func", "table", "memory", "global", "tag"]
        while let id = input.bytes.popFirst() {
            let offset = data.count - input.bytes.count - 1
            guard var section = input.chunk() else { return nil }
            let size = section.bytes.count
            if id == 0 {
                guard let name = section.name() else { return nil }
                rows.append("custom \"\(name)\" offset=\(offset) bytes=\(size)")
                continue
            }
            guard let label = sectionNames[Int(id)] else { return nil }
            var row = "\(label) offset=\(offset) bytes=\(size)"
            if id != 8, let count = section.number() {
                row += " count=\(count)"
                if id == 2 || id == 7 {
                    for _ in 0..<count {
                        guard let first = section.name() else { return nil }
                        var entry = first
                        if id == 2 { guard let field = section.name() else { return nil }; entry += "." + field }
                        guard let kind = section.bytes.popFirst() else { return nil }
                        let kindName = Int(kind) < kinds.count ? kinds[Int(kind)] : "kind\(kind)"
                        guard section.skipDescriptor(kind, imported: id == 2) else { return nil }
                        if names.count < nameLimit { names.append("\(label) \(kindName) \(entry)") } else { truncated += 1 }
                    }
                }
            }
            rows.append(row)
        }
        rows += names
        if truncated > 0 { rows.append("… \(truncated) more names not shown") }
        return rows.joined(separator: "\n")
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

        mutating func name() -> String? {
            guard let part = chunk() else { return nil }
            return String(decoding: part.bytes, as: UTF8.self)
        }

        /// Export entries hold an index; imports hold the type of the imported kind.
        mutating func skipDescriptor(_ kind: UInt8, imported: Bool) -> Bool {
            guard imported, kind != 0 else { return number() != nil }
            func limits() -> Bool {
                guard let flags = bytes.popFirst(), number() != nil else { return false }
                return flags & 1 == 0 || number() != nil
            }
            switch kind {
            case 1: return bytes.popFirst() != nil && limits()
            case 2: return limits()
            case 3: return bytes.popFirst() != nil && bytes.popFirst() != nil
            case 4: return bytes.popFirst() != nil && number() != nil
            default: return false
            }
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
