import Foundation

extension AppMachO.Symbol {
    public var functionName: String? {
        let parts = entry.split(whereSeparator: \.isWhitespace)
        guard ["arm64", "x86_64"].contains(architecture), parts.count == 4, UInt64(parts[0], radix: 16) != nil,
              parts[1] == "(__TEXT,__text)", parts[2] == "external", parts[3].hasPrefix("_") else { return nil }
        return String(parts[3])
    }

    public func pseudocode(in app: URL) async throws -> String? {
        guard let name = functionName, let address = entry.split(separator: " ").first.flatMap({ UInt64($0, radix: 16) }) else { return nil }
        let path = try AppInspection.executableURL(app).path
        let result = try await ProcessRunner.run("/usr/bin/otool", ["-arch", architecture, "-tvV", "-p", name, path],
                                                 timeout: .seconds(15), limit: 128_000)
        guard result.status == 0, !result.timedOut else { throw CocoaError(.fileReadUnknown) }
        if architecture == "x86_64" { return Self.intel(result.output, name: name, address: address) }
        return Self.translate(result.output, name: name, address: address)
    }

    // Only straight-line operations of a single width. Each assignment gets its own
    // temporary so register reuse preserves the old value without expanding expressions.
    static func translate(_ listing: String, name: String, address: UInt64) -> String? {
        let lines = listing.split(separator: "\n")
        guard let start = lines.firstIndex(of: Substring(name + ":")) else { return nil }
        let instructions = lines.dropFirst(start + 1).prefix(65)
        if let result = straightLine(instructions, address: address) { return result }
        return controlFlow(instructions, address: address)
    }

    private static func straightLine(_ instructions: ArraySlice<Substring>, address: UInt64) -> String? {
        var values = [String: String]()
        var width: Character?
        var body = [String]()
        var next = address
        for line in instructions {
            let tokens = line.split { $0 == "," || $0.isWhitespace }.map(String.init)
            guard tokens.count >= 2, UInt64(tokens[0], radix: 16) == next, next <= UInt64.max - 4 else { return nil }
            next += 4
            if tokens[1] == "ret", tokens.count == 2, let width, let value = values[String(width) + "0"] {
                return (body + ["return " + value + ";"]).joined(separator: "\n")
            }
            guard tokens.count >= 4, let prefix = tokens[2].first, prefix == "w" || prefix == "x",
                  width == nil || width == prefix, let index = Int(tokens[2].dropFirst()), (0...30).contains(index) else { return nil }
            width = prefix
            let type = prefix == "w" ? "uint32_t" : "uint64_t"
            func operand(_ token: String) -> String? {
                if token == String(prefix) + "zr" { return "0" }
                if token.hasPrefix("#0x"), UInt64(token.dropFirst(3), radix: 16) != nil { return String(token.dropFirst()) + "U" }
                if token.hasPrefix("#"), Int64(token.dropFirst()) != nil { return String(token.dropFirst()) }
                guard token.first == prefix else { return nil }
                if let value = values[token] { return value }
                guard let arg = Int(token.dropFirst()), (0...7).contains(arg) else { return nil }
                return "arg" + String(arg)
            }
            guard let lhs = operand(tokens[3]) else { return nil }
            let expression: String
            if tokens[1] == "mov", tokens.count == 4 {
                expression = lhs
            } else if ["neg", "mvn"].contains(tokens[1]), tokens.count == 4, tokens[3].first == prefix {
                expression = (tokens[1] == "neg" ? "0U - " : "~") + lhs
            } else if tokens[1] == "udiv", tokens.count == 5, tokens[3].first == prefix,
                      tokens[4].first == prefix, let rhs = operand(tokens[4]) {
                expression = rhs == "0" ? "0" : "\(rhs) == 0 ? 0 : \(lhs) / \(rhs)"
            } else if ["madd", "msub"].contains(tokens[1]), tokens.count == 6,
                      tokens[3...5].allSatisfy({ $0.first == prefix }),
                      let rhs = operand(tokens[4]), let accumulator = operand(tokens[5]) {
                expression = accumulator + (tokens[1] == "madd" ? " + " : " - ") + lhs + " * " + rhs
            } else {
                let operations = ["add": "+", "sub": "-", "mul": "*", "and": "&", "orr": "|", "eor": "^"]
                guard tokens.count == 5, let op = operations[tokens[1]], let rhs = operand(tokens[4]) else { return nil }
                expression = lhs + " " + op + " " + rhs
            }
            let variable = "v" + String(body.count)
            body.append(type + " " + variable + " = " + expression + ";")
            values[tokens[2]] = variable
        }
        return nil
    }
}

