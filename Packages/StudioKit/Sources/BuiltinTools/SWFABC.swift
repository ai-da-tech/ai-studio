import Foundation

/// A bounded reader for the constant pools, method signatures and bodies in AVM2 ABC 46.16.
/// Data slices retain the movie's indices. Never consume bytes from the next tag.
struct SWFABC {
    private var bytes: Data
    private var work: Int
    private let invalid = CocoaError(.fileReadCorruptFile)

    init(_ bytes: Data, budget: Int) {
        self.bytes = bytes
        work = budget
    }

    private mutating func take(_ count: Int) throws -> Data {
        guard count <= bytes.count else { throw invalid }
        let value = bytes.prefix(count)
        bytes = bytes.dropFirst(count)
        return value
    }

    private mutating func byte() throws -> Int {
        guard work > 0 else { throw CocoaError(.fileReadTooLarge) }
        work -= 1
        guard let value = bytes.popFirst() else { throw invalid }
        return Int(value)
    }

    private mutating func number(maximum: Int = 0x3fff_ffff) throws -> Int {
        var value = 0
        for shift in stride(from: 0, through: 28, by: 7) {
            let part = try byte()
            value |= (part & 127) << shift
            if part < 128 {
                guard value <= maximum else { throw invalid }
                return value
            }
        }
        throw invalid
    }

    private mutating func poolSize() throws -> Int {
        max(0, try number() - 1) // Index zero is implicit, even for an empty pool.
    }

    private struct Symbols {
        var strings = [Int: String]()
        var namespaces = [Int: Int]()
        var references = [Int: (namespace: Int?, name: Int)]()
        var classes = [Int: Int]()

        func label(_ index: Int) -> String? {
            guard let ref = references[index], let name = strings[ref.name], name.utf8.count <= 256 else { return nil }
            if let ns = ref.namespace, let key = namespaces[ns], let package = strings[key],
               package.utf8.count <= 256 {
                return package + "::" + name
            }
            return name
        }

        func annotation(_ opcode: Int, _ index: Int) -> String {
            switch opcode {
            case 0x04, 0x05, 0x45, 0x46, 0x4a, 0x4c, 0x4e, 0x4f, 0x59, 0x5d, 0x5e, 0x5f,
                 0x60, 0x61, 0x66, 0x68, 0x6a, 0x80, 0x86, 0xb2:
                if let name = label(index) { return " name=" + name }
            case 0x58:
                if let key = classes[index], let name = label(key) { return " class=" + name }
            case 0x2c:
                if let value = strings[index], value.utf8.count <= 256 { return " value=" + value }
            default: break
            }
            return ""
        }
    }

