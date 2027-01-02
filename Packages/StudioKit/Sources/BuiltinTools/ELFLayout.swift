import Foundation

/// Offline ELF layout: headers, notes, declared dependencies and hardening indicators.
/// Nothing is loaded, relocated or resolved. Reads are range-checked and share a 32 MiB budget.
enum ELFLayout {
    static func isELF(_ file: FileHandle) throws -> Bool {
        try file.seek(toOffset: 0)
        defer { try? file.seek(toOffset: 0) }
        return try file.read(upToCount: 4) == Data([0x7f, 0x45, 0x4c, 0x46])
    }

    static let maximumRows = 5000

    private struct Reader {
        let file: FileHandle
        let size: UInt64
        var budget: UInt64 = 32 * 1024 * 1024
        var little = true
        var wide = true

        mutating func bytes(_ offset: UInt64, _ count: UInt64) throws -> Data? {
            guard count <= budget, offset <= size, count <= size - offset else { return nil }
            budget -= count
            if count == 0 { return Data() }
            try file.seek(toOffset: offset)
            guard let data = try file.read(upToCount: Int(count)), data.count == count else { return nil }
            return Data(data)
        }

        func u(_ data: Data, _ at: Int, _ width: Int) -> UInt64 {
            guard at >= 0, at + width <= data.count else { return 0 }
            var value: UInt64 = 0
            for index in 0..<width {
                value = value << 8 | UInt64(data[at + (little ? width - 1 - index : index)])
            }
            return value
        }

        func word(_ data: Data, _ at: Int) -> UInt64 { u(data, at, wide ? 8 : 4) }
    }

    private struct Segment { let type: UInt64, flags: UInt64, offset: UInt64, vaddr: UInt64, filesz: UInt64, memsz: UInt64, align: UInt64 }
    private struct Section { let name: UInt64, type: UInt64, flags: UInt64, addr: UInt64, offset: UInt64, size: UInt64, link: UInt64, align: UInt64, entsize: UInt64 }

    static func inspect(_ file: FileHandle) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let size = try file.seekToEnd()
        var reader = Reader(file: file, size: size)
        guard let ident = try reader.bytes(0, 16), ident.starts(with: [0x7f, 0x45, 0x4c, 0x46]),
              [1, 2].contains(ident[4]), [1, 2].contains(ident[5]), ident[6] == 1 else { throw invalid }
        reader.wide = ident[4] == 2
        reader.little = ident[5] == 1
        let headerSize: UInt64 = reader.wide ? 64 : 52
        guard let header = try reader.bytes(0, headerSize) else { throw invalid }
        var incomplete = false
        var notes = [String]()

        let type = reader.u(header, 16, 2), machine = reader.u(header, 18, 2)
        let w = reader.wide
        let entry = reader.word(header, 24)
        let phoff = reader.word(header, w ? 32 : 28), shoff = reader.word(header, w ? 40 : 32)
        let flags = reader.u(header, w ? 48 : 36, 4)
        let phentsize = reader.u(header, w ? 54 : 42, 2), shentsize = reader.u(header, w ? 58 : 46, 2)
        var phnum = reader.u(header, w ? 56 : 44, 2), shnum = reader.u(header, w ? 60 : 48, 2)
        var shstrndx = reader.u(header, w ? 62 : 50, 2)
        let phSize: UInt64 = w ? 56 : 32, shSize: UInt64 = w ? 64 : 40

        // Extended numbering keeps the real counts in the first section header.
        if shoff != 0, shentsize == shSize, shnum == 0 || shstrndx == 0xffff || phnum == 0xffff,
           let first = try reader.bytes(shoff, shSize) {
            if shnum == 0 { shnum = reader.word(first, w ? 32 : 20) }
            if shstrndx == 0xffff { shstrndx = reader.u(first, w ? 40 : 24, 4) }
            if phnum == 0xffff { phnum = reader.u(first, w ? 44 : 28, 4) }
        }

