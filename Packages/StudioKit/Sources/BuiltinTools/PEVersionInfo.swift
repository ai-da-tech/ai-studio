import Foundation

/// PE version resources (VS_VERSIONINFO) and base relocation tables, decoded from bytes `PELayout` already read.
enum PEVersionInfo {
    private static func u(_ b: [UInt8], _ at: Int, _ width: Int) -> Int? {
        guard at >= 0, at <= b.count - width else { return nil }
        return (0..<width).reduce(0) { $0 | Int(b[at + $1]) << (8 * $1) }
    }

    /// Reads a UTF-16 key ending in zero; returns it and the 4-aligned offset after it.
    private static func key(_ b: [UInt8], _ at: Int, _ end: Int) -> (String, Int)? {
        var units = [UInt16](), p = at
        while p + 1 < end, let unit = u(b, p, 2) {
            p += 2
            if unit == 0 { return (String(decoding: units, as: UTF16.self), (p + 3) & ~3) }
            units.append(UInt16(unit))
        }
        return nil
    }

    static func rows(_ data: Data) -> (rows: [String], incomplete: Bool) {
        let b = [UInt8](data)
        guard let length = u(b, 0, 2), length <= b.count, let valueLength = u(b, 2, 2),
              let (name, value) = key(b, 6, length), name == "VS_VERSION_INFO" else { return (["versionInfo = unrecognized"], true) }
        var rows = [String](), incomplete = false
        func version(_ high: Int, _ low: Int) -> String { "\(high >> 16).\(high & 0xffff).\(low >> 16).\(low & 0xffff)" }
        if valueLength >= 52, u(b, value, 4) == 0xFEEF04BD, let fm = u(b, value + 8, 4), let fl = u(b, value + 12, 4),
           let pm = u(b, value + 16, 4), let pl = u(b, value + 20, 4) {
            rows += ["fileVersion = \(version(fm, fl))", "productVersion = \(version(pm, pl))"]
            if let flags = u(b, value + 24, 4), let mask = u(b, value + 28, 4), flags & mask != 0 {
                let names = [(1, "debug"), (2, "prerelease"), (4, "patched"), (8, "privateBuild"), (0x20, "specialBuild")]
                rows.append("flags = " + names.filter { flags & mask & $0.0 != 0 }.map(\.1).joined(separator: ","))
            }
        } else if valueLength > 0 { rows.append("fixedInfo = unrecognized"); incomplete = true }
        // Children: StringFileInfo → string tables (language+codepage) → key/value strings; VarFileInfo → translations.
        var p = (value + valueLength + 3) & ~3, strings = 0
        while p + 6 <= length, let size = u(b, p, 2), size >= 6, p + size <= length {
            if let (child, body) = key(b, p + 6, p + size) {
                if child == "StringFileInfo" {
                    var t = body
                    while t + 6 <= p + size, let tableSize = u(b, t, 2), tableSize >= 6, t + tableSize <= p + size {
                        if let (language, first) = key(b, t + 6, t + tableSize) {
                            rows.append("stringTable = \(language)")
                            var s = first
                            while s + 6 <= t + tableSize, let stringSize = u(b, s, 2), stringSize >= 6, s + stringSize <= t + tableSize {
                                if strings < 64, let (label, at) = key(b, s + 6, s + stringSize) {
                                    let text = key(b, at, s + stringSize)?.0 ?? ""
                                    rows.append("\(label) = \(String(text.prefix(256)).debugDescription)")
                                    strings += 1
                                } else if strings >= 64 { incomplete = true }
                                s = (s + stringSize + 3) & ~3
                            }
                        }
                        t = (t + tableSize + 3) & ~3
                    }
                } else if child == "VarFileInfo" {
                    var v = body
                    while v + 6 <= p + size, let varSize = u(b, v, 2), varSize >= 6, v + varSize <= p + size {
                        if let (label, at) = key(b, v + 6, v + varSize), label == "Translation", let count = u(b, v + 2, 2) {
                            let pairs = stride(from: at, to: min(at + count, v + varSize) - 3, by: 4).compactMap { q -> String? in
                                guard let language = u(b, q, 2), let page = u(b, q + 2, 2) else { return nil }
                                return String(format: "%04x%04x", language, page)
                            }
                            rows.append("translations = \(pairs.joined(separator: ","))")
                        }
                        v = (v + varSize + 3) & ~3
                    }
                }
            }
            p = (p + size + 3) & ~3
        }
        return (rows, incomplete)
    }

    static func relocations(_ data: Data) -> (rows: [String], incomplete: Bool) {
        let b = [UInt8](data)
        let names = [0: "absolute", 1: "high", 2: "low", 3: "highLow", 4: "highAdj", 5: "machine5", 7: "machine7", 9: "machine9", 10: "dir64"]
        var p = 0, blocks = 0, counts = [Int: Int](), incomplete = false
        var lowest: Int?, highest: Int?
        while p + 8 <= b.count, let page = u(b, p, 4), let size = u(b, p + 4, 4) {
            if page == 0 && size == 0 { break }
            guard size >= 8, size % 2 == 0, p + size <= b.count else { incomplete = true; break }
            blocks += 1
            lowest = min(lowest ?? page, page); highest = max(highest ?? page, page)
            for q in stride(from: p + 8, to: p + size, by: 2) { counts[u(b, q, 2)! >> 12, default: 0] += 1 }
            p += size
        }
        let hex = { (v: Int) in "0x" + String(v, radix: 16) }
        var rows = ["blocks = \(blocks)", "entries = \(counts.values.reduce(0, +))"]
        if let lowest, let highest { rows.append("pages = \(hex(lowest))...\(hex(highest))") }
        rows += counts.sorted { $0.key < $1.key }.map { "\(names[$0.key] ?? "type\($0.key)") = \($0.value)" }
        if incomplete { rows.append("table = malformed at=\(hex(p))") }
        return (rows, incomplete)
    }
}
