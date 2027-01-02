import Foundation

/// Structural inventory and a bounded disassembly of simple JVM methods.
struct JVMClass {
    private var bytes: ArraySlice<UInt8>
    private var strings = [Int: String]()
    private var classes = [Int: Int]()
    private var modules = [Int: Int]()
    private var packages = [Int: Int]()
    private var moduleName: String?
    private var references = [Int: (tag: Int, owner: Int, pair: Int)]()
    private var pairs = [Int: (name: Int, descriptor: Int)]()
    private var constants = [Int: (tag: Int, value: Int)]()
    private var handlers = [(start: Int, end: Int, target: Int, type: Int)]()
    private let invalid = CocoaError(.fileReadCorruptFile)

    init(_ data: Data) { bytes = Array(data)[...] }

    private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count <= bytes.count else { throw invalid }
        let result = bytes.prefix(count)
        bytes = bytes.dropFirst(count)
        return result
    }

    private mutating func number(_ width: Int = 2) throws -> Int {
        try take(width).reduce(0) { ($0 << 8) | Int($1) }
    }

    private mutating func string() throws -> String {
        guard let value = strings[try number()] else { throw invalid }
        return value
    }

    // Class files encode UTF-16 units separately, including both halves of a surrogate pair.
    static func modifiedUTF8(_ bytes: ArraySlice<UInt8>) throws -> String {
        var input = bytes.makeIterator()
        var units = [UInt16]()
        func continuation() throws -> UInt16 {
            guard let byte = input.next(), byte & 0xc0 == 0x80 else { throw CocoaError(.fileReadCorruptFile) }
            return UInt16(byte & 63)
        }
        while let byte = input.next() {
            switch byte {
            case 1...127: units.append(UInt16(byte))
            case 0xc0...0xdf:
                let unit = try UInt16(byte & 31) << 6 | continuation()
                guard unit == 0 || unit >= 128 else { throw CocoaError(.fileReadCorruptFile) }
                units.append(unit)
            case 0xe0...0xef:
                let unit = try UInt16(byte & 15) << 12 | continuation() << 6 | continuation()
                guard unit >= 2048 else { throw CocoaError(.fileReadCorruptFile) }
                units.append(unit)
            default: throw CocoaError(.fileReadCorruptFile)
            }
        }
        return String(decoding: units, as: UTF16.self)
    }

    private mutating func constantPool() throws {
        let count = try number()
        var i = 1
        while i < count {
            let tag = try number(1)
            switch tag {
            case 1:
                let length = try number()
                strings[i] = try Self.modifiedUTF8(take(length))
            case 7: classes[i] = try number()
            case 8, 16: constants[i] = try (tag, number())
            case 19: modules[i] = try number()
            case 20: packages[i] = try number()
            case 3, 4: constants[i] = try (tag, number(4))
            case 12: pairs[i] = try (number(), number())
            case 9...11, 17, 18:
                references[i] = try (tag, number(), number())
            case 5, 6:
                constants[i] = try (tag, number(8))
                i += 1
                guard i < count else { throw invalid }
            case 15: constants[i] = try (tag, number(3))
            default: throw invalid
            }
            i += 1
        }
    }

    private func symbol(_ opcode: UInt8, _ index: Int) throws -> String {
        if opcode <= 20 {
            if let ref = references[index], ref.tag == 17 {
                guard let pair = pairs[ref.pair], let name = strings[pair.name],
                      let descriptor = strings[pair.descriptor],
                      (opcode == 20) == (descriptor == "J" || descriptor == "D") else { throw invalid }
                return "bootstrap#\(ref.owner) " + name + " " + descriptor
            }
            if opcode != 20, let id = classes[index], let name = strings[id] { return name }
            guard let (tag, value) = constants[index],
                  (opcode == 20) == (tag == 5 || tag == 6) else { throw invalid }
            switch tag {
            case 3: return String(Int32(truncatingIfNeeded: value))
            case 4: return String(Float(bitPattern: UInt32(value)))
            case 5: return String(value)
            case 6: return String(Double(bitPattern: UInt64(bitPattern: Int64(value))))
            case 15: return try methodHandle(value)
            default:
                guard let text = strings[value] else { throw invalid }
                return text.debugDescription
            }
        }
        if opcode >= 187 {
            guard let id = classes[index], let name = strings[id] else { throw invalid }
            return name
        }
        guard let ref = references[index], let pair = pairs[ref.pair],
              let name = strings[pair.name], let descriptor = strings[pair.descriptor] else { throw invalid }
        switch (opcode, ref.tag) {
        case (186, 18): return "bootstrap#\(ref.owner) " + name + descriptor
        case (178...181, 9), (182...184, 10), (183...185, 11): break
        default: throw invalid
        }
        guard let id = classes[ref.owner], let owner = strings[id] else { throw invalid }
        return owner + "." + name + " " + descriptor
    }

    private func methodHandle(_ value: Int) throws -> String {
        let kind = value >> 16, index = value & 65535
        let operations: [UInt8] = [180, 178, 181, 179, 182, 184, 183, 183, 185]
        guard (1...9).contains(kind), let ref = references[index],
              let pair = pairs[ref.pair], let name = strings[pair.name] else { throw invalid }
        if kind >= 5 {
            guard (kind == 8) == (name == "<init>"), name != "<clinit>",
                  kind != 8 || ref.tag == 10 else { throw invalid }
        }
        let target = try symbol(operations[kind - 1], index)
        return "handle kind=\(kind) #\(index) " + target
    }

    private mutating func poolName(_ pool: [Int: Int]) throws -> String {
        guard let id = pool[try number()], let value = strings[id], !value.isEmpty else { throw invalid }
        return value
    }

    private mutating func moduleAttribute(_ name: String, rows: inout [String], budget: inout Int) throws {
        func append(_ text: String) throws {
            budget -= text.utf8.count
            guard budget >= 0, rows.count < 5000 else { throw CocoaError(.fileReadTooLarge) }
            rows.append(text)
        }
        if name == "ModuleMainClass" {
            try append("module main " + poolName(classes))
            return
        }
        if name == "ModulePackages" {
            for _ in 0..<(try number()) { try append("package " + poolName(packages)) }
            return
        }
        let target = try poolName(modules)
        moduleName = target
        try append("module " + target + moduleVersion())
        for _ in 0..<(try number()) {
            try append("requires " + poolName(modules) + moduleVersion())
        }
        for kind in ["exports", "opens"] {
            for _ in 0..<(try number()) {
                let package = try poolName(packages), flags = try number()
                try append("\(kind) \(package) flags=\(flags)")
                for _ in 0..<(try number()) { try append("  to " + poolName(modules)) }
            }
        }
        for _ in 0..<(try number()) { try append("uses " + poolName(classes)) }
        for _ in 0..<(try number()) {
            try append("provides " + poolName(classes))
            let implementations = try number()
            guard implementations > 0 else { throw invalid }
            for _ in 0..<implementations { try append("  with " + poolName(classes)) }
        }
    }

    private mutating func moduleVersion() throws -> String {
        let flags = try number(), version = try number()
        guard version != 0 else { return " flags=\(flags)" }
        guard let value = strings[version] else { throw invalid }
        return " flags=\(flags) version=" + value
    }

    mutating func moduleRows(expectedModule: String? = nil) throws -> [String] {
        let report = try inspect(expectedName: "module-info")
        guard let moduleName, expectedModule == nil || moduleName == expectedModule,
              let group = report.groups.first else { throw invalid }
        return Array(group.rows.dropFirst(2))
    }

    private mutating func classAttributes(isModule: Bool, rows: inout [String], budget: inout Int) throws {
        var bootstrapCount: Int?
        var moduleAttributes = Set<String>()
        let count = try number()
        for _ in 0..<count {
            let name = try string()
            let payload = try take(number(4))
            if isModule && ["Module", "ModuleMainClass", "ModulePackages"].contains(name) {
                guard moduleAttributes.insert(name).inserted else { throw invalid }
                let rest = bytes
                bytes = payload
                try moduleAttribute(name, rows: &rows, budget: &budget)
                guard bytes.isEmpty else { throw invalid }
                bytes = rest
                continue
            }
            guard name == "BootstrapMethods" else { continue }
            guard bootstrapCount == nil else { throw invalid }
            let rest = bytes
            bytes = payload
            let methods = try number()
            bootstrapCount = methods
            for index in 0..<methods {
                try Task.checkCancellation()
                let id = try number()
                guard let handle = constants[id], handle.tag == 15 else { throw invalid }
                let target = try methodHandle(handle.value)
                let arguments = try number()
                guard rows.count + arguments < 5000 else { throw CocoaError(.fileReadTooLarge) }
                budget -= target.utf8.count
                guard budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
                rows.append("bootstrap#\(index) #\(id) " + target)
                for argument in 0..<arguments {
                    let key = try number()
                    let wide: Bool
                    if let ref = references[key], ref.tag == 17 {
                        guard let pair = pairs[ref.pair], let type = strings[pair.descriptor] else { throw invalid }
                        wide = type == "J" || type == "D"
                    } else {
                        wide = constants[key]?.tag == 5 || constants[key]?.tag == 6
                    }
                    let value = try symbol(wide ? 20 : 19, key)
                    budget -= value.utf8.count
                    guard budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
                    rows.append("  argument \(argument) #\(key) " + value)
                }
            }
            guard bytes.isEmpty else { throw invalid }
            bytes = rest
        }
        guard !isModule || moduleName != nil else { throw invalid }
        for ref in references.values where ref.tag == 17 || ref.tag == 18 {
            guard ref.owner < (bootstrapCount ?? 0) else { throw invalid }
        }
    }

    private var frameBoundaries = Set<Int>()
    private var frames = [String]()

    private mutating func verificationTypes(_ count: Int, code: ArraySlice<UInt8>) throws {
        for _ in 0..<count {
            switch try number(1) {
            case 0...6: break
            case 7:
                let id = try number()
                guard let name = classes[id], strings[name] != nil else { throw invalid }
            case 8:
                let offset = try number()
                guard offset < code.count, code[code.startIndex + offset] == 187 else { throw invalid }
                frameBoundaries.insert(offset)
            default: throw invalid
            }
        }
    }

    private mutating func codeAttributes(_ code: ArraySlice<UInt8>) throws {
        frameBoundaries.removeAll(keepingCapacity: true)
        frames.removeAll(keepingCapacity: true)
        var found = false
        let count = try number()
        for _ in 0..<count {
            let name = try string()
            let payload = try take(number(4))
            guard name == "StackMapTable" else { continue }
            guard !found else { throw invalid }
            found = true
            let rest = bytes
            bytes = payload
            let entries = try number()
            guard entries <= 5000 else { throw CocoaError(.fileReadTooLarge) }
            var offset = -1
            for _ in 0..<entries {
                let tag = try number(1)
                let delta = tag < 128 ? tag % 64 : try number()
                offset += delta + 1
                guard offset < code.count else { throw invalid }
                frameBoundaries.insert(offset)
                let summary: String
                switch tag {
                case 0...63, 251: summary = "same"
                case 64...127, 247:
                    try verificationTypes(1, code: code)
                    summary = "same stack=1"
                case 248...250: summary = "chop \(251 - tag)"
                case 252...254:
                    try verificationTypes(tag - 251, code: code)
                    summary = "append \(tag - 251)"
                case 255:
                    let locals = try number()
                    try verificationTypes(locals, code: code)
                    let stack = try number()
                    try verificationTypes(stack, code: code)
                    summary = "full locals=\(locals) stack=\(stack)"
                default: throw invalid
                }
                frames.append("  frame \(offset) " + summary)
            }
            guard bytes.isEmpty else { throw invalid }
            bytes = rest
        }
    }

    private mutating func attributes(method: Bool) throws -> ArraySlice<UInt8>? {
        var code: ArraySlice<UInt8>?
        let count = try number()
        for _ in 0..<count {
            let name = try string()
            let size = try number(4)
            let payload = try take(size)
            if method && name == "Code" {
                guard code == nil else { throw invalid }
                let rest = bytes
                bytes = payload
                _ = try take(4)
                let length = try number(4)
                guard (1...65535).contains(length) else { throw invalid }
                let instructions = try take(length)
                code = instructions
                let handlers = try number()
                self.handlers.removeAll(keepingCapacity: true)
                guard handlers <= 5000 else { throw CocoaError(.fileReadTooLarge) }
                for _ in 0..<handlers {
                    let start = try number(), end = try number(), target = try number(), type = try number()
                    guard start < end, end <= length, target < length,
                          type == 0 || classes[type].flatMap({ strings[$0] }) != nil else { throw invalid }
                    self.handlers.append((start, end, target, type))
                }
                try codeAttributes(instructions)
                guard bytes.isEmpty else { throw invalid }
                bytes = rest
            }
        }
        return code
    }

    mutating func inspect(expectedName: String? = nil) throws -> ArtifactInspection {
        guard try number(4) == 0xCAFEBABE else { throw invalid }
        let minor = try number(), major = try number()
        try constantPool()
        let isModule = try number() & 0x8000 != 0
        let id = try number()
        guard let index = classes[id], let name = strings[index] else { throw invalid }
        let superclass = try number()
        guard !isModule || (name == "module-info" && superclass == 0 && major >= 53) else { throw invalid }
        if let expectedName, name != expectedName { throw invalid }
        let interfaces = try number()
        guard !isModule || interfaces == 0 else { throw invalid }
        _ = try take(interfaces * 2)
        var rows = ["class = " + name, "version = \(major).\(minor)"]
        var incomplete = false, budget = 1_048_576
        for method in [false, true] {
            let count = try number()
            guard !isModule || count == 0 else { throw invalid }
            for _ in 0..<count {
                try Task.checkCancellation()
                let flags = try number()
                let member = try string(), descriptor = try string()
                let code = try attributes(method: method)
                guard !method || (code == nil) == (flags & 0x0500 != 0) else { throw invalid }
                budget -= member.utf8.count + descriptor.utf8.count
                guard rows.count < 5000, budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
                rows.append((method ? "method " : "field ") + member + " " + descriptor)
                if let code {
                    guard rows.count < 5000 else { throw CocoaError(.fileReadTooLarge) }
                    rows.append("  bytes = \(code.count)")
                    guard rows.count + frames.count <= 5000 else { throw CocoaError(.fileReadTooLarge) }
                    rows += frames
                    var boundaries = frameBoundaries
                    for handler in handlers {
                        boundaries.insert(handler.start)
                        boundaries.insert(handler.target)
                        if handler.end < code.count { boundaries.insert(handler.end) }
                        let type = classes[handler.type].flatMap { strings[$0] } ?? "any"
                        budget -= type.utf8.count
                        guard rows.count < 5000, budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
                        rows.append("  catch \(type) [\(handler.start), \(handler.end)) -> \(handler.target)")
                    }
                    let decoded = try Self.decode(code, limit: 5000 - rows.count, boundaries: boundaries, symbol: symbol)
                    budget -= decoded.rows.reduce(0) { $0 + $1.utf8.count }
                    guard budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
                    rows += decoded.rows
                    incomplete = incomplete || decoded.incomplete
                    if handlers.isEmpty, let expression = decoded.expression, descriptor.hasSuffix(")I") {
                        guard rows.count < 5000 else { throw CocoaError(.fileReadTooLarge) }
                        rows.append("  return " + expression + ";")
                    }
                }
            }
        }
        try classAttributes(isModule: isModule, rows: &rows, budget: &budget)
        guard bytes.isEmpty else { throw invalid }
        return .init(format: "JVM class", groups: [.init(key: "classFile", rows: rows)], incomplete: incomplete)
    }

    /// Locals are JVM slots, including the receiver for instance methods.
    static func decode(_ code: ArraySlice<UInt8>, limit: Int,
                       boundaries: Set<Int> = [], symbol: (UInt8, Int) throws -> String = { _, _ in "" }) throws -> (rows: [String], incomplete: Bool, expression: String?) {
        var rows = [String](), stack = [String]()
        var starts = Set<Int>(), targets = boundaries
        var cursor = code.startIndex, simple = true
        let invalidCode = CocoaError(.fileReadCorruptFile)
        var remaining = 1_048_576
        func unsigned(_ width: Int) throws -> Int {
            guard code.endIndex - cursor >= width else { throw invalidCode }
            defer { cursor += width }
            return code[cursor..<(cursor + width)].reduce(0) { $0 << 8 | Int($1) }
        }
        func signed(_ width: Int) throws -> Int {
            guard code.endIndex - cursor >= width else { throw invalidCode }
            var value = Int(Int8(bitPattern: code[cursor]))
            for index in 1..<width { value = value << 8 | Int(code[cursor + index]) }
            cursor += width
            return value
        }
        func destination(_ offset: Int, width: Int) throws -> Int {
            let target = try offset + signed(width)
            guard (0..<code.count).contains(target) else { throw invalidCode }
            targets.insert(target)
            return target
        }
        let operators: [UInt8: String] = [96: "+", 100: "-", 104: "*", 108: "/", 112: "%",
            120: "<<", 122: ">>", 124: ">>>", 126: "&", 128: "|", 130: "^"]
        while cursor < code.endIndex {
            guard rows.count < limit else { throw CocoaError(.fileReadTooLarge) }
            let offset = cursor - code.startIndex
            let opcode = code[cursor]
            cursor += 1
            var instruction: String
            starts.insert(offset)
            if opcode == 170 || opcode == 171 {
                while !(cursor - code.startIndex).isMultiple(of: 4) {
                    guard cursor < code.endIndex, code[cursor] == 0 else { throw invalidCode }
                    cursor += 1
                }
                let fallback = try destination(offset, width: 4)
                let low = opcode == 170 ? try signed(4) : 0
                let count = try signed(4) - low + (opcode == 170 ? 1 : 0)
                guard count >= (opcode == 170 ? 1 : 0),
                      count <= (code.endIndex - cursor) / (opcode == 170 ? 4 : 8) else { throw invalidCode }
                var cases = [String](), previous = Int.min
                for index in 0..<count {
                    let key = opcode == 170 ? low + index : try signed(4)
                    guard key > previous else { throw invalidCode }
                    previous = key
                    let target = try destination(offset, width: 4)
                    cases.append("\(key):\(target)")
                }
                instruction = (opcode == 170 ? "tableswitch" : "lookupswitch")
                    + " default:\(fallback)" + cases.map { " " + $0 }.joined()
                simple = false
            } else if let branch = branches[opcode] {
                let target = try destination(offset, width: opcode >= 200 ? 4 : 2)
                instruction = branch + " " + String(target)
                simple = false
            } else if opcode == 16 || opcode == 17 {
                let value = try signed(opcode == 16 ? 1 : 2)
                instruction = (opcode == 16 ? "bipush " : "sipush ") + String(value)
                stack.append(String(value))
            } else if opcode == 196 || locals[opcode] != nil {
                let wide = opcode == 196
                let operation = wide ? UInt8(try unsigned(1)) : opcode
                guard let name = locals[operation] else { throw invalidCode }
                let width = wide ? 2 : 1
                let slot = try unsigned(width)
                instruction = (wide ? "wide " : "") + name + " " + String(slot)
                if operation == 132 { instruction += " " + String(try signed(width)) }
                if operation == 21 { stack.append("local\(slot)") } else { simple = false }
            } else if opcode == 188 {
                let type = try unsigned(1)
                let types = ["boolean", "char", "float", "double", "byte", "short", "int", "long"]
                guard (4...11).contains(type) else { throw invalidCode }
                instruction = "newarray " + types[type - 4]
                simple = false
            } else if let name = poolOperations[opcode] {
                let index = try unsigned(opcode == 18 ? 1 : 2)
                guard index > 0 else { throw invalidCode }
                instruction = name + " #\(index)"
                if opcode == 185 || opcode == 197 {
                    let count = try unsigned(1)
                    guard count > 0 else { throw invalidCode }
                    instruction += " " + String(count)
                }
                if opcode == 185 || opcode == 186 {
                    guard try unsigned(opcode == 185 ? 1 : 2) == 0 else { throw invalidCode }
                }
                let resolved = try symbol(opcode, index)
                if !resolved.isEmpty { instruction += " " + resolved }
                simple = false
            } else if let mnemonic = instructions[opcode] {
                instruction = mnemonic
                switch opcode {
                case 0: break
                case 2...8: stack.append(String(Int(opcode) - 3))
                case 26...29: stack.append("local\(opcode - 26)")
                case 116 where !stack.isEmpty: stack.append("(-" + stack.removeLast() + ")")
                case 172 where simple && stack.count == 1 && cursor == code.endIndex:
                    rows.append("  \(offset) " + instruction)
                    return (rows, false, stack[0])
                default:
                    if simple, let op = operators[opcode], stack.count >= 2 {
                        let rhs = stack.removeLast(), lhs = stack.removeLast()
                        stack.append("(\(lhs) \(op) \(rhs))")
                    } else { simple = false }
                }
            } else {
                rows.append("  \(offset) unsupported opcode \(opcode)")
                return (rows, true, nil)
            }
            remaining -= instruction.utf8.count
            guard remaining >= 0 else { throw CocoaError(.fileReadTooLarge) }
            if rows.count >= 256 { simple = false; stack.removeAll(keepingCapacity: true) }
            rows.append("  \(offset) " + instruction)
        }
        guard targets.isSubset(of: starts) else { throw CocoaError(.fileReadCorruptFile) }
        return (rows, false, nil)
    }

    private static let branches: [UInt8: String] = [
        153: "ifeq", 154: "ifne", 155: "iflt", 156: "ifge", 157: "ifgt", 158: "ifle",
        159: "if_icmpeq", 160: "if_icmpne", 161: "if_icmplt", 162: "if_icmpge",
        163: "if_icmpgt", 164: "if_icmple", 165: "if_acmpeq", 166: "if_acmpne",
        167: "goto", 168: "jsr", 198: "ifnull", 199: "ifnonnull", 200: "goto_w", 201: "jsr_w"
    ]

    private static let locals: [UInt8: String] = [
        21: "iload", 22: "lload", 23: "fload", 24: "dload", 25: "aload",
        54: "istore", 55: "lstore", 56: "fstore", 57: "dstore", 58: "astore", 132: "iinc", 169: "ret"
    ]

    private static let poolOperations: [UInt8: String] = [
        18: "ldc", 19: "ldc_w", 20: "ldc2_w", 178: "getstatic", 179: "putstatic",
        180: "getfield", 181: "putfield", 182: "invokevirtual", 183: "invokespecial",
        184: "invokestatic", 185: "invokeinterface", 186: "invokedynamic", 187: "new",
        189: "anewarray", 192: "checkcast", 193: "instanceof", 197: "multianewarray"
    ]

    private static let instructions: [UInt8: String] = [
        0: "nop", 1: "aconst_null", 2: "iconst_m1", 3: "iconst_0", 4: "iconst_1",
        5: "iconst_2", 6: "iconst_3", 7: "iconst_4", 8: "iconst_5", 9: "lconst_0",
        10: "lconst_1", 11: "fconst_0", 12: "fconst_1", 13: "fconst_2", 14: "dconst_0",
        15: "dconst_1",
        26: "iload_0", 27: "iload_1", 28: "iload_2", 29: "iload_3", 30: "lload_0",
        31: "lload_1", 32: "lload_2", 33: "lload_3", 34: "fload_0", 35: "fload_1",
        36: "fload_2", 37: "fload_3", 38: "dload_0", 39: "dload_1", 40: "dload_2",
        41: "dload_3", 42: "aload_0", 43: "aload_1", 44: "aload_2", 45: "aload_3",
        46: "iaload", 47: "laload", 48: "faload", 49: "daload", 50: "aaload",
        51: "baload", 52: "caload", 53: "saload",
        59: "istore_0", 60: "istore_1", 61: "istore_2", 62: "istore_3", 63: "lstore_0",
        64: "lstore_1", 65: "lstore_2", 66: "lstore_3", 67: "fstore_0", 68: "fstore_1",
        69: "fstore_2", 70: "fstore_3", 71: "dstore_0", 72: "dstore_1", 73: "dstore_2",
        74: "dstore_3", 75: "astore_0", 76: "astore_1", 77: "astore_2", 78: "astore_3",
        79: "iastore", 80: "lastore", 81: "fastore", 82: "dastore", 83: "aastore",
        84: "bastore", 85: "castore", 86: "sastore",
        87: "pop", 88: "pop2", 89: "dup", 90: "dup_x1", 91: "dup_x2",
        92: "dup2", 93: "dup2_x1", 94: "dup2_x2", 95: "swap",
        96: "iadd", 97: "ladd", 98: "fadd", 99: "dadd", 100: "isub",
        101: "lsub", 102: "fsub", 103: "dsub", 104: "imul", 105: "lmul",
        106: "fmul", 107: "dmul", 108: "idiv", 109: "ldiv", 110: "fdiv",
        111: "ddiv", 112: "irem", 113: "lrem", 114: "frem", 115: "drem",
        116: "ineg", 117: "lneg", 118: "fneg", 119: "dneg",
        120: "ishl", 121: "lshl", 122: "ishr", 123: "lshr", 124: "iushr",
        125: "lushr", 126: "iand", 127: "land", 128: "ior", 129: "lor",
        130: "ixor", 131: "lxor",
        133: "i2l", 134: "i2f", 135: "i2d", 136: "l2i", 137: "l2f",
        138: "l2d", 139: "f2i", 140: "f2l", 141: "f2d", 142: "d2i",
        143: "d2l", 144: "d2f", 145: "i2b", 146: "i2c", 147: "i2s",
        148: "lcmp", 149: "fcmpl", 150: "fcmpg", 151: "dcmpl", 152: "dcmpg",
        172: "ireturn", 173: "lreturn", 174: "freturn", 175: "dreturn", 176: "areturn",
        177: "return",
        190: "arraylength", 191: "athrow",
        194: "monitorenter", 195: "monitorexit",
    ]
}
