import Foundation

/// Toolchain evidence in ELF files: Go build info, `.comment` producer strings and Rust markers.
/// Everything is read from bytes already loaded by `ELFLayout`; nothing is executed.
enum ELFToolchains {
    /// Go 1.18+ inline build info: version, main module, dependencies and build settings.
    /// The older pointer format only reports that it is present.
    static func goBuildInfo(_ data: Data) -> [String]? {
        let magic = [0xff] + Array(" Go buildinf:".utf8)
        guard data.count >= 32, data.prefix(14).elementsEqual(magic) else { return nil }
        let bytes = [UInt8](data)
        guard bytes[15] & 2 != 0 else { return ["format = pointer", "version = notRead"] }
        var at = 32
        func varintBytes() -> ArraySlice<UInt8>? {
            var length: UInt64 = 0, shift: UInt64 = 0
            while at < bytes.count, shift < 64 {
                let byte = bytes[at]; at += 1
                length |= UInt64(byte & 0x7f) << shift
                if byte & 0x80 == 0 {
                    guard length <= UInt64(bytes.count - at) else { return nil }
                    defer { at += Int(length) }
                    return bytes[at..<at + Int(length)]
                }
                shift += 7
            }
            return nil
        }
        guard let version = varintBytes().map({ String(decoding: $0, as: UTF8.self) }) else { return ["format = inline", "version = unreadable"] }
        var rows = ["format = inline", "version = \(version.debugDescription)"]
        guard var raw = varintBytes() else { return rows + ["modules = unreadable"] }
        // Module info is wrapped in 16-byte binary sentinels unless it already starts with the path line.
        if !raw.starts(with: Array("path\t".utf8)), raw.count >= 33 { raw = raw.dropFirst(16).dropLast(16) }
        let info = String(decoding: raw, as: UTF8.self)
        var dependencies = 0
        for line in info.split(separator: "\n").prefix(2000) {
            let fields = line.split(separator: "\t").map(String.init)
            guard let kind = fields.first else { continue }
            switch kind {
            case "path" where fields.count > 1: rows.append("path = \(fields[1].debugDescription)")
            case "mod" where fields.count > 2: rows.append("main = \(fields[1]) \(fields[2])")
            case "dep" where fields.count > 2:
                dependencies += 1
                if dependencies <= 100 { rows.append("dep \(fields[1]) \(fields[2])") }
            case "=>" where fields.count > 2: rows.append("  replacedBy \(fields[1]) \(fields[2])")
            case "build" where fields.count > 1:
                // Flags and environment-derived settings can hold paths or secrets; keep only their keys.
                let setting = fields[1], key = setting.prefix { $0 != "=" }
                let shown = ["-buildmode", "-compiler", "CGO_ENABLED", "GOARCH", "GOOS", "GOAMD64", "GOARM64", "vcs", "vcs.revision", "vcs.time", "vcs.modified"]
                rows.append(shown.contains(String(key)) ? "build \(setting)" : "build \(key) set")
            default: break
            }
        }
        rows.append("dependencies = \(dependencies)" + (dependencies > 100 ? " shown=100" : ""))
        return rows
    }

    /// Producer strings from `.comment`, one per NUL-terminated entry, deduplicated.
    static func comments(_ data: Data) -> [String] {
        var seen = Set<String>(), rows = [String]()
        for entry in data.split(separator: 0) where rows.count < 64 {
            let text = String(decoding: entry.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if !text.isEmpty, seen.insert(text).inserted { rows.append("comment = \(text.debugDescription)") }
        }
        return rows
    }

    /// Rust evidence: v0 (`_R`) and legacy (`_ZN…17h<16 hex>E`) mangled names and `/rustc/<commit>/` paths.
    static func rustMarkers(symbols: Set<String>, strings: Data?) -> [String] {
        let v0 = symbols.filter { $0.hasPrefix("_R") && $0.count > 3 }.count
        let legacy = symbols.filter { name in
            guard name.hasPrefix("_ZN"), name.hasSuffix("E"), name.count > 22 else { return false }
            let tail = name.dropLast().suffix(19)
            return tail.hasPrefix("17h") && tail.dropFirst(3).allSatisfy(\.isHexDigit)
        }.count
        var commits = Set<String>()
        if let strings {
            let marker = Array("/rustc/".utf8)
            let bytes = [UInt8](strings)
            var index = 0
            while index + marker.count + 40 <= bytes.count, commits.count < 8 {
                if bytes[index] == marker[0], bytes[index..<index + marker.count].elementsEqual(marker) {
                    let hash = bytes[index + marker.count..<index + marker.count + 40]
                    if hash.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
                        commits.insert(String(decoding: hash, as: UTF8.self))
                    }
                    index += marker.count
                } else { index += 1 }
            }
        }
        let registry = strings.map(registryCrates) ?? []
        guard v0 + legacy > 0 || !commits.isEmpty else { return [] }
        var rows = ["rustSymbols v0=\(v0) legacy=\(legacy)"] + commits.sorted().map { "rustcCommit = \($0)" }
        let roots = symbolCrates(symbols)
        rows += roots.prefix(100).map { "rustSymbolCrate \($0.name) = \($0.count)" }
        if roots.count > 100 { rows.append("rustSymbolCrates truncated total=\(roots.count)") }
        rows += registry.prefix(200).map { "rustCrate \($0.name) = \($0.version)" }
        if registry.count > 200 { rows.append("rustCrates truncated total=\(registry.count)") }
        return rows
    }

