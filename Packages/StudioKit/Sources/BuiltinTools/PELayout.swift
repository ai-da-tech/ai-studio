import CryptoKit
import Foundation

/// Offline PE/COFF layout: headers, sections, declared imports, the Authenticode certificate table and
/// hardening flags. Nothing is loaded or resolved; the first Authenticode signature is checked offline (PEAuthenticode). Reads share a 32 MiB budget.
enum PELayout {
    static let maximumImports = 5000

    private struct Reader {
        let file: FileHandle
        let size: UInt64
        var budget: UInt64 = 32 * 1024 * 1024

        mutating func bytes(_ offset: UInt64, _ count: UInt64) throws -> Data? {
            guard count <= budget, offset <= size, count <= size - offset else { return nil }
            budget -= count
            if count == 0 { return Data() }
            try file.seek(toOffset: offset)
            guard let data = try file.read(upToCount: Int(count)), data.count == count else { return nil }
            return Data(data)
        }
    }

    private static func u(_ data: Data, _ at: Int, _ width: Int) -> UInt64 {
        guard at >= 0, at + width <= data.count else { return 0 }
        var value: UInt64 = 0
        for index in (0..<width).reversed() { value = value << 8 | UInt64(data[data.startIndex + at + index]) }
        return value
    }

    private struct Section { let name: String, virtualSize: UInt64, address: UInt64, rawSize: UInt64, rawOffset: UInt64, flags: UInt64 }

    /// True when the file starts with an MZ header pointing at a PE signature.
    static func isPE(_ file: FileHandle) throws -> Bool {
        defer { try? file.seek(toOffset: 0) }
        try file.seek(toOffset: 0)
        guard let dos = try file.read(upToCount: 64), dos.count == 64, dos.prefix(2) == Data("MZ".utf8) else { return false }
        try file.seek(toOffset: u(dos, 0x3c, 4))
        return try file.read(upToCount: 4) == Data([0x50, 0x45, 0, 0])
    }

    static func inspect(_ file: FileHandle) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let size = try file.seekToEnd()
        var reader = Reader(file: file, size: size)
        guard let dos = try reader.bytes(0, 64), dos.prefix(2) == Data("MZ".utf8) else { throw invalid }
        let peOffset = u(dos, 0x3c, 4)
        guard let coff = try reader.bytes(peOffset, 24), coff.prefix(4) == Data([0x50, 0x45, 0, 0]) else { throw invalid }
        var incomplete = false
        let machine = u(coff, 4, 2), sectionCount = u(coff, 6, 2), timestamp = u(coff, 8, 4)
        let optionalSize = u(coff, 20, 2), characteristics = u(coff, 22, 2)
        guard let optional = try reader.bytes(peOffset + 24, optionalSize), optional.count >= 2 else { throw invalid }
        let magic = u(optional, 0, 2)
        let plus = magic == 0x20b
        guard plus || magic == 0x10b else { throw invalid }
        let entry = u(optional, 16, 4)
        let imageBase = plus ? u(optional, 24, 8) : u(optional, 28, 4)
        let subsystem = u(optional, 68, 2), dllFlags = u(optional, 70, 2)
        let directoryCount = min(u(optional, plus ? 108 : 92, 4), 16)
        let directoryStart = plus ? 112 : 96
        func directory(_ index: Int) -> (address: UInt64, size: UInt64)? {
            guard UInt64(index) < directoryCount, directoryStart + index * 8 + 8 <= optional.count else { return nil }
            let address = u(optional, directoryStart + index * 8, 4), length = u(optional, directoryStart + index * 8 + 4, 4)
            return address == 0 ? nil : (address, length)
        }