        var segments = [Segment]()
        if phoff != 0, phnum > 0 {
            let count = min(phnum, UInt64(maximumRows))
            if phentsize == phSize, count <= UInt64.max / phSize, let table = try reader.bytes(phoff, count * phSize) {
                for index in 0..<Int(count) {
                    let at = index * Int(phSize)
                    segments.append(w
                        ? Segment(type: reader.u(table, at, 4), flags: reader.u(table, at + 4, 4), offset: reader.word(table, at + 8),
                                  vaddr: reader.word(table, at + 16), filesz: reader.word(table, at + 32),
                                  memsz: reader.word(table, at + 40), align: reader.word(table, at + 48))
                        : Segment(type: reader.u(table, at, 4), flags: reader.u(table, at + 24, 4), offset: reader.word(table, at + 4),
                                  vaddr: reader.word(table, at + 8), filesz: reader.word(table, at + 16),
                                  memsz: reader.word(table, at + 20), align: reader.word(table, at + 28)))
                }
                if count < phnum { incomplete = true }
            } else { incomplete = true; notes.append("programHeaders = unreadable") }
        }

        var sections = [Section]()
        if shoff != 0, shnum > 0 {
            let count = min(shnum, UInt64(maximumRows))
            if shentsize == shSize, let table = try reader.bytes(shoff, count * shSize) {
                for index in 0..<Int(count) {
                    let at = index * Int(shSize)
                    sections.append(w
                        ? Section(name: reader.u(table, at, 4), type: reader.u(table, at + 4, 4), flags: reader.word(table, at + 8),
                                  addr: reader.word(table, at + 16), offset: reader.word(table, at + 24), size: reader.word(table, at + 32),
                                  link: reader.u(table, at + 40, 4), align: reader.word(table, at + 48), entsize: reader.word(table, at + 56))
                        : Section(name: reader.u(table, at, 4), type: reader.u(table, at + 4, 4), flags: reader.word(table, at + 8),
                                  addr: reader.word(table, at + 12), offset: reader.word(table, at + 16), size: reader.word(table, at + 20),
                                  link: reader.u(table, at + 24, 4), align: reader.word(table, at + 32), entsize: reader.word(table, at + 36)))
                }
                if count < shnum { incomplete = true }
            } else { incomplete = true; notes.append("sectionHeaders = unreadable") }
        }

        func string(_ table: Data, _ index: UInt64) -> String? {
            guard index < UInt64(table.count) else { return nil }
            let start = Int(index)
            let end = table[start...].firstIndex(of: 0) ?? table.endIndex
            guard end - start <= 4096 else { return nil }
            return String(decoding: table[start..<end], as: UTF8.self)
        }
        func table(_ section: Section, limit: UInt64) throws -> Data? {
            guard section.type != 8, section.size <= limit else { return nil }
            return try reader.bytes(section.offset, section.size)
        }

        var names = [String](repeating: "", count: sections.count)
        if Int(shstrndx) < sections.count, shstrndx != 0 {
            if let strings = try table(sections[Int(shstrndx)], limit: 1 << 20) {
                for (index, section) in sections.enumerated() { names[index] = string(strings, section.name) ?? "" }
            } else { incomplete = true }
        }

        func fileOffset(_ address: UInt64) -> UInt64? {
            for segment in segments where segment.type == 1 && address >= segment.vaddr && address - segment.vaddr < segment.filesz {
                return segment.offset + (address - segment.vaddr)
            }
            return nil
        }

