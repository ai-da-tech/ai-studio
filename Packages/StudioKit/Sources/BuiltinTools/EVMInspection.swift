import Foundation

/// Offline EVM bytecode disassembly. Nothing is executed and no chain is contacted.
enum EVMInspection {
    static let maxCode = 1024 * 1024
    static let maxRows = 5000

    static func inspect(_ file: FileHandle) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let size = try file.seekToEnd()
        guard size > 0, size <= UInt64(maxCode * 2 + 4096) else { throw invalid }
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: Int(size)), data.count == size else { throw invalid }
        let (code, encoding) = try decode(data)
        return try report(code, encoding: encoding)
    }

    /// Accept hex text (optional 0x, whitespace) or raw bytes.
    static func decode(_ data: Data) throws -> ([UInt8], String) {
        let invalid = CocoaError(.fileReadCorruptFile)
        var text = data.filter { !" \t\r\n".utf8.contains($0) }
        if text.starts(with: Array("0x".utf8)) || text.starts(with: Array("0X".utf8)) { text = text.dropFirst(2) }
        func nibble(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: byte - 48
            case 97...102: byte - 87
            case 65...70: byte - 55
            default: nil
            }
        }
        if !text.isEmpty, text.allSatisfy({ nibble($0) != nil }) {
            guard text.count % 2 == 0, text.count / 2 <= maxCode else { throw invalid }
            var bytes = [UInt8]()
            bytes.reserveCapacity(text.count / 2)
            var index = text.startIndex
            while index < text.endIndex {
                bytes.append(nibble(text[index])! << 4 | nibble(text[text.index(after: index)])!)
                index = text.index(index, offsetBy: 2)
            }
            return (bytes, "hex")
        }
        guard data.count <= maxCode else { throw invalid }
        return ([UInt8](data), "binary")
    }

    static func report(_ code: [UInt8], encoding: String) throws -> ArtifactInspection {
        guard !code.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        if code.starts(with: [0xEF, 0x00]) {
            let version = code.count > 2 ? "\(code[2])" : "missing"
            return ArtifactInspection(format: "EVM bytecode", groups: [.init(key: "header", rows: [
                "encoding = \(encoding)", "bytes = \(code.count)", "container = EOF", "eofVersion = \(version)",
                "scope = EOF sections are not decoded"])], incomplete: true)
        }
        let metadata = Self.metadata(code)
        let end = code.count - (metadata?.length ?? 0)
        var rows = [String](), selectors = [String](), seen = Set<String>()
        var counts = [String: Int](), jumpDests = 0, unknown = 0, instructions = 0
        var truncatedPush = false
        var recent = [(name: String, push: [UInt8])]()
        var pc = 0
        while pc < end {
            if pc % 4096 == 0 { try Task.checkCancellation() }
            let op = code[pc]
            let name = opcode(op)
            var push = [UInt8]()
            var width = 0
            if (0x60...0x7f).contains(op) {
                width = Int(op) - 0x5f
                let stop = min(pc + 1 + width, end)
                push = Array(code[(pc + 1)..<stop])
                if push.count < width { truncatedPush = true }
            }
            instructions += 1
            if let name { counts[name, default: 0] += 1 } else { unknown += 1 }
            if op == 0x5b { jumpDests += 1 }
            if rows.count < maxRows {
                let hex = push.isEmpty ? "" : " 0x" + push.map { String(format: "%02x", $0) }.joined()
                rows.append(String(format: "0x%04x ", pc) + (name ?? String(format: "INVALID(0x%02x)", op)) + hex)
            }
            // Solidity and Vyper dispatchers compare the selector with PUSH4 then EQ.
            recent.append((name ?? "", push))
            if recent.count > 3 { recent.removeFirst() }
            if name == "EQ", recent.count >= 2, recent[recent.count - 2].name == "PUSH4" {
                let selector = "0x" + recent[recent.count - 2].push.map { String(format: "%02x", $0) }.joined()
                if selectors.count < 1000, seen.insert(selector).inserted { selectors.append(selector) }
            }
            pc += 1 + width
        }
        var facts = ["encoding = \(encoding)", "bytes = \(code.count)", "codeBytes = \(end)",
                     "instructions = \(instructions)", "jumpDests = \(jumpDests)", "unknownOpcodes = \(unknown)",
                     "truncatedPush = \(truncatedPush)", "selectors = \(selectors.count)",
                     "scope = static disassembly; selectors are PUSH4/EQ candidates, not an ABI"]
        let notable = ["CREATE", "CREATE2", "DELEGATECALL", "CALLCODE", "SELFDESTRUCT", "CALL", "STATICCALL",
                       "SSTORE", "TSTORE", "LOG0", "LOG1", "LOG2", "LOG3", "LOG4", "PUSH0"]
        let features = notable.compactMap { name in counts[name].map { "\(name) = \($0)" } }
        var groups: [ArtifactInspection.Group] = []
        if let metadata {
            facts.append("metadataBytes = \(metadata.length)")
            groups.append(.init(key: "metadata", rows: metadata.rows))
        }
        groups.insert(.init(key: "header", rows: facts), at: 0)
        groups += [.init(key: "features", rows: features), .init(key: "selectors", rows: selectors),
                   .init(key: "instructions", rows: rows)]
        return ArtifactInspection(format: "EVM bytecode", groups: groups, incomplete: instructions > maxRows)
    }

    /// Solidity and Vyper append a CBOR map followed by its two-byte big-endian length.
    static func metadata(_ code: [UInt8]) -> (length: Int, rows: [String])? {
        guard code.count >= 4 else { return nil }
        let length = Int(code[code.count - 2]) << 8 | Int(code[code.count - 1])
        guard length >= 1, length + 2 <= code.count - 1 else { return nil }
        var reader = CBOR(bytes: Array(code[(code.count - 2 - length)..<(code.count - 2)]))
        guard let (major, count) = reader.head(), major == 5, (1...16).contains(count) else { return nil }
        var rows = [String]()
        for _ in 0..<count {
            guard let key = reader.text(), key.utf8.count <= 32, let value = reader.value(key: key) else { return nil }
            rows.append("\(key) = \(value)")
        }
        guard reader.index == reader.bytes.count else { return nil }
        return (length + 2, rows)
    }

    struct CBOR {
        let bytes: [UInt8]
        var index = 0

        mutating func head() -> (UInt8, Int)? {
            guard index < bytes.count else { return nil }
            let first = bytes[index]
            index += 1
            let info = first & 31
            var value = Int(info)
            if info >= 24 {
                guard info <= 27 else { return nil }
                let width = 1 << Int(info - 24)
                guard index + width <= bytes.count, width <= 4 else { return nil }
                value = bytes[index..<(index + width)].reduce(0) { $0 << 8 | Int($1) }
                index += width
            }
            return (first >> 5, value)
        }

        mutating func text() -> String? {
            guard let (major, count) = head(), major == 3, index + count <= bytes.count else { return nil }
            defer { index += count }
            return String(bytes: bytes[index..<(index + count)], encoding: .utf8)
        }

        mutating func value(key: String) -> String? {
            guard let (major, count) = head() else { return nil }
            switch major {
            case 2, 3:
                guard count <= 256, index + count <= bytes.count else { return nil }
                let raw = bytes[index..<(index + count)]
                index += count
                if major == 3 { return String(bytes: raw, encoding: .utf8)?.debugDescription }
                if key == "solc", count == 3 { return raw.map(String.init).joined(separator: ".") }
                return "0x" + raw.map { String(format: "%02x", $0) }.joined()
            case 0: return "\(count)"
            case 7 where count == 20 || count == 21: return count == 21 ? "true" : "false"
            default: return nil
            }
        }
    }

    static func opcode(_ op: UInt8) -> String? {
        switch op {
        case 0x60...0x7f: return "PUSH\(op - 0x5f)"
        case 0x80...0x8f: return "DUP\(op - 0x7f)"
        case 0x90...0x9f: return "SWAP\(op - 0x8f)"
        case 0xa0...0xa4: return "LOG\(op - 0xa0)"
        default: return table[op]
        }
    }

    static let table: [UInt8: String] = [
        0x00: "STOP", 0x01: "ADD", 0x02: "MUL", 0x03: "SUB", 0x04: "DIV", 0x05: "SDIV", 0x06: "MOD", 0x07: "SMOD",
        0x08: "ADDMOD", 0x09: "MULMOD", 0x0a: "EXP", 0x0b: "SIGNEXTEND",
        0x10: "LT", 0x11: "GT", 0x12: "SLT", 0x13: "SGT", 0x14: "EQ", 0x15: "ISZERO", 0x16: "AND", 0x17: "OR",
        0x18: "XOR", 0x19: "NOT", 0x1a: "BYTE", 0x1b: "SHL", 0x1c: "SHR", 0x1d: "SAR", 0x20: "KECCAK256",
        0x30: "ADDRESS", 0x31: "BALANCE", 0x32: "ORIGIN", 0x33: "CALLER", 0x34: "CALLVALUE", 0x35: "CALLDATALOAD",
        0x36: "CALLDATASIZE", 0x37: "CALLDATACOPY", 0x38: "CODESIZE", 0x39: "CODECOPY", 0x3a: "GASPRICE",
        0x3b: "EXTCODESIZE", 0x3c: "EXTCODECOPY", 0x3d: "RETURNDATASIZE", 0x3e: "RETURNDATACOPY", 0x3f: "EXTCODEHASH",
        0x40: "BLOCKHASH", 0x41: "COINBASE", 0x42: "TIMESTAMP", 0x43: "NUMBER", 0x44: "PREVRANDAO", 0x45: "GASLIMIT",
        0x46: "CHAINID", 0x47: "SELFBALANCE", 0x48: "BASEFEE", 0x49: "BLOBHASH", 0x4a: "BLOBBASEFEE",
        0x50: "POP", 0x51: "MLOAD", 0x52: "MSTORE", 0x53: "MSTORE8", 0x54: "SLOAD", 0x55: "SSTORE", 0x56: "JUMP",
        0x57: "JUMPI", 0x58: "PC", 0x59: "MSIZE", 0x5a: "GAS", 0x5b: "JUMPDEST", 0x5c: "TLOAD", 0x5d: "TSTORE",
        0x5e: "MCOPY", 0x5f: "PUSH0",
        0xf0: "CREATE", 0xf1: "CALL", 0xf2: "CALLCODE", 0xf3: "RETURN", 0xf4: "DELEGATECALL", 0xf5: "CREATE2",
        0xfa: "STATICCALL", 0xfd: "REVERT", 0xfe: "INVALID", 0xff: "SELFDESTRUCT",
    ]
}