        func hex(_ value: UInt64) -> String { "0x" + String(value, radix: 16) }
        var sections = [Section]()
        let tableOffset = peOffset + 24 + optionalSize
        if let table = try reader.bytes(tableOffset, min(sectionCount, 96) * 40) {
            for index in 0..<Int(min(sectionCount, 96)) {
                let at = index * 40
                sections.append(Section(
                    name: String(decoding: table[table.startIndex + at..<table.startIndex + at + 8].prefix { $0 != 0 }, as: UTF8.self),
                    virtualSize: u(table, at + 8, 4), address: u(table, at + 12, 4), rawSize: u(table, at + 16, 4),
                    rawOffset: u(table, at + 20, 4), flags: u(table, at + 36, 4)))
            }
            if sectionCount > 96 { incomplete = true }
        } else { incomplete = true }

        func offset(_ rva: UInt64) -> UInt64? {
            for section in sections where rva >= section.address && rva - section.address < max(section.virtualSize, section.rawSize) {
                let delta = rva - section.address
                return delta < section.rawSize ? section.rawOffset + delta : nil
            }
            return nil
        }
        // Strings and thunk arrays are read in small windows; every window is charged to the budget.
        func cString(_ rva: UInt64) throws -> String? {
            guard let at = offset(rva), let data = try reader.bytes(at, min(512, size - at)) else { return nil }
            guard let end = data.firstIndex(of: 0) else { return nil }
            return String(decoding: data[data.startIndex..<end], as: UTF8.self)
        }
        let thunkSize: UInt64 = plus ? 8 : 4
        var functionCount = 0
        func functions(_ rva: UInt64) throws -> [String] {
            var names = [String]()
            guard var at = offset(rva) else { incomplete = true; return names }
            while functionCount < maximumImports {
                guard let thunk = try reader.bytes(at, thunkSize) else { incomplete = true; break }
                let value = u(thunk, 0, Int(thunkSize))
                if value == 0 { break }
                functionCount += 1
                if value >> (thunkSize * 8 - 1) == 1 {
                    names.append("#\(value & 0xffff)")
                } else if let name = try cString((value & 0x7fff_ffff) + 2) {
                    names.append(name)
                } else { names.append("unreadable"); incomplete = true }
                at += thunkSize
            }
            if functionCount >= maximumImports { incomplete = true }
            return names
        }

        var importRows = [String]()
        if let imports = directory(1) {
            var descriptor = imports.address
            for _ in 0..<1000 {
                guard let at = offset(descriptor), let entry = try reader.bytes(at, 20) else { incomplete = true; break }
                let lookup = u(entry, 0, 4), name = u(entry, 12, 4), bound = u(entry, 16, 4)
                if lookup == 0 && name == 0 && bound == 0 { break }
                let library = try cString(name) ?? "unreadable"
                let list = try functions(lookup != 0 ? lookup : bound)
                importRows.append("\(library.debugDescription) functions=\(list.count): \(list.prefix(64).joined(separator: ", "))\(list.count > 64 ? ", …" : "")")
                descriptor += 20
            }
        }
        if let delayed = directory(13) {
            var descriptor = delayed.address
            for _ in 0..<1000 {
                guard let at = offset(descriptor), let entry = try reader.bytes(at, 32) else { incomplete = true; break }
                let name = u(entry, 4, 4), lookup = u(entry, 16, 4)
                if name == 0 && lookup == 0 { break }
                let library = try cString(name) ?? "unreadable"
                let list = lookup != 0 ? try functions(lookup) : []
                importRows.append("delayed \(library.debugDescription) functions=\(list.count): \(list.prefix(64).joined(separator: ", "))\(list.count > 64 ? ", …" : "")")
                descriptor += 32
            }
        }