        // Dependencies are declarations only; no search path is consulted.
        var dependencies = [String]()
        var interpreter: String?
        if let segment = segments.first(where: { $0.type == 3 }) {
            if segment.filesz <= 4096, let data = try reader.bytes(segment.offset, segment.filesz) {
                interpreter = string(data, 0)
                if let interpreter { dependencies.append("interpreter = \(interpreter.debugDescription)") }
            } else { incomplete = true }
        }
        var dynamic = [(tag: UInt64, value: UInt64)]()
        var dynamicStrings: Data?
        let entrySize: UInt64 = w ? 16 : 8
        let dynamicRange: (UInt64, UInt64)? = segments.first(where: { $0.type == 2 }).map { ($0.offset, $0.filesz) }
            ?? sections.first(where: { $0.type == 6 }).map { ($0.offset, $0.size) }
        if let (offset, length) = dynamicRange {
            let count = min(length / entrySize, UInt64(maximumRows))
            if let data = try reader.bytes(offset, count * entrySize) {
                for index in 0..<Int(count) {
                    let tag = reader.word(data, index * Int(entrySize))
                    if tag == 0 { break }
                    dynamic.append((tag, reader.word(data, index * Int(entrySize) + Int(entrySize / 2))))
                }
            } else { incomplete = true }
            let strtab = dynamic.first { $0.tag == 5 }?.value
            let strsz = dynamic.first { $0.tag == 10 }?.value ?? 0
            if let strtab, let offset = fileOffset(strtab), strsz <= 1 << 20 {
                dynamicStrings = try reader.bytes(offset, strsz)
            } else if let section = sections.first(where: { $0.type == 6 }), Int(section.link) < sections.count {
                dynamicStrings = try table(sections[Int(section.link)], limit: 1 << 20)
            }
            if dynamicStrings == nil, dynamic.contains(where: { [1, 14, 15, 29].contains($0.tag) }) { incomplete = true }
        }
        let labels: [UInt64: String] = [1: "needed", 14: "soname", 15: "rpath", 29: "runpath"]
        for item in dynamic {
            guard let label = labels[item.tag] else { continue }
            if let dynamicStrings, let value = string(dynamicStrings, item.value) {
                dependencies.append("\(label) = \(value.debugDescription)")
            } else { dependencies.append("\(label) = unreadable(\(item.value))") }
        }
        func dynamicValue(_ tag: UInt64) -> UInt64? { dynamic.first { $0.tag == tag }?.value }

