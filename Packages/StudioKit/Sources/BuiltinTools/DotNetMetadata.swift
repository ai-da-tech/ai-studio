import CryptoKit
import Foundation

/// Offline .NET (ECMA-335) CLI header, metadata root and the ManifestResource table of a PE file. Tables are
/// walked only far enough to locate ManifestResource; no IL, signatures or resource values are decoded.
enum DotNetMetadata {
    static let maximumResources = 5000
    static let maximumMetadata: UInt64 = 16 * 1024 * 1024

    private static func u(_ data: Data, _ at: Int, _ width: Int) -> UInt64 {
        guard at >= 0, width >= 0, at + width <= data.count else { return 0 }
        var value: UInt64 = 0
        for index in (0..<width).reversed() { value = value << 8 | UInt64(data[data.startIndex + at + index]) }
        return value
    }

    /// Column kinds of the ECMA-335 II.22 tables that precede ManifestResource (0x28).
    private enum Column { case fixed(Int), string, guid, blob, table(Int), coded([Int?], Int) }

    private static let typeDefOrRef: Column = .coded([0x02, 0x01, 0x1b], 2)
    private static let hasConstant: Column = .coded([0x04, 0x08, 0x17], 2)
    private static let hasCustomAttribute: Column = .coded([0x06, 0x04, 0x01, 0x02, 0x08, 0x09, 0x0a, 0x00, 0x0e, 0x17, 0x14, 0x11,
                                                            0x1a, 0x1b, 0x20, 0x23, 0x26, 0x27, 0x28, 0x2a, 0x2c, 0x2b], 5)
    private static let hasFieldMarshal: Column = .coded([0x04, 0x08], 1)
    private static let hasDeclSecurity: Column = .coded([0x02, 0x06, 0x20], 2)
    private static let memberRefParent: Column = .coded([0x02, 0x01, 0x1a, 0x06, 0x1b], 3)
    private static let hasSemantics: Column = .coded([0x14, 0x17], 1)
    private static let methodDefOrRef: Column = .coded([0x06, 0x0a], 1)
    private static let memberForwarded: Column = .coded([0x04, 0x06], 1)
    private static let implementation: Column = .coded([0x26, 0x23, 0x27], 2)
    private static let customAttributeType: Column = .coded([nil, nil, 0x06, 0x0a, nil], 3)
    private static let resolutionScope: Column = .coded([0x00, 0x1a, 0x23, 0x01], 2)

