import Foundation

/// DWARF 2–5 compile unit headers and the attributes of each unit's first entry.
/// Only uncompressed section bytes are read; no relocations are applied and no other files are opened.
enum DWARFUnits {
    static let maximumUnits = 1000

    struct Sections {
        var info: Data
        var abbrev: Data?
        var str: Data?
        var lineStr: Data?
        /// `.debug_str_offsets`, for DWARF 5 `strx` forms.
        var strOffsets: Data?
        var little = true
        /// Relocatable objects keep string offsets in relocations, so string forms stay unresolved.
        var relocatable = false
        /// `info` was cut short of the section size.
        var truncated = false
    }

    private struct Cursor {
        let data: Data
        let little: Bool
        var at: Int
        var failed = false

        mutating func u(_ width: Int) -> UInt64 {
            guard width >= 0, at >= 0, at <= data.count - width else { failed = true; return 0 }
            var value: UInt64 = 0
            for index in 0..<width {
                value = value << 8 | UInt64(data[data.startIndex + at + (little ? width - 1 - index : index)])
            }
            at += width
            return value
        }

        mutating func uleb() -> UInt64 {
            var value: UInt64 = 0, shift: UInt64 = 0
            while true {
                guard at < data.count else { failed = true; return 0 }
                let byte = data[data.startIndex + at]
                at += 1
                if shift < 64 { value |= UInt64(byte & 0x7f) << shift }
                if byte & 0x80 == 0 { return value }
                shift += 7
                guard shift < 640 else { failed = true; return 0 }
            }
        }

        mutating func skip(_ count: UInt64) {
            guard count <= UInt64(data.count), at <= data.count - Int(count) else { failed = true; at = data.count; return }
            at += Int(count)
        }

        mutating func cString() -> String? {
            guard at < data.count else { failed = true; return nil }
            let start = data.startIndex + at
            guard let end = data[start...].firstIndex(of: 0) else { failed = true; return nil }
            at = end - data.startIndex + 1
            return end - start <= 4096 ? String(decoding: data[start..<end], as: UTF8.self) : nil
        }
    }

    private struct Abbreviation { let tag: UInt64; let attributes: [(name: UInt64, form: UInt64)] }

    /// Reads the abbreviation with `code` from the table at `offset`, scanning at most 10,000 entries.
    private static func abbreviation(_ table: Data, offset: UInt64, code: UInt64, little: Bool) -> Abbreviation? {
        guard offset < UInt64(table.count) else { return nil }
        var cursor = Cursor(data: table, little: little, at: Int(offset))
        for _ in 0..<10_000 {
            let current = cursor.uleb()
            guard !cursor.failed, current != 0 else { return nil }
            let tag = cursor.uleb()
            cursor.skip(1)
            var attributes = [(name: UInt64, form: UInt64)]()
            while !cursor.failed {
                let name = cursor.uleb(), form = cursor.uleb()
                if name == 0 && form == 0 { break }
                if form == 0x21 { _ = cursor.uleb() }
                attributes.append((name, form))
                guard attributes.count <= 1000 else { return nil }
            }
            guard !cursor.failed else { return nil }
            if current == code { return Abbreviation(tag: tag, attributes: attributes) }
        }
        return nil
    }

    private static let languages: [UInt64: String] = [
        0x01: "C89", 0x02: "C", 0x04: "C++", 0x0c: "C99", 0x10: "Objective-C", 0x11: "Objective-C++",
        0x16: "Go", 0x1a: "C++11", 0x1c: "Rust", 0x1d: "C11", 0x1e: "Swift", 0x21: "C++14"
    ]
    private static let unitTypes: [UInt64: String] = [1: "compile", 2: "type", 3: "partial", 4: "skeleton", 5: "splitCompile", 6: "splitType"]
    private static let tags: [UInt64: String] = [0x11: "compile", 0x3c: "partial", 0x41: "type", 0x4a: "skeleton"]