        // Notes come from PT_NOTE when present, otherwise SHT_NOTE, so each appears once.
        var noteRows = [String]()
        var properties = [String]()
        var gpuNotes = [(owner: String, kind: UInt64, size: Int)]()
        var coreNotes = [ELFCore.Note]()
        // Core files keep one note set per thread and the mapped file table, so their limits are higher.
        let noteLimit: Int = type == 4 ? 64 << 20 : 1 << 20, noteRowLimit = type == 4 ? 20_000 : 256
        let noteRanges: [(UInt64, UInt64, UInt64)] = segments.contains { $0.type == 4 }
            ? segments.filter { $0.type == 4 }.map { ($0.offset, $0.filesz, $0.align) }
            : sections.filter { $0.type == 7 }.map { ($0.offset, $0.size, $0.align) }
        notesLoop: for (offset, length, alignment) in noteRanges {
            guard length <= UInt64(noteLimit), let data = try reader.bytes(offset, length) else { incomplete = true; continue }
            let align = alignment == 8 ? 8 : 4
            func padded(_ value: Int) -> Int { (value + align - 1) / align * align }
            var at = 0
            while at + 12 <= data.count {
                guard noteRows.count < noteRowLimit else { incomplete = true; break notesLoop }
                let namesz = Int(reader.u(data, at, 4)), descsz = Int(reader.u(data, at + 4, 4))
                let kind = reader.u(data, at + 8, 4)
                let nameStart = at + 12, descStart = at + padded(12 + namesz)
                guard namesz <= 256, descsz <= noteLimit, descStart + descsz <= data.count else { incomplete = true; break }
                let owner = String(decoding: data[nameStart..<nameStart + namesz].prefix { $0 != 0 }, as: UTF8.self)
                let desc = data[descStart..<descStart + descsz]
                let hex = desc.prefix(64).map { String(format: "%02x", $0) }.joined()
                if type == 4, owner == "CORE" { coreNotes.append(.init(kind: kind, desc: Data(desc))) }
                switch (owner, kind) {
                case ("GNU", 1) where descsz >= 16:
                    let systems = ["Linux", "Hurd", "Solaris", "FreeBSD", "NetBSD", "Syllable"]
                    let os = Int(reader.u(data, descStart, 4))
                    let version = (1...3).map { String(reader.u(data, descStart + 4 * $0, 4)) }.joined(separator: ".")
                    noteRows.append("GNU abiTag os=\(os < systems.count ? systems[os] : String(os)) minimumKernel=\(version)")
                case ("GNU", 3):
                    noteRows.append("GNU buildID=\(hex)\(descsz > 64 ? "…" : "")")
                case ("GNU", 4):
                    noteRows.append("GNU goldVersion=\(String(decoding: desc.prefix { $0 != 0 }.prefix(256), as: UTF8.self).debugDescription)")
                case ("GNU", 5):
                    var p = descStart
                    while p + 8 <= descStart + descsz {
                        let propertyType = reader.u(data, p, 4), propertySize = Int(reader.u(data, p + 4, 4))
                        guard p + 8 + propertySize <= descStart + descsz else { incomplete = true; break }
                        let bits = propertySize >= 4 ? reader.u(data, p + 8, 4) : 0
                        if propertyType == 0xc000_0002 {
                            let set = [(1, "IBT"), (2, "SHSTK")].filter { bits & UInt64($0.0) != 0 }.map(\.1)
                            properties.append("x86Features = \(set.isEmpty ? "none" : set.joined(separator: ","))")
                        } else if propertyType == 0xc000_0000, machine == 183 {
                            let set = [(1, "BTI"), (2, "PAC")].filter { bits & UInt64($0.0) != 0 }.map(\.1)
                            properties.append("aarch64Features = \(set.isEmpty ? "none" : set.joined(separator: ","))")
                        }
                        noteRows.append("GNU property type=0x\(String(propertyType, radix: 16)) size=\(propertySize) value=0x\(String(bits, radix: 16))")
                        p += 8 + (propertySize + (w ? 7 : 3)) / (w ? 8 : 4) * (w ? 8 : 4)
                    }
                case ("Go", 4):
                    noteRows.append("Go buildID=\(String(decoding: desc.prefix(256), as: UTF8.self).debugDescription)")
                case ("Android", 1) where descsz >= 4:
                    noteRows.append("Android apiLevel=\(reader.u(data, descStart, 4))")
                case ("FDO", 0xcafe_1a7e):
                    noteRows.append("FDO packageMetadata=\(String(decoding: desc.prefix { $0 != 0 }.prefix(1024), as: UTF8.self).debugDescription)")
                default:
                    if owner == "AMDGPU" || owner == "AMD" { gpuNotes.append((owner, kind, descsz)) }
                    noteRows.append("\(owner.debugDescription) type=\(kind) descriptionBytes=\(descsz)")
                }
                at = descStart + padded(descsz)
            }
        }

        // Symbol names only feed hardening indicators; values and bindings are not reported.
        var symbolNames = Set<String>(), definedNames = Set<String>()
        let symbolSize: UInt64 = w ? 24 : 16
        for section in sections where section.type == 2 || section.type == 11 {
            guard Int(section.link) < sections.count, let symbols = try table(section, limit: 8 << 20),
                  let strings = try table(sections[Int(section.link)], limit: 8 << 20) else { incomplete = true; continue }
            for index in 0..<(symbols.count / Int(symbolSize)) {
                let name = reader.u(symbols, index * Int(symbolSize), 4)
                if name != 0, let value = string(strings, name) {
                    symbolNames.insert(value)
                    if reader.u(symbols, index * Int(symbolSize) + (w ? 6 : 14), 2) != 0 { definedNames.insert(value) }
                }
            }
        }