    mutating func summary(budget: inout Int, textBudget: inout Int) -> String {
        defer { budget = work }
        guard bytes.count >= 4 else { return " abcHeader=truncated" }
        let version = Array(bytes.prefix(4))
        bytes = bytes.dropFirst(4)
        let minor = Int(version[0]) + 256 * Int(version[1])
        let major = Int(version[2]) + 256 * Int(version[3])
        var result = " abcVersion=\(major).\(minor)"
        guard major == 46, minor == 16 else { return result + " abcTables=unsupported" }
        do {
            for _ in 0..<2 {
                let count = try poolSize()
                for _ in 0..<count { _ = try number(maximum: 0xffff_ffff) }
            }
            let doubles = try poolSize()
            _ = try take(doubles * 8)
            let strings = try poolSize()
            result += " abcStrings=\(strings)"
            var symbols = Symbols()
            for index in 0..<strings {
                let size = try number()
                let data = try take(size)
                guard size > 0, size <= min(4096, textBudget), symbols.strings.count < 1024 else { continue }
                guard let name = String(data: data, encoding: .utf8) else { throw invalid }
                textBudget -= size
                symbols.strings[index + 1] = name.debugDescription
                if symbols.strings.count <= 16 { result += " string[\(index + 1)]=\(name.debugDescription)" }
            }
            let namespaces = try poolSize()
            for index in 0..<namespaces {
                _ = try byte()
                let key = try number()
                guard key <= strings else { throw invalid }
                if index < 1024 { symbols.namespaces[index + 1] = key }
            }
            let sets = try poolSize()
            for _ in 0..<sets {
                let count = try number()
                for _ in 0..<count { _ = try number() }
            }
            let multinames = try poolSize()
            for index in 0..<multinames {
                switch try byte() {
                case 7, 13:
                    let ns = try number(), key = try number()
                    if index < 4096 { symbols.references[index + 1] = (ns, key) }
                case 9, 14:
                    let key = try number()
                    _ = try number()
                    if index < 4096 { symbols.references[index + 1] = (nil, key) }
                case 15, 16:
                    let key = try number()
                    if index < 4096 { symbols.references[index + 1] = (nil, key) }
                case 27, 28:
                    _ = try number()
                case 17, 18: break
                case 29:
                    _ = try number()
                    let count = try number()
                    for _ in 0..<count { _ = try number() }
                default: throw invalid
                }
            }
            let methods = try number()
            result += " abcMethods=\(methods)"
            for index in 0..<methods {
                let parameters = try number()
                _ = try number()
                for _ in 0..<parameters { _ = try number() }
                let name = try number()
                guard name <= strings else { throw invalid }
                let flags = try byte()
                if flags & 8 != 0 {
                    let count = try number()
                    guard count <= parameters else { throw invalid }
                    for _ in 0..<count {
                        _ = try number()
                        _ = try byte()
                    }
                }
                if flags & 128 != 0 {
                    for _ in 0..<parameters { _ = try number() }
                }
                if index < 32, let label = symbols.strings[name], label.utf8.count <= textBudget {
                    textBudget -= label.utf8.count
                    result += " method[\(index)]=\(label) parameters=\(parameters)"
                }
            }
            try readBodies(methods: methods, symbols: &symbols, result: &result, textBudget: &textBudget)
            return result
        } catch {
            return result + (work == 0 ? " abcTables=limit" : " abcTables=invalid")
        }
    }

    private mutating func skipIndices(_ count: Int) throws {
        for _ in 0..<count { _ = try number() }
    }

    private mutating func skipTraits() throws {
        let count = try number()
        for _ in 0..<count {
            _ = try number()
            let kind = try byte()
            switch kind & 15 {
            case 0, 6: // Slot or constant with an optional default value.
                try skipIndices(2)
                if try number() != 0 { _ = try byte() }
            case 1...5: try skipIndices(2)
            default: throw invalid
            }
            if kind & 0x40 != 0 {
                let metadata = try number()
                try skipIndices(metadata)
            }
        }
    }

    private mutating func readBodies(methods: Int, symbols: inout Symbols, result: inout String, textBudget: inout Int) throws {
        let metadata = try number()
        for _ in 0..<metadata {
            _ = try number()
            let entries = try number()
            try skipIndices(entries * 2)
        }
        let classes = try number()
        if classes > 0 { result += " abcClasses=\(classes)" }
        for index in 0..<classes {
            let key = try number(), parent = try number()
            if index < 1024 { symbols.classes[index] = key }
            if index < 32, let name = symbols.label(key) {
                var line = " class[\(index)]=\(name)"
                if let base = symbols.label(parent) { line += " extends=" + base }
                if line.utf8.count <= textBudget {
                    result += line
                    textBudget -= line.utf8.count
                }
            }
            if try byte() & 8 != 0 { _ = try number() }
            let interfaces = try number()
            try skipIndices(interfaces)
            _ = try number()
            try skipTraits()
        }
        for _ in 0..<classes {
            _ = try number()
            try skipTraits()
        }
        let scripts = try number()
        for _ in 0..<scripts {
            _ = try number()
            try skipTraits()
        }
        let count = try number()
        guard count <= methods else { throw invalid }
        if count > 0 { result += " abcBodies=\(count)" }
        var seen = Set<Int>()
        for index in 0..<count {
            let method = try number()
            guard method < methods, seen.insert(method).inserted else { throw invalid }
            let stack = try number(), locals = try number()
            let initialScope = try number(), maxScope = try number()
            guard initialScope <= maxScope else { throw invalid }
            let size = try number()
            let code = try take(size)
            if index < 16, textBudget > 0 {
                var reader = SWFABC(code, budget: work)
                let preview = reader.instructions(symbols: symbols)
                work = reader.work
                let line = " body[\(method)] stack=\(stack) locals=\(locals) codeBytes=\(size) ops=[\(preview)]"
                if line.utf8.count <= textBudget {
                    result += line
                    textBudget -= line.utf8.count
                }
            }
            let exceptions = try number()
            for _ in 0..<exceptions {
                let from = try number(), to = try number(), target = try number()
                guard from < to, to <= size, target < size else { throw invalid }
                try skipIndices(2)
            }
            try skipTraits()
        }
        guard bytes.isEmpty else { throw invalid }
    }