    private static let schema: [[Column]] = [
        [.fixed(2), .string, .guid, .guid, .guid],                                   // 0x00 Module
        [resolutionScope, .string, .string],                                          // 0x01 TypeRef
        [.fixed(4), .string, .string, typeDefOrRef, .table(0x04), .table(0x06)],      // 0x02 TypeDef
        [.table(0x04)],                                                               // 0x03 FieldPtr
        [.fixed(2), .string, .blob],                                                  // 0x04 Field
        [.table(0x06)],                                                               // 0x05 MethodPtr
        [.fixed(4), .fixed(2), .fixed(2), .string, .blob, .table(0x08)],              // 0x06 MethodDef
        [.table(0x08)],                                                               // 0x07 ParamPtr
        [.fixed(2), .fixed(2), .string],                                              // 0x08 Param
        [.table(0x02), typeDefOrRef],                                                 // 0x09 InterfaceImpl
        [memberRefParent, .string, .blob],                                            // 0x0a MemberRef
        [.fixed(2), hasConstant, .blob],                                              // 0x0b Constant
        [hasCustomAttribute, customAttributeType, .blob],                             // 0x0c CustomAttribute
        [hasFieldMarshal, .blob],                                                     // 0x0d FieldMarshal
        [.fixed(2), hasDeclSecurity, .blob],                                          // 0x0e DeclSecurity
        [.fixed(2), .fixed(4), .table(0x02)],                                         // 0x0f ClassLayout
        [.fixed(4), .table(0x04)],                                                    // 0x10 FieldLayout
        [.blob],                                                                      // 0x11 StandAloneSig
        [.table(0x02), .table(0x14)],                                                 // 0x12 EventMap
        [.table(0x14)],                                                               // 0x13 EventPtr
        [.fixed(2), .string, typeDefOrRef],                                           // 0x14 Event
        [.table(0x02), .table(0x17)],                                                 // 0x15 PropertyMap
        [.table(0x17)],                                                               // 0x16 PropertyPtr
        [.fixed(2), .string, .blob],                                                  // 0x17 Property
        [.fixed(2), .table(0x06), hasSemantics],                                      // 0x18 MethodSemantics
        [.table(0x02), methodDefOrRef, methodDefOrRef],                               // 0x19 MethodImpl
        [.string],                                                                    // 0x1a ModuleRef
        [.blob],                                                                      // 0x1b TypeSpec
        [.fixed(2), memberForwarded, .string, .table(0x1a)],                          // 0x1c ImplMap
        [.fixed(4), .table(0x04)],                                                    // 0x1d FieldRVA
        [.fixed(4), .fixed(4)],                                                       // 0x1e ENCLog
        [.fixed(4)],                                                                  // 0x1f ENCMap
        [.fixed(4), .fixed(2), .fixed(2), .fixed(2), .fixed(2), .fixed(4), .blob, .string, .string], // 0x20 Assembly
        [.fixed(4)],                                                                  // 0x21 AssemblyProcessor
        [.fixed(4), .fixed(4), .fixed(4)],                                            // 0x22 AssemblyOS
        [.fixed(2), .fixed(2), .fixed(2), .fixed(2), .fixed(4), .blob, .string, .string, .blob], // 0x23 AssemblyRef
        [.fixed(4), .table(0x23)],                                                    // 0x24 AssemblyRefProcessor
        [.fixed(4), .fixed(4), .fixed(4), .table(0x23)],                              // 0x25 AssemblyRefOS
        [.fixed(4), .string, .blob],                                                  // 0x26 File
        [.fixed(4), .fixed(4), .string, .string, implementation],                     // 0x27 ExportedType
        [.fixed(4), .fixed(4), .string, implementation]                               // 0x28 ManifestResource
    ]