        let typeName = [0: "none", 1: "relocatable", 2: "executable", 3: "sharedObject", 4: "core"][Int(type)] ?? "0x\(String(type, radix: 16))"
        let machines: [UInt64: String] = [3: "x86", 8: "MIPS", 20: "PowerPC", 21: "PowerPC64", 22: "S390", 40: "ARM",
                                          62: "x86-64", 183: "AArch64", 190: "CUDA", 224: "AMDGPU", 243: "RISC-V", 247: "BPF", 258: "LoongArch"]
        let systems: [UInt8: String] = [0: "SYSV", 3: "GNU/Linux", 6: "Solaris", 9: "FreeBSD", 12: "OpenBSD", 97: "ARM", 255: "standalone"]
        let headerRows = [
            "class = \(w ? "ELF64" : "ELF32")", "byteOrder = \(reader.little ? "little" : "big")",
            "osABI = \(systems[ident[7]] ?? String(ident[7]))", "type = \(typeName)",
            "machine = \(machines[machine] ?? "machine(\(machine))")", "entry = 0x\(String(entry, radix: 16))",
            "flags = 0x\(String(flags, radix: 16))", "programHeaders = \(phnum)", "sections = \(shnum)",
            "fileSize = \(size)"
        ] + notes

        func permissions(_ value: UInt64) -> String {
            (value & 4 != 0 ? "r" : "-") + (value & 2 != 0 ? "w" : "-") + (value & 1 != 0 ? "x" : "-")
        }
        let segmentNames: [UInt64: String] = [0: "NULL", 1: "LOAD", 2: "DYNAMIC", 3: "INTERP", 4: "NOTE", 5: "SHLIB", 6: "PHDR", 7: "TLS",
                                              0x6474_e550: "GNU_EH_FRAME", 0x6474_e551: "GNU_STACK", 0x6474_e552: "GNU_RELRO",
                                              0x6474_e553: "GNU_PROPERTY"]
        func hex(_ value: UInt64) -> String { "0x" + String(value, radix: 16) }
        let segmentRows = segments.map { segment in
            "\(segmentNames[segment.type] ?? hex(segment.type)) \(permissions(segment.flags)) offset=\(hex(segment.offset)) vaddr=\(hex(segment.vaddr)) fileSize=\(segment.filesz) memorySize=\(segment.memsz) align=\(segment.align)"
                + (segment.filesz > 0 && (segment.offset > size || segment.filesz > size - segment.offset) ? " outOfFile" : "")
        }
        let sectionNames: [UInt64: String] = [0: "NULL", 1: "PROGBITS", 2: "SYMTAB", 3: "STRTAB", 4: "RELA", 5: "HASH", 6: "DYNAMIC", 7: "NOTE",
                                              8: "NOBITS", 9: "REL", 11: "DYNSYM", 14: "INIT_ARRAY", 15: "FINI_ARRAY", 17: "GROUP",
                                              0x6fff_fff6: "GNU_HASH", 0x6fff_fffd: "VERDEF", 0x6fff_fffe: "VERNEED", 0x6fff_ffff: "VERSYM"]
        let sectionRows = sections.enumerated().dropFirst().map { index, section in
            let flagText = [(1, "W"), (2, "A"), (4, "X")].filter { section.flags & UInt64($0.0) != 0 }.map(\.1).joined()
            return "[\(index)] \(names[index].debugDescription) \(sectionNames[section.type] ?? hex(section.type)) flags=\(flagText.isEmpty ? "-" : flagText) address=\(hex(section.addr)) offset=\(hex(section.offset)) size=\(section.size)"
                + (section.type != 8 && section.size > 0 && (section.offset > size || section.size > size - section.offset) ? " outOfFile" : "")
        }