    private mutating func signed24() throws -> Int {
        let low = try byte(), mid = try byte(), high = try byte()
        return low + (mid << 8) + (Int(Int8(truncatingIfNeeded: high)) << 16)
    }

    // Switch displacements are relative to the opcode, unlike ordinary branches.
    private mutating func lookupSwitch(offset: Int, size: Int) throws -> String {
        let fallback = offset + (try signed24())
        let count = try number() + 1
        guard count <= bytes.count / 3 else { throw invalid }
        guard count <= work / 3 else {
            work = 0
            throw CocoaError(.fileReadTooLarge)
        }
        var outside = !(0..<size).contains(fallback)
        var targets = [String]()
        for index in 0..<count {
            let target = offset + (try signed24())
            if !(0..<size).contains(target) { outside = true }
            if index < 16 { targets.append(String(target)) }
        }
        if count > 16 { targets.append("…") }
        let list = targets.joined(separator: ", ")
        return "lookupswitch default=\(fallback) cases=\(count) [\(list)]" + (outside ? " outOfRange" : "")
    }

    // Stop at an unknown opcode. Its operands cannot safely be treated as instructions.
    private mutating func instructions(symbols: Symbols) -> String {
        var lines = [String]()
        let size = bytes.count
        while !bytes.isEmpty, lines.count < 32 {
            let offset = size - bytes.count
            let prefix = "\(offset):"
            do {
                let opcode = try byte()
                if let name = Self.simple[opcode] {
                    lines.append(prefix + name)
                } else if let name = Self.indexed[opcode] {
                    let index = try number()
                    lines.append(prefix + name + " \(index)" + symbols.annotation(opcode, index))
                } else if let name = Self.pairs[opcode] {
                    let first = try number(), second = try number()
                    lines.append(prefix + name + " \(first) \(second)" + symbols.annotation(opcode, first))
                } else if opcode == 0x1b {
                    lines.append(prefix + (try lookupSwitch(offset: offset, size: size)))
                } else if opcode == 0xef {
                    let kind = try byte(), name = try number(), register = try byte(), extra = try number()
                    lines.append(prefix + "debug \(kind) \(name) \(register) \(extra)")
                } else if opcode == 0x24 {
                    lines.append(prefix + "pushbyte \(Int8(truncatingIfNeeded: try byte()))")
                } else if opcode == 0x65 {
                    lines.append(prefix + "getscopeobject \(try byte())")
                } else if (0x0c...0x1a).contains(opcode) {
                    let displacement = try signed24()
                    let target = size - bytes.count + displacement
                    let name = Self.branches[opcode - 0x0c]
                    lines.append(prefix + name + " \(target)" + ((0..<size).contains(target) ? "" : " outOfRange"))
                } else {
                    lines.append(prefix + String(format: "unknown(0x%02X)", opcode))
                    return lines.joined(separator: ", ")
                }
            } catch {
                lines.append(prefix + (work == 0 ? "limit" : "invalidOperand"))
                return lines.joined(separator: ", ")
            }
        }
        if !bytes.isEmpty { lines.append("…") }
        return lines.joined(separator: ", ")
    }