        // Export directory: named entries first (name → ordinal), then ordinal-only slots; RVAs inside
        // the directory are forwarder strings ("OTHER.Function"). Up to maximumImports entries are listed.
        var exportRows = [String]()
        if let exports = directory(0) {
            if let at = offset(exports.address), let header = try reader.bytes(at, 40) {
                let library = try cString(u(header, 12, 4)) ?? "unreadable"
                let base = u(header, 16, 4), addressCount = u(header, 20, 4), nameCount = u(header, 24, 4)
                let addressTable = u(header, 28, 4), nameTable = u(header, 32, 4), ordinalTable = u(header, 36, 4)
                exportRows.append("library = \(library.debugDescription)")
                exportRows.append("ordinalBase = \(base)")
                exportRows.append("functions = \(addressCount)")
                exportRows.append("names = \(nameCount)")
                let limit = UInt64(maximumImports)
                var addresses = [UInt64]()
                if addressCount > 0, let table = offset(addressTable),
                   let data = try reader.bytes(table, min(addressCount, limit) * 4) {
                    addresses = (0..<Int(min(addressCount, limit))).map { u(data, $0 * 4, 4) }
                } else if addressCount > 0 { incomplete = true }
                if addressCount > limit || nameCount > limit { incomplete = true }
                func target(_ index: Int) throws -> String {
                    guard index < addresses.count else { incomplete = true; return "unreadable" }
                    let rva = addresses[index]
                    if rva >= exports.address && rva - exports.address < exports.size {
                        return "forwarder=" + (try cString(rva) ?? "unreadable").debugDescription
                    }
                    return "address=\(hex(rva))"
                }
                var named = Set<Int>()
                if nameCount > 0, let names = offset(nameTable), let ordinals = offset(ordinalTable),
                   let nameData = try reader.bytes(names, min(nameCount, limit) * 4),
                   let ordinalData = try reader.bytes(ordinals, min(nameCount, limit) * 2) {
                    for index in 0..<Int(min(nameCount, limit)) {
                        let slot = Int(u(ordinalData, index * 2, 2))
                        named.insert(slot)
                        let name = try cString(u(nameData, index * 4, 4)) ?? "unreadable"
                        exportRows.append("\(name.debugDescription) ordinal=\(base + UInt64(slot)) \(try target(slot))")
                    }
                } else if nameCount > 0 { incomplete = true }
                for slot in addresses.indices where !named.contains(slot) && addresses[slot] != 0 {
                    exportRows.append("#\(base + UInt64(slot)) \(try target(slot))")
                }
            } else { exportRows = ["directory = unreadable"]; incomplete = true }
        }

        // Resource tree: type → name → language. Only the layout is listed, resource bytes are not read.
        var resourceRows = [String]()
        var versionLeaf: (address: UInt64, size: UInt64)?
        if let resources = directory(2), let root = offset(resources.address) {
            let kinds: [UInt64: String] = [1: "cursor", 2: "bitmap", 3: "icon", 4: "menu", 5: "dialog", 6: "string", 9: "accelerator",
                                           10: "rcdata", 11: "messageTable", 12: "groupCursor", 14: "groupIcon", 16: "version",
                                           17: "dlgInclude", 19: "plugPlay", 20: "vxd", 21: "aniCursor", 22: "aniIcon", 23: "html", 24: "manifest"]
            var visited = 0
            func entries(_ at: UInt64) throws -> [(id: UInt64, named: Bool, child: UInt64, isDirectory: Bool)]? {
                guard let header = try reader.bytes(at, 16) else { return nil }
                let count = min(u(header, 12, 2) + u(header, 14, 2), 512)
                guard let data = try reader.bytes(at + 16, count * 8) else { return nil }
                return (0..<Int(count)).map { index in
                    let name = u(data, index * 8, 4), target = u(data, index * 8 + 4, 4)
                    return (name & 0x7fff_ffff, name >> 31 == 1, target & 0x7fff_ffff, target >> 31 == 1)
                }
            }
            func label(_ entry: (id: UInt64, named: Bool, child: UInt64, isDirectory: Bool)) throws -> String {
                guard entry.named else { return String(entry.id) }
                guard let header = try reader.bytes(root + entry.id, 2),
                      let text = try reader.bytes(root + entry.id + 2, min(u(header, 0, 2), 256) * 2) else { return "unreadable" }
                return String(decoding: stride(from: 0, to: text.count - 1, by: 2).map { UInt16(u(text, $0, 2)) }, as: UTF16.self).debugDescription
            }
            if let types = try entries(root) {
                for type in types where type.isDirectory && visited < 2000 {
                    let kind = type.named ? try label(type) : kinds[type.id] ?? "type(\(type.id))"
                    guard let names = try entries(root + type.child) else { incomplete = true; continue }
                    var items = [String]()
                    for name in names where visited < 2000 {
                        visited += 1
                        var languages = [String]()
                        if name.isDirectory, let list = try entries(root + name.child) {
                            for language in list where !language.isDirectory {
                                if let leaf = try reader.bytes(root + language.child, 16) {
                                    languages.append("\(language.id):\(u(leaf, 4, 4))b")
                                    if kind == "version", versionLeaf == nil { versionLeaf = (u(leaf, 0, 4), u(leaf, 4, 4)) }
                                } else { incomplete = true }
                            }
                        } else if name.isDirectory { incomplete = true }
                        items.append("\(try label(name))[\(languages.joined(separator: ","))]")
                    }
                    resourceRows.append("\(kind) count=\(names.count): \(items.prefix(32).joined(separator: ", "))\(items.count > 32 ? ", …" : "")")
                }
                if visited >= 2000 { incomplete = true }
            } else { resourceRows = ["directory = unreadable"]; incomplete = true }
        } else if directory(2) != nil { resourceRows = ["directory = unreadable"]; incomplete = true }