        // Indicators, not proof: the runtime loader and kernel make the final decisions.
        let flags1 = dynamicValue(0x6fff_fffb) ?? 0, dtFlags = dynamicValue(30) ?? 0
        let bindNow = dynamicValue(24) != nil || dtFlags & 8 != 0 || flags1 & 1 != 0
        let relro = segments.contains { $0.type == 0x6474_e552 }
        let stack = segments.first { $0.type == 0x6474_e551 }
        // Relocatable objects declare the stack request in a section that the linker later turns into PT_GNU_STACK.
        let stackNote = names.firstIndex(of: ".note.GNU-stack").map { sections[$0] }
        let pie: String
        switch type {
        case 2: pie = "no"
        case 3: pie = interpreter != nil || flags1 & 0x0800_0000 != 0 ? "yes" : "sharedLibrary"
        default: pie = "notApplicable"
        }
        let fortified = symbolNames.filter { $0.hasPrefix("__") && $0.hasSuffix("_chk") && $0 != "__stack_chk_fail" }
        var hardening = [
            "pie = \(pie)",
            "nonExecutableStack = \(stack.map { $0.flags & 1 == 0 ? "yes" : "no" } ?? stackNote.map { $0.flags & 4 == 0 ? "yes" : "no" } ?? "undeclared")",
            "relro = \(relro ? (bindNow ? "full" : "partial") : "none")",
            "bindNow = \(bindNow ? "yes" : "no")",
            "textRelocations = \(dynamicValue(22) != nil || dtFlags & 4 != 0 ? "yes" : "no")",
            "writableExecutableSegments = \(segments.filter { $0.type == 1 && $0.flags & 3 == 3 }.count)",
            "stackProtector = \(symbolNames.contains("__stack_chk_fail") || symbolNames.contains("__stack_chk_guard") ? "yes" : "noSymbols")",
            "fortifiedCalls = \(fortified.count)",
            "symbolTable = \(sections.contains { $0.type == 2 } ? "present" : "stripped")",
            "debugInfo = \(names.contains(".debug_info") || names.contains(".zdebug_info") ? "present" : "absent")"
        ]
        hardening += properties

        // Symbol versions as declared in SHT_GNU_verdef and SHT_GNU_verneed; chains are bounded and offsets checked.
        var versionRows = [String]()
        for section in sections where section.type == 0x6fff_fffd || section.type == 0x6fff_fffe {
            guard Int(section.link) < sections.count, let data = try table(section, limit: 1 << 20),
                  let strings = try table(sections[Int(section.link)], limit: 8 << 20) else { incomplete = true; continue }
            func name(_ index: UInt64) -> String { string(strings, index)?.debugDescription ?? "unreadable(\(index))" }
            let needs = section.type == 0x6fff_fffe
            var at = 0
            for _ in 0..<1000 {
                guard at >= 0, at + (needs ? 16 : 20) <= data.count, versionRows.count < 2000 else { incomplete = true; break }
                let count = Int(reader.u(data, at + (needs ? 2 : 6), 2))
                var aux = at + Int(reader.u(data, at + (needs ? 8 : 12), 4))
                var items = [String]()
                for _ in 0..<min(count, 256) {
                    guard aux > at, aux + (needs ? 16 : 8) <= data.count else { incomplete = true; break }
                    if needs {
                        let weak = reader.u(data, aux + 4, 2) & 2 != 0
                        items.append(name(reader.u(data, aux + 8, 4)) + (weak ? " weak" : ""))
                        let next = Int(reader.u(data, aux + 12, 4))
                        if next == 0 { break }; aux += next
                    } else {
                        items.append(name(reader.u(data, aux, 4)))
                        let next = Int(reader.u(data, aux + 4, 4))
                        if next == 0 { break }; aux += next
                    }
                }
                if needs {
                    versionRows.append("needs \(name(reader.u(data, at + 4, 4))): \(items.joined(separator: ", "))")
                } else {
                    let flags = reader.u(data, at + 2, 2)
                    let index = reader.u(data, at + 4, 2)
                    let base = flags & 1 != 0
                    versionRows.append("defines [\(index)] \(items.first ?? "unnamed")\(base ? " base" : "")"
                        + (items.count > 1 ? " parents=\(items.dropFirst().joined(separator: ","))" : ""))
                }
                let next = Int(reader.u(data, at + (needs ? 12 : 16), 4))
                if next == 0 { break }
                at += next
            }
        }

