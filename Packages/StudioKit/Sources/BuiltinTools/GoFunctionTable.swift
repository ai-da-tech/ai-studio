import Foundation

/// Go 1.18+ function tables (.gopclntab): header fields and function names with entry addresses.
/// Line tables, file tables and inlining data are not decoded. Older formats are named only.
enum GoFunctionTable {
    static let maximumFunctions = 5000

    /// `textFallback` (the .text address) is used when the stored start is zero, as newer linkers leave it.
    /// Finds a 1.18+ table inside a section that has no name of its own (PE .rdata): a 4-aligned magic followed by
    /// a plausible header. Returns the data from the header on.
    static func locate(in data: Data, little: Bool) -> Data? {
        let bytes = [UInt8](data)
        let magics: [[UInt8]] = little ? [[0xF1, 0xFF, 0xFF, 0xFF], [0xF0, 0xFF, 0xFF, 0xFF]] : [[0xFF, 0xFF, 0xFF, 0xF1], [0xFF, 0xFF, 0xFF, 0xF0]]
        var at = 0
        while at + 16 <= bytes.count {
            if magics.contains(where: { bytes[at..<at + 4].elementsEqual($0) }), bytes[at + 4] == 0, bytes[at + 5] == 0,
               [1, 2, 4].contains(bytes[at + 6]), bytes[at + 7] == 4 || bytes[at + 7] == 8 {
                let candidate = data.subdata(in: data.startIndex + at..<data.endIndex)
                if let decoded = rows(candidate, little: little), !decoded.incomplete || decoded.rows.contains(where: { $0.hasPrefix("function ") }) {
                    return candidate
                }
            }
            at += 4
        }
        return nil
    }

    static func rows(_ data: Data, little: Bool, textFallback: UInt64? = nil) -> (rows: [String], incomplete: Bool)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 8, bytes[4] == 0, bytes[5] == 0 else { return nil }
        func u(_ at: Int, _ width: Int) -> UInt64? {
            guard at >= 0, width <= 8, at <= bytes.count - width else { return nil }
            var value: UInt64 = 0
            for i in 0..<width { value |= UInt64(bytes[at + (little ? i : width - 1 - i)]) << UInt64(8 * i) }
            return value
        }
        guard let magic = u(0, 4) else { return nil }
        let version: String
        switch magic {
        case 0xFFFF_FFF1: version = "1.20+"
        case 0xFFFF_FFF0: version = "1.18-1.19"
        case 0xFFFF_FFFA: return (["format = 1.16-1.17 notDecoded"], false)
        case 0xFFFF_FFFB: return (["format = 1.2-1.15 notDecoded"], false)
        default: return nil
        }
        let pointer = Int(bytes[7])
        guard pointer == 4 || pointer == 8, let count = u(8, pointer), let files = u(8 + pointer, pointer),
              let stored = u(8 + 2 * pointer, pointer), let nameOffset = u(8 + 3 * pointer, pointer),
              let tableOffset = u(8 + 7 * pointer, pointer) else { return (["format = \(version) header=unreadable"], true) }
        let hex = { (v: UInt64) in "0x" + String(v, radix: 16) }
        let text = stored == 0 ? textFallback ?? 0 : stored
        var rows = ["format = \(version)", "pointerSize = \(pointer)", "functions = \(count)", "files = \(files)",
                    "textStart = \(hex(text))" + (stored == 0 ? (textFallback == nil ? " unknown" : " fromTextSection") : "")]
        var incomplete = false
        guard count < UInt64(bytes.count), tableOffset < UInt64(bytes.count), nameOffset < UInt64(bytes.count) else {
            return (rows + ["table = outOfRange"], true)
        }
        let table = Int(tableOffset), names = Int(nameOffset)
        func name(_ offset: UInt64) -> String? {
            let start = names + Int(offset)
            guard offset < UInt64(bytes.count), start < bytes.count else { return nil }
            guard let end = bytes[start..<min(bytes.count, start + 4096)].firstIndex(of: 0) else { return nil }
            return String(decoding: bytes[start..<end], as: UTF8.self)
        }
        var packages = [String: Int]()
        var listed = [String]()
        for index in 0..<Int(count) {
            guard let entry = u(table + 8 * index, 4), let function = u(table + 8 * index + 4, 4),
                  let nameOff = u(table + Int(function) + 4, 4), let label = name(nameOff) else {
                incomplete = true; rows.append("table = unreadable at=\(index)"); break
            }
            // The package is the part before the first dot after the last slash ("net/http.(*Client).Do" → "net/http").
            let slash = label.lastIndex(of: "/").map { label.index(after: $0) } ?? label.startIndex
            let package = label[slash...].firstIndex(where: { $0 == "." || $0 == ":" }).map { String(label[..<$0]) } ?? label
            packages[package, default: 0] += 1
            if listed.count < maximumFunctions { listed.append("function \(label.debugDescription) entry=\(hex(text &+ entry))") }
        }
        if count > UInt64(maximumFunctions) { incomplete = true }
        rows.append("packages = \(packages.count)")
        rows += packages.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(200)
            .map { "package \($0.key.debugDescription) functions=\($0.value)" }
        if packages.count > 200 { incomplete = true }
        return (rows + listed, incomplete)
    }
}