        // The first version resource: fixed file and product versions and the string table (64 KiB at most).
        var versionRows = [String]()
        if let leaf = versionLeaf {
            if let at = offset(leaf.address), leaf.size <= 64 << 10, let data = try reader.bytes(at, leaf.size) {
                let decoded = PEVersionInfo.rows(data)
                versionRows = decoded.rows
                if decoded.incomplete { incomplete = true }
            } else { versionRows = ["versionInfo = unreadable"]; incomplete = true }
        }

        // Base relocations: blocks per 4 KiB page, entries counted by type. Targets are not applied or checked.
        var relocationRows = [String]()
        if let relocations = directory(5) {
            if let at = offset(relocations.address), relocations.size <= 8 << 20, let data = try reader.bytes(at, relocations.size) {
                let decoded = PEVersionInfo.relocations(data)
                relocationRows = decoded.rows
                if decoded.incomplete { incomplete = true }
            } else { relocationRows = ["table = unreadable"]; incomplete = true }
        }

        // Rich header: XOR-masked linker records between the DOS stub and the PE signature. Undocumented; indicative only.
        var richRows = [String]()
        if peOffset > 0x80, peOffset <= 4096, let stub = try reader.bytes(0x80, peOffset - 0x80),
           let marker = stub.range(of: Data("Rich".utf8)), marker.upperBound + 4 <= stub.endIndex {
            let key = u(stub, marker.upperBound - stub.startIndex, 4)
            var records = [String](), at = marker.lowerBound - stub.startIndex - 8, valid = false
            while at >= 0 {
                let first = u(stub, at, 4) ^ key, second = u(stub, at + 4, 4) ^ key
                if first == 0x536e_6144 { valid = true; break }  // "DanS"
                if first != 0 || second != 0 {
                    records.insert("product=\(first >> 16) build=\(first & 0xffff) count=\(second)", at: 0)
                }
                at -= 8
            }
            if valid { richRows = ["key = \(hex(key))"] + records.filter { !$0.hasPrefix("product=0 build=0 ") } }
            else { richRows = ["header = unreadable"]; incomplete = true }
        }