extension AppMachO.Symbol {
    // Mutable architectural registers preserve loop-carried values and joins.
    // W writes zero-extend into the corresponding X register.
    private static func controlFlow(_ instructions: ArraySlice<Substring>, address: UInt64) -> String? {
        var body = [String]()
        var edges = [(from: Int, to: Int, condition: String)]()
        var targets = Set<UInt64>()
        var width: Character?
        var hasFlags = false
        var extended = false
        var frame = false
        var restored = false
        func register(_ token: String) -> Bool {
            guard token.first == "w" || token.first == "x", let n = Int(token.dropFirst()) else { return false }
            return (0...30).contains(n)
        }
        func immediate(_ token: String) -> String? {
            guard token.hasPrefix("#") else { return nil }
            let value = token.dropFirst()
            guard Int64(value) != nil || (value.hasPrefix("0x") && UInt64(value.dropFirst(2), radix: 16) != nil) else { return nil }
            return String(value)
        }
        let comparisons = ["b.eq": "==", "b.ne": "!=", "b.lt": "<", "b.le": "<=", "b.gt": ">", "b.ge": ">="]
        let operations = ["add": "+", "sub": "-", "subs": "-", "mul": "*", "and": "&", "orr": "|", "eor": "^"]
        for (index, line) in instructions.enumerated() {
            let t = line.split { $0 == "," || $0.isWhitespace }.map(String.init)
            let (pc, overflow) = address.addingReportingOverflow(UInt64(index * 4))
            guard !overflow, t.count >= 2, UInt64(t[0], radix: 16) == pc else { return nil }
            let op = t[1]
            if op == "ret", t.count == 2 {
                guard frame == restored, let width else { return nil }
                body.append("return \(width)0;")
                if targets.contains(where: { $0 > pc }) { continue }
                guard extended else { return nil }
                if let structured = structured(body, edges) { return structured }
                return body.enumerated().map { i, statement in
                    let location = address + UInt64(i * 4)
                    return (targets.contains(location) ? "L\(String(location, radix: 16)):\n" : "") + statement
                }.joined(separator: "\n")
            }
            guard !restored else { return nil }
            if index == 0, t.dropFirst() == ["stp", "x29", "x30", "[sp", "#-0x10]!"] {
                frame = true
                body.append("push_pair(x29, x30);")
                continue
            }
            if frame, index == 1, t.dropFirst() == ["mov", "x29", "sp"] {
                body.append("x29 = sp;")
                continue
            }
            if frame, t.dropFirst() == ["ldp", "x29", "x30", "[sp]", "#0x10"] {
                restored = true
                body.append("pop_pair(x29, x30);")
                continue
            }
            if frame, op == "bl", t.count == 3, t[2].hasPrefix("_"),
               t[2].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                body.append("x0 = \(t[2])(/* ABI arguments */);")
                hasFlags = false
                extended = true
                continue
            }
            if op == "b" || comparisons[op] != nil || op == "cbz" || op == "cbnz" {
                let zeroTest = op == "cbz" || op == "cbnz"
                guard t.count == (zeroTest ? 4 : 3), let token = t.last, token.hasPrefix("0x"),
                      let target = UInt64(token.dropFirst(2), radix: 16), target >= address,
                      target - address < 65 * 4, (target - address).isMultiple(of: 4) else { return nil }
                var condition = ""
                if zeroTest {
                    guard register(t[2]) else { return nil }
                    condition = "\(t[2]) \(op == "cbz" ? "==" : "!=") 0"
                } else if let comparison = comparisons[op] {
                    guard hasFlags else { return nil }
                    condition = "cmp \(comparison) 0"
                }
                edges.append((index, Int((target - address) / 4), condition))
                if !condition.isEmpty { condition = "if (\(condition)) " }
                targets.insert(target)
                body.append(condition + "goto L\(String(target, radix: 16));")
                extended = true
                continue
            }
            guard t.count >= 4, register(t[2]), let prefix = t[2].first else { return nil }
            let dest = t[2]
            let bits = prefix == "w" ? 32 : 64
            func operand(_ token: String) -> String? {
                if token == "\(prefix)zr" { return "0" }
                return register(token) && token.first == prefix ? token : immediate(token)
            }
            if op == "ldr" || op == "str" {
                guard (4...5).contains(t.count), t[3].hasPrefix("["), t.last?.hasSuffix("]") == true else { return nil }
                let base = String(t[3].dropFirst().dropLast(t.count == 4 ? 1 : 0))
                guard base == "sp" || (base.first == "x" && register(base)) else { return nil }
                var pointer = base
                if t.count == 5 {
                    guard let offset = immediate(String(t[4].dropLast())) else { return nil }
                    pointer += " + " + offset
                }
                let memory = "*(uint\(bits)_t *)(\(pointer))"
                body.append(op == "ldr" ? "\(dest) = \(memory);" : "\(memory) = \(dest);")
                extended = true
            } else if (op == "lsl" || op == "lsr"), t.count == 5, let value = operand(t[3]),
                      let amount = immediate(t[4]),
                      let shift = amount.hasPrefix("0x") ? Int(amount.dropFirst(2), radix: 16) : Int(amount),
                      (0..<bits).contains(shift) {
                body.append("\(dest) = \(value) \(op == "lsl" ? "<<" : ">>") \(shift);")
                extended = true
            } else if (op == "madd" || op == "msub"), t.count == 6,
                      t[3...5].allSatisfy({ $0.first == prefix }),
                      let a = operand(t[3]), let b = operand(t[4]), let c = operand(t[5]) {
                body.append("\(dest) = \(c) \(op == "madd" ? "+" : "-") \(a) * \(b);")
            } else if op == "cmp", t.count == 4, let rhs = operand(t[3]) {
                body.append("cmp = signed_compare\(bits)(\(dest), \(rhs));")
                hasFlags = true
                continue
            } else if op == "mov", t.count == 4, let value = operand(t[3]) {
                body.append("\(dest) = \(value);")
            } else if t.count == 5, let operation = operations[op], let a = operand(t[3]), let b = operand(t[4]) {
                let flags = op == "subs" ? "cmp = signed_compare\(bits)(\(a), \(b)); " : ""
                if op == "subs" { hasFlags = true }
                body.append("\(flags)\(dest) = \(a) \(operation) \(b);")
            } else { return nil }
            if op != "str", dest == "\(prefix)0" {
                guard width == nil || width == prefix else { return nil }
                width = prefix
            }
        }
        return nil
    }
}

