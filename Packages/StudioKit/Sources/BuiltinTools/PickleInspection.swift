import Foundation

/// Walk opcode boundaries only. Never import globals, invoke reducers or instantiate objects.
enum PickleInspection {
    static func inspect(_ data: Data, format: String = "Pickle", storageCount: Int? = nil) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        var cursor = 0, instructions = 0, reducers = 0, unresolved = 0
        var references = [String](), literals = [String]()
        // Unknown objects still occupy slots and affect the next MEMOIZE index.
        var memo = [UInt64: String?]()
        var memoLimited = false
        func remember(_ index: UInt64) {
            guard !memoLimited else { return }
            if memo.count >= 65_536, memo.index(forKey: index) == nil {
                memoLimited = true
                memo.removeAll()
                return
            }
            memo.updateValue(literals.last, forKey: index)
        }
        func push(_ value: String?) {
            guard let value else {
                literals.removeAll()
                return
            }
            if literals.count == 2 { literals.removeFirst() }
            literals.append(value)
        }
        var version: UInt8?
        var frameEnd: Int?
        var stopped = false
        func take(_ length: UInt64) throws -> Range<Int> {
            guard length <= (frameEnd ?? data.count) - cursor else { throw invalid }
            let end = cursor + Int(length)
            defer { cursor = end }
            return cursor..<end
        }
        func number(_ width: UInt64) throws -> UInt64 {
            let range = try take(width)
            return data[range].reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        func line() throws -> String {
            guard let end = data[cursor..<(frameEnd ?? data.count)].firstIndex(of: 10),
                  end - cursor <= 65536 else { throw invalid }
            defer { cursor = end + 1 }
            return String(decoding: data[cursor..<end], as: UTF8.self)
        }
        func memoIndex(_ opcode: UInt8) throws -> UInt64 {
            switch opcode {
            case 0x67, 0x70:
                guard let index = UInt64(try line()) else { throw invalid }
                return index
            case 0x68, 0x71: return try number(1)
            default: return try number(4)
            }
        }
        func record(_ module: String, _ symbol: String) {
            if references.count < 256 {
                references.append(module.debugDescription + "." + symbol.debugDescription)
            } else { unresolved += 1 }
        }
        while cursor < data.count {
            if instructions % 1024 == 0 { try Task.checkCancellation() }
            if frameEnd == cursor { frameEnd = nil }
            let opcode = data[cursor]
            cursor += 1
            instructions += 1
            switch opcode {
            case 0x2e: // STOP
                guard frameEnd == nil || frameEnd == cursor else { throw invalid }
                stopped = true
            case 0x80:
                guard instructions == 1 else { throw invalid }
                version = UInt8(try number(1))
                guard let version, version <= 5 else { throw CocoaError(.fileReadUnsupportedScheme) }
            case 0x95:
                guard frameEnd == nil else { throw invalid }
                let length = try number(8)
                guard length <= data.count - cursor else { throw invalid }
                frameEnd = cursor + Int(length)
                continue
            case 0x63, 0x69: try record(line(), line()) // GLOBAL, INST
            case 0x93: // Only resolve two known adjacent string operands.
                if literals.count == 2 { record(literals[0], literals[1]) } else { unresolved += 1 }
            case 0x58, 0x8c, 0x8d:
                let width: UInt64 = opcode == 0x58 ? 4 : (opcode == 0x8c ? 1 : 8)
                let range = try take(number(width))
                push(range.count <= 4096 ? String(data: data[range], encoding: .utf8) : nil)
                continue
            case 0x94: // MEMOIZE
                remember(UInt64(memo.count))
                continue
            case 0x70, 0x71, 0x72: // PUT, BINPUT, LONG_BINPUT
                remember(try memoIndex(opcode))
                continue
            case 0x67, 0x68, 0x6a: // GET, BINGET, LONG_BINGET
                let index = try memoIndex(opcode)
                push(memo[index] ?? nil)
                continue
            case 0x32: // DUP
                push(literals.last)
                continue
            case 0x30: // POP
                _ = literals.popLast()
                continue
            case 0x52: reducers += 1
            case 0x46, 0x49, 0x4c, 0x50, 0x53, 0x56: _ = try line()
            case 0x4b: _ = try take(1)
            case 0x4d: _ = try take(2)
            case 0x4a: _ = try take(4)
            case 0x47: _ = try take(8)
            case 0x43, 0x55, 0x8a: _ = try take(number(1))
            case 0x42, 0x54, 0x8b: _ = try take(number(4))
            case 0x8e, 0x96: _ = try take(number(8))
            case 0x82...0x84:
                _ = try take(UInt64(1 << (opcode - 0x82)))
                unresolved += 1
            case 0x28, 0x29, 0x31, 0x4e, 0x51, 0x5d, 0x61, 0x62, 0x64, 0x65,
                 0x6c, 0x6f, 0x73...0x75, 0x7d, 0x81, 0x85...0x89, 0x8f...0x92, 0x97, 0x98: break
            default: throw invalid
            }
            if stopped { break }
            literals.removeAll()
        }
        guard stopped else { throw invalid }
        var facts = ["protocol = " + (version.map { String($0) } ?? "undeclared"),
                     "instructions = \(instructions)", "reducers = \(reducers)",
                     "unresolvedOrOmitted = \(unresolved)", "trailingBytes = \(data.count - cursor)"]
        if memoLimited { facts.append("memoLimit = 65536") }
        if let storageCount { facts.append("storageEntries = \(storageCount)") }
        return ArtifactInspection(format: format, groups: [
            .init(key: "header", rows: facts), .init(key: "pickleGlobals", rows: references)
        ], incomplete: memoLimited || unresolved > 0 || data.count != cursor)
    }
}