        // The certificate directory holds a file offset, not an RVA. Entries are 8-byte aligned WIN_CERTIFICATE records.
        var certificateRows = [String]()
        if let table = directory(4) {
            if table.size <= 8 << 20, let data = try reader.bytes(table.address, table.size) {
                var at = 0, verified = false
                while at + 8 <= data.count, certificateRows.count < 16 {
                    let length = Int(u(data, at, 4)), revision = u(data, at + 4, 2), type = u(data, at + 6, 2)
                    guard length >= 8, at + length <= data.count else { incomplete = true; break }
                    let blob = data[data.startIndex + at + 8..<data.startIndex + at + length]
                    let digest = SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
                    let kind = [1: "X509", 2: "PKCS7SignedData", 4: "TSStackSigned"][Int(type)] ?? "type(\(type))"
                    certificateRows.append("\(kind) revision=0x\(String(revision, radix: 16)) bytes=\(length - 8) sha256=\(digest)")
                    certificateRows += commonNames(blob).map { "  commonName = \($0.debugDescription)" }
                    if type == 2, !verified {
                        verified = true
                        let layout = PEAuthenticode.Layout(checksumOffset: peOffset + 24 + 64,
                                                           directoryEntryOffset: peOffset + 24 + UInt64(directoryStart + 4 * 8),
                                                           tableOffset: table.address, tableSize: table.size)
                        certificateRows += try PEAuthenticode.verify(Data(blob), file: file, size: size, layout: layout).map { "  " + $0 }
                    }
                    at += (length + 7) / 8 * 8
                }
                certificateRows.append(verified ? "verification = firstPKCS7 imageDigest+signerSignature+chainOffline; timestampsAndRevocationNotChecked"
                                                : "verification = notPerformed")
            } else { certificateRows = ["table = unreadable"]; incomplete = true }
        }

        let machines: [UInt64: String] = [0x14c: "x86", 0x8664: "x86-64", 0xaa64: "ARM64", 0x1c0: "ARM", 0x1c4: "ARMv7", 0xa641: "ARM64EC", 0x200: "IA-64"]
        let subsystems: [UInt64: String] = [1: "native", 2: "windowsGUI", 3: "windowsConsole", 9: "windowsCE", 10: "efiApplication",
                                            11: "efiBootDriver", 12: "efiRuntimeDriver", 14: "xbox", 16: "windowsBoot"]
        let kind = characteristics & 0x2000 != 0 ? "dll" : characteristics & 2 != 0 ? "executable" : "object"
        let headerRows = [
            "format = \(plus ? "PE32+" : "PE32")", "type = \(kind)", "machine = \(machines[machine] ?? "machine(\(hex(machine)))")",
            "timestamp = \(timestamp)", "entry = \(hex(entry))", "imageBase = \(hex(imageBase))",
            "subsystem = \(subsystems[subsystem] ?? String(subsystem))", "characteristics = \(hex(characteristics))",
            "sections = \(sectionCount)", "dotNet = \(directory(14) != nil ? "present" : "absent")", "fileSize = \(size)"
        ]
        let sectionRows = sections.map { section -> String in
            let access = (section.flags & 0x4000_0000 != 0 ? "r" : "-") + (section.flags & 0x8000_0000 != 0 ? "w" : "-") + (section.flags & 0x2000_0000 != 0 ? "x" : "-")
            return "\(section.name.debugDescription) \(access) address=\(hex(section.address)) virtualSize=\(section.virtualSize) offset=\(hex(section.rawOffset)) rawSize=\(section.rawSize)"
                + (section.rawSize > 0 && (section.rawOffset > size || section.rawSize > size - section.rawOffset) ? " outOfFile" : "")
        }
        // Indicators, not proof: the loader and system policy make the final decisions.
        func flag(_ bit: UInt64) -> String { dllFlags & bit != 0 ? "yes" : "no" }
        let hardening = [
            "dynamicBase = \(flag(0x40))", "highEntropyVA = \(plus ? flag(0x20) : "notApplicable")", "nxCompatible = \(flag(0x100))",
            "controlFlowGuard = \(flag(0x4000))", "noSEH = \(flag(0x400))", "forceIntegrity = \(flag(0x80))", "appContainer = \(flag(0x1000))",
            "relocationsStripped = \(characteristics & 1 != 0 ? "yes" : "no")",
            "writableExecutableSections = \(sections.filter { $0.flags & 0xa000_0000 == 0xa000_0000 }.count)",
            "signed = \(certificateRows.isEmpty ? "no" : "certificateTablePresent")"
        ]