    /// One row per unit plus a count; `incomplete` is set when units could not be walked to the end.
    static func summarize(_ sections: Sections) -> (rows: [String], incomplete: Bool) {
        var rows = [String]()
        var incomplete = sections.truncated
        var offset = 0
        let info = sections.info
        while offset < info.count {
            guard rows.count < maximumUnits else { incomplete = true; break }
            var cursor = Cursor(data: info, little: sections.little, at: offset)
            var length = cursor.u(4)
            var offsetSize = 4
            if length == 0xffff_ffff { length = cursor.u(8); offsetSize = 8 }
            else if length >= 0xffff_fff0 { incomplete = true; break }
            let body = cursor.at
            guard !cursor.failed, length <= UInt64(info.count - body) else { incomplete = true; break }
            let end = body + Int(length)
            let version = cursor.u(2)
            var unitType: UInt64 = 1, addressSize: UInt64 = 0, abbrevOffset: UInt64 = 0
            switch version {
            case 2...4:
                abbrevOffset = cursor.u(offsetSize)
                addressSize = cursor.u(1)
            case 5:
                unitType = cursor.u(1)
                addressSize = cursor.u(1)
                abbrevOffset = cursor.u(offsetSize)
                if [2, 4, 5, 6].contains(unitType) { cursor.skip(8) }
                if [2, 6].contains(unitType) { cursor.skip(UInt64(offsetSize)) }
            default:
                rows.append("[0x\(String(offset, radix: 16))] version=\(version) unsupported")
                offset = end
                continue
            }
            var row = "[0x\(String(offset, radix: 16))] v\(version) \(unitTypes[unitType] ?? "unitType(\(unitType))") addressSize=\(addressSize) length=\(length)"
            if offsetSize == 8 { row += " dwarf64" }
            if cursor.failed || cursor.at > end { rows.append(row + " headerTruncated"); incomplete = true; offset = end; continue }
            let code = cursor.uleb()
            guard let table = sections.abbrev, !cursor.failed, code != 0,
                  let entry = abbreviation(table, offset: abbrevOffset, code: code, little: sections.little) else {
                rows.append(row + " firstEntry=unreadable")
                incomplete = true
                offset = end
                continue
            }
            if let tag = tags[entry.tag] { row += " tag=\(tag)" } else { row += " tag=0x\(String(entry.tag, radix: 16))" }
            var unit = Cursor(data: info.prefix(end), little: sections.little, at: cursor.at)
            var fields = [(String, String)]()
            var stringsBase: UInt64?
            attributes: for attribute in entry.attributes {
                var form = attribute.form
                if form == 0x16 { form = unit.uleb() }
                var number: UInt64?
                var text: String?
                func string(_ table: Data?, _ label: String) {
                    let value = unit.u(offsetSize)
                    if sections.relocatable { text = "\(label)(unrelocated)"; return }
                    guard let table, value < UInt64(table.count) else { text = "\(label)(0x\(String(value, radix: 16)))"; return }
                    var reader = Cursor(data: table, little: sections.little, at: Int(value))
                    text = reader.cString().map(\.debugDescription) ?? "\(label)(0x\(String(value, radix: 16)))"
                }
                switch form {
                case 0x01: unit.skip(addressSize)
                case 0x03: unit.skip(unit.u(2))
                case 0x04: unit.skip(unit.u(4))
                case 0x05: number = unit.u(2)
                case 0x06: number = unit.u(4)
                case 0x07: number = unit.u(8)
                case 0x08: text = unit.cString().map(\.debugDescription)
                case 0x09, 0x18: unit.skip(unit.uleb())
                case 0x0a: unit.skip(unit.u(1))
                case 0x0b: number = unit.u(1)
                case 0x0c: unit.skip(1)
                case 0x0d: _ = unit.uleb()
                case 0x0e: string(sections.str, "strp")
                case 0x0f: number = unit.uleb()
                case 0x10: unit.skip(version == 2 ? addressSize : UInt64(offsetSize))
                case 0x11, 0x25, 0x29: let value = unit.u(1); if form == 0x25 { text = "strx(\(value))" }
                case 0x12, 0x26, 0x2a: let value = unit.u(2); if form == 0x26 { text = "strx(\(value))" }
                case 0x27, 0x2b: let value = unit.u(3); if form == 0x27 { text = "strx(\(value))" }
                case 0x13, 0x1c, 0x28, 0x2c: let value = unit.u(4); if form == 0x28 { text = "strx(\(value))" }
                case 0x14, 0x20, 0x24: unit.skip(8)
                case 0x15, 0x1b, 0x22, 0x23, 0x1f01: _ = unit.uleb()
                case 0x1a, 0x1f02: text = "strx(\(unit.uleb()))"
                case 0x17, 0x1d, 0x1f20, 0x1f21:
                    let value = unit.u(offsetSize)
                    if attribute.name == 0x72 { stringsBase = value }
                case 0x19, 0x21: break
                case 0x1e: unit.skip(16)
                case 0x1f: string(sections.lineStr, "lineStrp")
                default:
                    row += " unknownForm=0x\(String(form, radix: 16))"
                    incomplete = true
                    break attributes
                }
                guard !unit.failed else { row += " entryTruncated"; incomplete = true; break }
                switch attribute.name {
                case 0x03: if let text { fields.append(("name", text)) }
                case 0x1b: if let text { fields.append(("compDir", text)) }
                case 0x25: if let text { fields.append(("producer", text)) }
                case 0x76, 0x2130: if let text { fields.append(("dwoName", text)) }
                case 0x13: if let number { fields.append(("language", languages[number] ?? "language(0x\(String(number, radix: 16)))")) }
                default: break
                }
            }
            // DW_AT_str_offsets_base may follow the strx attributes that need it.
            func resolved(_ text: String) -> String {
                guard text.hasPrefix("strx("), text.hasSuffix(")"), !sections.relocatable,
                      let index = UInt64(text.dropFirst(5).dropLast()), let table = sections.strOffsets,
                      let strings = sections.str else { return text }
                let base = stringsBase ?? UInt64(offsetSize == 8 ? 16 : 8)
                let (slot, overflow) = index.multipliedReportingOverflow(by: UInt64(offsetSize))
                guard !overflow, base <= UInt64(table.count), slot < UInt64(table.count) - base else { return text }
                var entry = Cursor(data: table, little: sections.little, at: Int(base + slot))
                let offset = entry.u(offsetSize)
                guard !entry.failed, offset < UInt64(strings.count) else { return text }
                var reader = Cursor(data: strings, little: sections.little, at: Int(offset))
                return reader.cString().map(\.debugDescription) ?? text
            }
            for (label, value) in fields { row += " \(label)=\(resolved(value))" }
            rows.append(row)
            offset = end
        }
        return (["units = \(rows.count)" + (incomplete ? " partial" : "")] + rows, incomplete)
    }
}