extension GoFunctionTable {
    /// Go function table of a 64-bit little-endian Mach-O (thin, or the host slice of a universal file, else its first
    /// 64-bit slice): the `__gopclntab` section found through LC_SEGMENT_64 load commands, text start from `__text`.
    /// Returns nil when the file is not such a Mach-O or has no Go table.
    static func machORows(_ url: URL) throws -> (rows: [String], incomplete: Bool)? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        func read(_ offset: UInt64, _ count: Int) throws -> [UInt8]? {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: count), data.count == count else { return nil }
            return [UInt8](data)
        }
        func le(_ b: [UInt8], _ at: Int, _ width: Int) -> UInt64 {
            (0..<width).reduce(0) { $0 | UInt64(b[at + $1]) << UInt64(8 * $1) }
        }
        func be(_ b: [UInt8], _ at: Int) -> UInt64 { (0..<4).reduce(0) { $0 << 8 | UInt64(b[at + $1]) } }
        guard let magic = try read(0, 8) else { return nil }
        var base: UInt64 = 0
        if be(magic, 0) == 0xCAFE_BABE {
            // Universal header: big-endian fat_arch records (cputype, subtype, offset, size, align).
            let count = Int(be(magic, 4))
            guard count > 0, count <= 16, let arches = try read(8, count * 20) else { return nil }
            let host: UInt64 = {
                #if arch(arm64)
                return 0x0100_000C
                #else
                return 0x0100_0007
                #endif
            }()
            let slices = (0..<count).map { (type: be(arches, $0 * 20), offset: be(arches, $0 * 20 + 8)) }
            guard let slice = slices.first(where: { $0.type == host }) ?? slices.first(where: { $0.type & 0x0100_0000 != 0 })
            else { return nil }
            base = slice.offset
        }
        guard let header = try read(base, 32), le(header, 0, 4) == 0xFEED_FACF else { return nil }
        let commands = Int(le(header, 16, 4)), size = Int(le(header, 20, 4))
        guard commands <= 10_000, size <= 16 << 20, let loads = try read(base + 32, size) else { return nil }
        var table: (offset: UInt64, size: UInt64)?
        var text: UInt64?
        var at = 0
        for _ in 0..<commands {
            guard at + 8 <= loads.count else { break }
            let command = le(loads, at, 4), length = Int(le(loads, at + 4, 4))
            guard length >= 8, at + length <= loads.count else { break }
            if command == 0x19, length >= 72 {
                let sections = Int(le(loads, at + 64, 4))
                for index in 0..<sections {
                    let s = at + 72 + index * 80
                    guard s + 80 <= at + length else { break }
                    let name = String(decoding: loads[s..<s + 16].prefix { $0 != 0 }, as: UTF8.self)
                    if name == "__gopclntab" { table = (le(loads, s + 48, 4), le(loads, s + 40, 8)) }
                    if name == "__text", text == nil { text = le(loads, s + 32, 8) }
                }
            }
            at += length
        }
        guard let table, table.size > 0, let bytes = try read(base + table.offset, Int(min(table.size, 64 << 20))) else { return nil }
        return rows(Data(bytes), little: true, textFallback: text)
    }
}