        // Kernel module info is a list of NUL-separated key=value strings; parameter and alias lines are counted.
        var moduleRows = [String]()
        if let index = names.firstIndex(of: ".modinfo") {
            if let data = try table(sections[index], limit: 1 << 20) {
                var counts = [String: Int]()
                for entry in data.split(separator: 0) {
                    let text = String(decoding: entry.prefix(1024), as: UTF8.self)
                    guard let equals = text.firstIndex(of: "=") else { continue }
                    let key = String(text[..<equals]), value = String(text[text.index(after: equals)...])
                    if ["alias", "parm", "parmtype"].contains(key) { counts[key, default: 0] += 1; continue }
                    guard moduleRows.count < 256 else { incomplete = true; break }
                    moduleRows.append("\(key) = \(value.debugDescription)")
                }
                moduleRows += counts.keys.sorted().map { "\($0)Count = \(counts[$0]!)" }
            } else { incomplete = true }
        }

        // Module versions: fixed 64-byte records of a CRC (one word) and a NUL-padded symbol name.
        if let index = names.firstIndex(of: "__versions") {
            let record = 64, crcWidth = reader.wide ? 8 : 4
            if let data = try table(sections[index], limit: 1 << 20) {
                let count = data.count / record
                if data.count % record != 0 { incomplete = true }
                moduleRows.append("versionCount = \(count)")
                for item in 0..<min(count, 2000) {
                    let at = item * record
                    let nameBytes = data[(data.startIndex + at + crcWidth)..<(data.startIndex + at + record)]
                    let name = String(decoding: nameBytes.prefix { $0 != 0 }, as: UTF8.self)
                    moduleRows.append("version \(name.isEmpty ? "unnamed" : name) crc=0x"
                        + String(reader.u(data, at, crcWidth), radix: 16))
                }
                if count > 2000 { incomplete = true }
            } else { incomplete = true }
        }
        for extended in ["__version_ext_names", "__version_ext_crcs"] where names.contains(extended) {
            moduleRows.append("\(extended) = present notRead")
        }

        // An appended module signature: struct module_signature (12 bytes) and a 28-byte marker at the end of the file.
        let marker = Array("~Module signature appended~\n".utf8)
        var signatureRows = [String]()
        if size >= 40, let tail = try reader.bytes(size - 40, 40), Array(tail.suffix(28)) == marker {
            let idType = tail[tail.startIndex + 2]
            let length = UInt64(tail[tail.startIndex + 8]) << 24 | UInt64(tail[tail.startIndex + 9]) << 16
                | UInt64(tail[tail.startIndex + 10]) << 8 | UInt64(tail[tail.startIndex + 11])
            signatureRows = ["appended = yes verified=no",
                             "idType = \(idType == 2 ? "PKCS#7" : idType == 1 ? "X.509" : idType == 0 ? "PGP" : "unknown(\(idType))")",
                             "signatureLength = \(length)"]
            if length <= size - 40 {
                signatureRows.append("range = \(size - 40 - length)..<\(size - 40)")
            } else { signatureRows.append("range = outOfFile"); incomplete = true }
        }

        // Toolchain evidence: .comment producers, Go build info and Rust markers from names and .rodata paths.
        var toolchainRows = [String]()
        func named(_ name: String, limit: UInt64) throws -> Data? {
            guard let at = names.firstIndex(of: name) else { return nil }
            let data = try table(sections[at], limit: limit)
            if data == nil { incomplete = true }
            return data
        }
        if let comment = try named(".comment", limit: 64 << 10) { toolchainRows += ELFToolchains.comments(comment) }
        if let buildInfo = try named(".go.buildinfo", limit: 1 << 20) {
            toolchainRows += (ELFToolchains.goBuildInfo(buildInfo) ?? ["format = unrecognized"]).map { "go " + $0 }
        }
        var goRows = [String]()
        if let table = try named(".gopclntab", limit: 16 << 20) {
            let decoded = GoFunctionTable.rows(table, little: reader.little,
                                                 textFallback: names.firstIndex(of: ".text").map { sections[$0].addr }) ?? (["format = unrecognized"], false)
            goRows = decoded.rows
            if decoded.incomplete { incomplete = true }
        }
        toolchainRows += ELFToolchains.rustMarkers(symbols: symbolNames, strings: try named(".rodata", limit: 8 << 20))