    /// Root crate of each legacy (`_ZN<len><name>`) and v0 (`C[s<hash>_]<len><name>`) mangled name,
    /// counted and sorted by count, then name. Impl-block roots (`_$LT$`) are skipped.
    static func symbolCrates(_ symbols: Set<String>) -> [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for symbol in symbols {
            let bytes = Array(symbol.utf8)
            var root: String?
            if symbol.hasPrefix("_ZN") {
                root = identifier(bytes, at: 3)
            } else if symbol.hasPrefix("_R"), let c = bytes.firstIndex(of: UInt8(ascii: "C")) {
                var index = c + 1
                if index < bytes.count, bytes[index] == UInt8(ascii: "s") {
                    guard let end = bytes[index...].firstIndex(of: UInt8(ascii: "_")) else { continue }
                    index = end + 1
                }
                root = identifier(bytes, at: index)
            }
            guard let root, !root.hasPrefix("_$"), !root.hasPrefix("$") else { continue }
            counts[root, default: 0] += 1
        }
        return counts.map { (name: $0.key, count: $0.value) }.sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
    }

    /// `<decimal length><identifier>` at `index`, when the identifier is plain ASCII.
    private static func identifier(_ bytes: [UInt8], at index: Int) -> String? {
        var index = index, length = 0
        while index < bytes.count, (48...57).contains(bytes[index]), length < 1000 {
            length = length * 10 + Int(bytes[index] - 48); index += 1
        }
        guard length > 0, index + length <= bytes.count else { return nil }
        let name = bytes[index..<index + length]
        guard name.allSatisfy({ $0 == 95 || $0 == 36 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        return String(decoding: name, as: UTF8.self)
    }

    /// Crates named by Cargo registry source paths (`…/registry/src/<index>/<name>-<version>/…`),
    /// deduplicated and sorted by name then version.
    static func registryCrates(_ strings: Data) -> [(name: String, version: String)] {
        let marker = Array("/registry/src/".utf8)
        let bytes = [UInt8](strings)
        var found = Set<String>()
        var index = 0
        while index + marker.count < bytes.count, found.count < 2_000 {
            guard bytes[index] == marker[0], bytes[index..<min(bytes.count, index + marker.count)].elementsEqual(marker) else { index += 1; continue }
            index += marker.count
            var start = index
            while start < bytes.count, bytes[start] != 47, bytes[start] > 32, start - index < 128 { start += 1 }
            guard start < bytes.count, bytes[start] == 47 else { continue }
            start += 1
            var end = start
            while end < bytes.count, bytes[end] != 47, bytes[end] > 32, bytes[end] < 127, end - start < 128 { end += 1 }
            guard end < bytes.count, bytes[end] == 47 else { continue }
            found.insert(String(decoding: bytes[start..<end], as: UTF8.self))
            index = end
        }
        return found.compactMap { component -> (name: String, version: String)? in
            var split: String.Index?
            var cursor = component.startIndex
            while let dash = component[cursor...].firstIndex(of: "-") {
                let next = component.index(after: dash)
                if next < component.endIndex, component[next].isNumber { split = dash; break }
                cursor = next
            }
            guard let split, split > component.startIndex else { return nil }
            return (String(component[..<split]), String(component[component.index(after: split)...]))
        }.sorted { $0.name != $1.name ? $0.name < $1.name : $0.version < $1.version }
    }
}