        // Go keeps its function table (runtime.pclntab) in .rdata; it is found by its header, addresses from .text.
        // .NET assemblies are skipped so the scan does not spend the read budget their CLI metadata needs.
        var goRows = [String]()
        if directory(14) == nil, let rdata = sections.first(where: { $0.name == ".rdata" }),
           rdata.rawSize > 0, let data = try reader.bytes(rdata.rawOffset, min(rdata.rawSize, 16 << 20)),
           let table = GoFunctionTable.locate(in: data, little: true),
           let decoded = GoFunctionTable.rows(table, little: true,
                                              textFallback: sections.first { $0.name == ".text" }.map { imageBase + $0.address }) {
            goRows = decoded.rows
            if decoded.incomplete { incomplete = true }
        }

        var groups: [ArtifactInspection.Group] = [.init(key: "header", rows: headerRows)]
        if !sectionRows.isEmpty { groups.append(.init(key: "sections", rows: sectionRows)) }
        if !importRows.isEmpty { groups.append(.init(key: "imports", rows: importRows)) }
        if !exportRows.isEmpty { groups.append(.init(key: "exports", rows: exportRows)) }
        if !resourceRows.isEmpty { groups.append(.init(key: "resources", rows: resourceRows)) }
        if !versionRows.isEmpty { groups.append(.init(key: "versionInfo", rows: versionRows)) }
        if !relocationRows.isEmpty { groups.append(.init(key: "relocations", rows: relocationRows)) }
        if !richRows.isEmpty { groups.append(.init(key: "richHeader", rows: richRows)) }
        if !certificateRows.isEmpty { groups.append(.init(key: "certificates", rows: certificateRows)) }
        if !goRows.isEmpty { groups.append(.init(key: "goFunctions", rows: goRows)) }
        groups.append(.init(key: "hardening", rows: hardening))
        if let cli = directory(14) {
            if let at = offset(cli.address), let header = try reader.bytes(at, min(max(cli.size, 72), 4096)) {
                let managed = try DotNetMetadata.groups(cli: header) { rva, count in
                    guard let at = offset(rva) else { return nil }
                    return try reader.bytes(at, count)
                }
                groups += managed.groups
                if managed.incomplete { incomplete = true }
            } else {
                groups.append(.init(key: "dotNet", rows: ["cliHeader = unreadable"]))
                incomplete = true
            }
        }
        return ArtifactInspection(format: "PE", groups: groups, incomplete: incomplete)
    }

    /// Common names (OID 2.5.4.3) found in DER bytes, in order and deduplicated; up to 32 names.
    static func commonNames(_ data: Data) -> [String] {
        let bytes = [UInt8](data), oid: [UInt8] = [0x06, 0x03, 0x55, 0x04, 0x03]
        var names = [String](), index = 0
        while index + oid.count + 2 <= bytes.count, names.count < 32 {
            guard bytes[index..<index + oid.count].elementsEqual(oid) else { index += 1; continue }
            let tag = bytes[index + 5], length = Int(bytes[index + 6])
            let start = index + 7
            if [0x0c, 0x13, 0x16, 0x14].contains(tag), length < 0x80, start + length <= bytes.count {
                let name = String(decoding: bytes[start..<start + length], as: UTF8.self)
                if !names.contains(name) { names.append(name) }
            }
            index += oid.count
        }
        return names
    }
}