        // Compile units come from uncompressed .debug_info; compressed and .zdebug sections are only named.
        var unitRows = [String]()
        if let index = names.firstIndex(of: ".debug_info") {
            let info = sections[index]
            func debug(_ name: String, limit: UInt64) throws -> Data? {
                guard let at = names.firstIndex(of: name), sections[at].flags & 0x800 == 0 else { return nil }
                return try table(sections[at], limit: limit)
            }
            if info.flags & 0x800 != 0 {
                unitRows = ["units = notRead compressed"]
            } else {
                let limit: UInt64 = 8 << 20
                let truncated = info.size > limit
                if let data = try reader.bytes(info.offset, min(info.size, limit)) {
                    let summary = DWARFUnits.summarize(.init(
                        info: data, abbrev: try debug(".debug_abbrev", limit: 4 << 20),
                        str: try debug(".debug_str", limit: 8 << 20), lineStr: try debug(".debug_line_str", limit: 1 << 20),
                        strOffsets: try debug(".debug_str_offsets", limit: 4 << 20),
                        little: reader.little, relocatable: type == 1, truncated: truncated))
                    unitRows = summary.rows
                    if summary.incomplete { incomplete = true }
                } else { unitRows = ["units = unreadable"]; incomplete = true }
            }
        } else if names.contains(".zdebug_info") {
            unitRows = ["units = notRead compressed"]
        }

        var groups: [ArtifactInspection.Group] = [.init(key: "header", rows: headerRows)]
        if !segmentRows.isEmpty { groups.append(.init(key: "segments", rows: segmentRows)) }
        if !sectionRows.isEmpty { groups.append(.init(key: "sections", rows: sectionRows)) }
        if !noteRows.isEmpty { groups.append(.init(key: "notes", rows: noteRows)) }
        if !dependencies.isEmpty { groups.append(.init(key: "dependencies", rows: dependencies)) }
        groups.append(.init(key: "hardening", rows: hardening))
        if !toolchainRows.isEmpty { groups.append(.init(key: "toolchains", rows: toolchainRows)) }
        if !goRows.isEmpty { groups.append(.init(key: "goFunctions", rows: goRows)) }
        if !versionRows.isEmpty { groups.append(.init(key: "symbolVersions", rows: versionRows)) }
        if !moduleRows.isEmpty { groups.append(.init(key: "moduleInfo", rows: moduleRows)) }
        if !signatureRows.isEmpty { groups.append(.init(key: "moduleSignature", rows: signatureRows)) }
        if !unitRows.isEmpty { groups.append(.init(key: "compileUnits", rows: unitRows)) }
        if let gpuRows = GPUCodeObject.rows(machine: machine, flags: flags, osABI: ident[7], abiVersion: ident[8],
                                            sectionNames: names, definedNames: definedNames, notes: gpuNotes) {
            if gpuRows.filter({ $0.hasPrefix("kernel ") }).count >= 2000 { incomplete = true }
            groups.append(.init(key: "gpuCodeObject", rows: gpuRows))
        }
        if type == 4 {
            let core = ELFCore.decode(coreNotes, wide: w, little: reader.little, machine: machine)
            if core.incomplete { incomplete = true }
            groups.append(.init(key: "crash", rows: core.process))
            if !core.threads.isEmpty { groups.append(.init(key: "threads", rows: core.threads)) }
            if !core.mappings.isEmpty { groups.append(.init(key: "mappings", rows: core.mappings)) }
        }
        let classRows = ELFSymbols.cppClasses(definedNames)
        if !classRows.isEmpty { groups.append(.init(key: "cppClasses", rows: classRows)) }
        let uniffiRows = ELFSymbols.uniffi(definedNames)
        if !uniffiRows.isEmpty { groups.append(.init(key: "uniffi", rows: uniffiRows)) }
        return ArtifactInspection(format: "ELF", groups: groups, incomplete: incomplete)
    }
}