extension AppMachO.Symbol {
    // Only fold isolated regions. Additional incoming edges require the original labels.
    private static func structured(_ body: [String], _ edges: [(from: Int, to: Int, condition: String)]) -> String? {
        guard let first = edges.first, !first.condition.isEmpty else { return nil }
        func block(_ lines: ArraySlice<String>) -> [String] {
            lines.map { "    " + $0 }
        }
        let start = first.from
        let end = first.to
        var output = Array(body[..<start])
        // Split a forward guard only if neither side jumps across its boundary.
        if edges.count > 1, end > start + 1, edges.dropFirst().allSatisfy({ edge in
            edge.from < end ? (edge.to > start && edge.to <= end) : edge.to >= end
        }) {
            func region(_ range: Range<Int>) -> [String]? {
                let local = edges.filter { range.contains($0.from) }.map {
                    (from: $0.from - range.lowerBound, to: $0.to - range.lowerBound, condition: $0.condition)
                }
                let lines = Array(body[range])
                if local.isEmpty { return lines }
                return structured(lines, local)?.components(separatedBy: "\n")
            }
            guard let inner = region((start + 1)..<end), let tail = region(end..<body.count) else { return nil }
            output.append("if (!(\(first.condition))) {")
            output += block(inner[...])
            output.append("}")
            output += tail
        } else if edges.count == 1, end <= start, !first.condition.hasPrefix("cmp ") || body[end...start].contains(where: { $0.hasPrefix("cmp =") }) {
            output = Array(body[..<end])
            output.append("do {")
            output += block(body[end..<start])
            output.append("} while (\(first.condition));")
            output += body[(start + 1)...]
        } else if end > start + 1 {
            let test = "!(\(first.condition))"
            if edges.count == 1 {
                output.append("if (\(test)) {")
                output += block(body[(start + 1)..<end])
            } else if edges.count == 2, edges[1].from == end - 1, edges[1].condition.isEmpty {
                let jump = edges[1].to
                if jump == start {
                    var inner = body[(start + 1)..<(end - 1)]
                    let counter = String(first.condition.prefix(while: { $0 != " " }))
                    if first.condition == "\(counter) == 0", counter != "cmp",
                       let step = inner.last, ["1", "0x1"].contains(where: { step == "\(counter) = \(counter) - \($0);" }) {
                        output.append("for (; \(counter) != 0; --\(counter)) {")
                        inner = inner.dropLast()
                    } else {
                        output.append("while (\(test)) {")
                    }
                    output += block(inner)
                } else if jump > end {
                    output.append("if (\(test)) {")
                    output += block(body[(start + 1)..<(end - 1)])
                    output.append("} else {")
                    output += block(body[end..<jump])
                    output.append("}")
                    output += body[jump...]
                    return output.joined(separator: "\n")
                } else { return nil }
            } else { return nil }
            output.append("}")
            output += body[end...]
        } else { return nil }
        return output.joined(separator: "\n")
    }
}