    /// Groups for the CLI header at `cli`. `read(rva, count)` returns mapped bytes or nil when unmapped,
    /// outside the file or over the caller's read budget.
    static func groups(cli: Data, read: (UInt64, UInt64) throws -> Data?) throws -> (groups: [ArtifactInspection.Group], incomplete: Bool) {
        guard cli.count >= 72, u(cli, 0, 4) >= 72 else { return ([.init(key: "dotNet", rows: ["cliHeader = invalid"])], true) }
        var incomplete = false
        let flags = u(cli, 16, 4), token = u(cli, 20, 4)
        let metadataRVA = u(cli, 8, 4), metadataSize = u(cli, 12, 4)
        let resourcesRVA = u(cli, 24, 4), resourcesSize = u(cli, 28, 4)
        func hex(_ value: UInt64) -> String { "0x" + String(value, radix: 16) }
        func flag(_ bit: UInt64) -> String { flags & bit != 0 ? "yes" : "no" }
        var rows = [
            "runtime = \(u(cli, 4, 2)).\(u(cli, 6, 2))", "ilOnly = \(flag(1))", "requires32Bit = \(flag(2))", "prefers32Bit = \(flag(0x20000))",
            "strongNameSigned = \(flag(8))", "nativeEntryPoint = \(flag(0x10))",
            "entryPointToken = \(token == 0 ? "none" : hex(token))", "resourcesBytes = \(resourcesSize)"
        ]
        guard metadataSize >= 20, metadataSize <= maximumMetadata, let metadata = try read(metadataRVA, metadataSize),
              u(metadata, 0, 4) == 0x424a_5342 else {
            rows.append("metadata = unreadable")
            return ([.init(key: "dotNet", rows: rows)], true)
        }
        let versionLength = Int(u(metadata, 12, 4))
        guard versionLength <= 255, 16 + versionLength + 4 <= metadata.count else {
            rows.append("metadata = invalid")
            return ([.init(key: "dotNet", rows: rows)], true)
        }
        let version = String(decoding: metadata[metadata.startIndex + 16..<metadata.startIndex + 16 + versionLength].prefix { $0 != 0 }, as: UTF8.self)
        rows.append("metadataVersion = \(version.debugDescription)")

        // Stream headers: offset, size and a zero-terminated name padded to four bytes.
        var streams = [String: Range<Int>]()
        var cursor = 16 + (versionLength + 3) / 4 * 4
        let streamCount = Int(u(metadata, cursor + 2, 2))
        cursor += 4
        var streamRows = [String]()
        for _ in 0..<min(streamCount, 16) {
            guard cursor + 8 < metadata.count else { incomplete = true; break }
            let offset = Int(u(metadata, cursor, 4)), length = Int(u(metadata, cursor + 4, 4))
            let nameBytes = metadata[(metadata.startIndex + cursor + 8)...].prefix(32).prefix { $0 != 0 }
            let name = String(decoding: nameBytes, as: UTF8.self)
            cursor += 8 + (nameBytes.count + 4) / 4 * 4
            let inside = offset <= metadata.count && length <= metadata.count - offset
            if inside, streams[name] == nil { streams[name] = offset..<offset + length }
            streamRows.append("\(name)=\(length)\(inside ? "" : " outOfRange")")
            if !inside { incomplete = true }
        }
        rows.append("streams = \(streamRows.joined(separator: ", "))")

        guard let tables = streams["#~"] ?? streams["#-"] else {
            rows.append("tables = absent")
            return ([.init(key: "dotNet", rows: rows)], true)
        }
        let heap = metadata[(metadata.startIndex + tables.lowerBound)..<(metadata.startIndex + tables.upperBound)]
        let tableData = Data(heap)
        guard tableData.count >= 24 else {
            rows.append("tables = invalid")
            return ([.init(key: "dotNet", rows: rows)], true)
        }
        let heapSizes = u(tableData, 6, 1), valid = u(tableData, 8, 8)
        var counts = [Int](repeating: 0, count: 64)
        cursor = 24
        for index in 0..<64 where valid >> UInt64(index) & 1 == 1 {
            guard cursor + 4 <= tableData.count else { rows.append("tables = truncated"); return ([.init(key: "dotNet", rows: rows)], true) }
            counts[index] = Int(u(tableData, cursor, 4))
            cursor += 4
        }
        if heapSizes & 0x40 != 0 { cursor += 4 }  // uncompressed #- streams carry an extra word
        let stringWidth = heapSizes & 1 != 0 ? 4 : 2, guidWidth = heapSizes & 2 != 0 ? 4 : 2, blobWidth = heapSizes & 4 != 0 ? 4 : 2
        func width(_ column: Column) -> Int {
            switch column {
            case let .fixed(size): size
            case .string: stringWidth
            case .guid: guidWidth
            case .blob: blobWidth
            case let .table(index): counts[index] < 0x10000 ? 2 : 4
            case let .coded(targets, bits):
                targets.compactMap { $0 }.map { counts[$0] }.max() ?? 0 < 1 << (16 - bits) ? 2 : 4
            }
        }
        var starts = [Int](), rowWidths = [[Int]]()
        for columns in schema {
            let widths = columns.map(width)
            starts.append(cursor)
            rowWidths.append(widths)
            let (product, overflow) = widths.reduce(0, +).multipliedReportingOverflow(by: counts[starts.count - 1])
            guard !overflow, product <= tableData.count else { rows.append("tables = truncated"); return ([.init(key: "dotNet", rows: rows)], true) }
            cursor += product
        }
        // Tables after 0x28 are not needed; ManifestResource must still fit in the stream.
        guard cursor <= tableData.count else { rows.append("tables = truncated"); return ([.init(key: "dotNet", rows: rows)], true) }
        func cell(_ table: Int, _ row: Int, _ column: Int) -> UInt64 {
            let widths = rowWidths[table]
            let at = starts[table] + row * widths.reduce(0, +) + widths.prefix(column).reduce(0, +)
            return u(tableData, at, widths[column])
        }
        let stringsHeap = streams["#Strings"].map { Data(metadata[(metadata.startIndex + $0.lowerBound)..<(metadata.startIndex + $0.upperBound)]) } ?? Data()
        func string(_ index: UInt64) -> String {
            guard index < stringsHeap.count else { incomplete = true; return "unreadable" }
            let bytes = stringsHeap[(stringsHeap.startIndex + Int(index))...].prefix(1024)
            guard let end = bytes.firstIndex(of: 0) else { incomplete = true; return "unreadable" }
            return String(decoding: bytes[bytes.startIndex..<end], as: UTF8.self)
        }
        rows += ["typeDefinitions = \(counts[0x02])", "methodDefinitions = \(counts[0x06])", "assemblyReferences = \(counts[0x23])",
                 "manifestResources = \(counts[0x28])"]
        if counts[0x20] > 0 {
            let number = (1...4).map { String(cell(0x20, 0, $0)) }.joined(separator: ".")
            rows.insert("assembly = \(string(cell(0x20, 0, 7)).debugDescription) version=\(number)", at: 0)
        } else { rows.insert("assembly = none (module)", at: 0) }
        var groups = [ArtifactInspection.Group(key: "dotNet", rows: rows)]
        guard counts[0x28] > 0 else { return (groups, incomplete) }

        // Embedded resources are a 4-byte length followed by the bytes, at an offset inside the CLI resources directory.
        var resourceRows = [String](), bamlRows = [String]()
        for row in 0..<min(counts[0x28], maximumResources) {
            let offset = cell(0x28, row, 0), attributes = cell(0x28, row, 1), name = string(cell(0x28, row, 2))
            let coded = cell(0x28, row, 3), target = Int(coded >> 2), tag = coded & 3
            let visibility = attributes & 7 == 1 ? "public" : attributes & 7 == 2 ? "private" : "visibility(\(attributes & 7))"
            var line = "\(name.debugDescription) \(visibility)"
            if target == 0 {
                line += " embedded offset=\(hex(offset))"
                if offset <= resourcesSize, resourcesSize - offset >= 4, let prefix = try read(resourcesRVA + offset, 4) {
                    let length = u(prefix, 0, 4)
                    if length <= resourcesSize - offset - 4, let body = try read(resourcesRVA + offset + 4, length) {
                        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
                        line += " bytes=\(length) sha256=\(digest)" + (u(body, 0, 4) == 0xbeef_cace ? " resourceSet" : "")
                        if u(body, 0, 4) == 0xbeef_cace, name.hasSuffix(".g.resources") {
                            if let index = try? DotNetResourceSet.index(body) {
                                let baml = DotNetResourceSet.bamlRows(body, index: index, prefix: "\(name.debugDescription) ")
                                bamlRows += baml.rows
                                incomplete = incomplete || baml.incomplete
                            } else {
                                bamlRows.append("\(name.debugDescription) resourceSet=unreadable")
                                incomplete = true
                            }
                        }
                    } else { line += " bytes=\(length) unreadable"; incomplete = true }
                } else { line += " outOfRange"; incomplete = true }
            } else if tag == 0, target <= counts[0x26] {
                line += " file=\(string(cell(0x26, target - 1, 1)).debugDescription) offset=\(hex(offset))"
            } else if tag == 1, target <= counts[0x23] {
                line += " assembly=\(string(cell(0x23, target - 1, 6)).debugDescription)"
            } else {
                line += " implementation=invalid"
                incomplete = true
            }
            resourceRows.append(line)
        }
        if counts[0x28] > maximumResources { incomplete = true }
        groups.append(.init(key: "manifestResources", rows: resourceRows))
        if !bamlRows.isEmpty { groups.append(.init(key: "baml", rows: Array(bamlRows.prefix(maximumResources)))) }
        return (groups, incomplete)
    }
}