    private static let branches = ["ifnlt", "ifnle", "ifngt", "ifnge", "jump", "iftrue", "iffalse",
                                   "ifeq", "ifne", "iflt", "ifle", "ifgt", "ifge", "ifstricteq", "ifstrictne"]
    private static let simple = [
        0x01: "bkpt", 0x07: "dxnslate", 0x1c: "pushwith", 0x1e: "nextname", 0x1f: "hasnext",
        0x23: "nextvalue", 0x35: "li8", 0x36: "li16", 0x37: "li32", 0x38: "lf32", 0x39: "lf64",
        0x3a: "si8", 0x3b: "si16", 0x3c: "si32", 0x3d: "sf32", 0x3e: "sf64",
        0x50: "sxi1", 0x51: "sxi8", 0x52: "sxi16", 0x57: "newactivation",
        0x71: "esc_xelem", 0x72: "esc_xattr", 0x77: "convert_o", 0x78: "checkfilter",
        0x81: "coerce_b", 0x83: "coerce_i", 0x84: "coerce_d", 0x87: "astypelate",
        0x88: "coerce_u", 0x89: "coerce_o", 0x90: "negate", 0x91: "increment", 0x93: "decrement",
        0x95: "typeof", 0x97: "bitnot", 0xa4: "modulo", 0xa5: "lshift", 0xa6: "rshift", 0xa7: "urshift",
        0xa8: "bitand", 0xa9: "bitor", 0xaa: "bitxor", 0xab: "equals", 0xac: "strictequals",
        0xad: "lessthan", 0xae: "lessequals", 0xaf: "greaterthan", 0xb0: "greaterequals",
        0xb1: "instanceof", 0xb3: "istypelate", 0xb4: "in", 0xc0: "increment_i", 0xc1: "decrement_i",
        0xc4: "negate_i", 0xc5: "add_i", 0xc6: "subtract_i", 0xc7: "multiply_i",
        0x02: "nop", 0x03: "throw", 0x09: "label", 0x1d: "popscope", 0x20: "pushnull",
        0x21: "pushundefined", 0x26: "pushtrue", 0x27: "pushfalse", 0x28: "pushnan",
        0x29: "pop", 0x2a: "dup", 0x2b: "swap", 0x30: "pushscope", 0x47: "returnvoid",
        0x48: "returnvalue", 0x64: "getglobalscope", 0x70: "convert_s", 0x73: "convert_i",
        0x74: "convert_u", 0x75: "convert_d", 0x76: "convert_b", 0x82: "coerce_a", 0x85: "coerce_s",
        0x96: "not", 0xa0: "add", 0xa1: "subtract", 0xa2: "multiply", 0xa3: "divide",
        0xd0: "getlocal0", 0xd1: "getlocal1", 0xd2: "getlocal2", 0xd3: "getlocal3",
        0xd4: "setlocal0", 0xd5: "setlocal1", 0xd6: "setlocal2", 0xd7: "setlocal3"
    ]
    private static let indexed = [
        0x04: "getsuper", 0x05: "setsuper", 0x06: "dxns", 0x31: "pushnamespace", 0x53: "applytype",
        0x59: "getdescendants", 0x5a: "newcatch", 0x5f: "finddef", 0x6a: "deleteproperty",
        0x6e: "getglobalslot", 0x6f: "setglobalslot", 0x86: "astype", 0x92: "inclocal", 0x94: "declocal",
        0xb2: "istype", 0xc2: "inclocal_i", 0xc3: "declocal_i", 0xf2: "bkptline",
        0x08: "kill", 0x25: "pushshort", 0x2c: "pushstring", 0x2d: "pushint", 0x2e: "pushuint",
        0x2f: "pushdouble", 0x40: "newfunction", 0x41: "call", 0x42: "construct", 0x49: "constructsuper",
        0x55: "newobject", 0x56: "newarray", 0x58: "newclass", 0x5d: "findpropstrict", 0x5e: "findproperty",
        0x60: "getlex", 0x61: "setproperty", 0x62: "getlocal", 0x63: "setlocal", 0x66: "getproperty",
        0x68: "initproperty", 0x6c: "getslot", 0x6d: "setslot", 0x80: "coerce", 0xf0: "debugline", 0xf1: "debugfile"
    ]
    private static let pairs = [
        0x32: "hasnext2",
        0x43: "callmethod", 0x44: "callstatic", 0x45: "callsuper", 0x46: "callproperty",
        0x4a: "constructprop", 0x4c: "callproplex", 0x4e: "callsupervoid", 0x4f: "callpropvoid"
    ]
}
