import Foundation

extension AppMachO.Symbol {
    // AT&T syntax, integer arguments in Darwin's x86-64 calling convention.
    static func intel(_ listing: String, name: String, address: UInt64) -> String? {
        let lines = listing.split(separator: "\n")
        guard let start = lines.firstIndex(of: Substring(name + ":")) else { return nil }
        let wide = ["%rdi", "%rsi", "%rdx", "%rcx", "%r8", "%r9"]
        let narrow = ["%edi", "%esi", "%edx", "%ecx", "%r8d", "%r9d"]
        var body = [String]()
        var previous: UInt64?
        var frame = false
        var restored = false
        var width: Character?
        for line in lines.dropFirst(start + 1).prefix(65) {
            let parts = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard parts.count >= 2, let pc = UInt64(parts[0], radix: 16),
                  previous.map({ pc > $0 && pc - $0 <= 15 }) ?? (pc == address) else { return nil }
            previous = pc
            if parts[1] == "retq", parts.count == 2, !body.isEmpty, frame == restored {
                return (body + ["return v\(body.count - 1);"]).joined(separator: "\n")
            }
            guard parts.count == 3, !restored else { return nil }
            let args = parts[2].filter { !$0.isWhitespace }
            if parts[1] == "pushq", pc == address, args == "%rbp" { frame = true; continue }
            if frame && body.isEmpty && parts[1] == "movq" && args == "%rsp,%rbp" { continue }
            if frame && parts[1] == "popq" && args == "%rbp" { restored = true; continue }
            guard let suffix = parts[1].last, suffix == "l" || suffix == "q", width == nil || suffix == width else { return nil }
            width = suffix
            let dest = suffix == "l" ? "%eax" : "%rax"
            guard args.hasSuffix("," + dest) else { return nil }
            let src = String(args.dropLast(dest.count + 1))
            let op = parts[1].dropLast()
            let expression: String
            if op == "lea", src.first == "(", src.last == ")" {
                let pair = src.dropFirst().dropLast().split(separator: ",", omittingEmptySubsequences: false)
                guard pair.count == 2, let a = wide.firstIndex(of: String(pair[0])), let b = wide.firstIndex(of: String(pair[1])) else { return nil }
                expression = "arg\(a) + arg\(b)"
            } else if op == "xor", src == dest {
                expression = "0"
            } else {
                let value: String
                if let i = (suffix == "l" ? narrow : wide).firstIndex(of: src) {
                    value = "arg\(i)"
                } else if src.hasPrefix("$0x"), UInt64(src.dropFirst(3), radix: 16) != nil {
                    value = String(src.dropFirst()) + "U"
                } else { return nil }
                if op == "mov" { expression = value }
                else {
                    let ops = ["add": "+", "sub": "-", "imul": "*", "and": "&", "or": "|", "xor": "^"]
                    guard !body.isEmpty, let symbol = ops[String(op)] else { return nil }
                    expression = "v\(body.count - 1) \(symbol) \(value)"
                }
            }
            let type = suffix == "l" ? "uint32_t" : "uint64_t"
            body.append("\(type) v\(body.count) = \(expression);")
        }
        return nil
    }
}
