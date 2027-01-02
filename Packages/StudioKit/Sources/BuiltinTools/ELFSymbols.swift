import Foundation

/// Evidence read from defined ELF symbol names only: Itanium C++ class records and UniFFI scaffolding.
enum ELFSymbols {
    static let maxRows = 2000

    /// Classes with a defined vtable (`_ZTV`), typeinfo (`_ZTI`) or typeinfo name (`_ZTS`).
    static func cppClasses(_ symbols: Set<String>) -> [String] {
        var records = [String: Set<String>]()
        for symbol in symbols {
            for (prefix, kind) in [("_ZTV", "vtable"), ("_ZTI", "typeinfo"), ("_ZTS", "typeinfoName")] where symbol.hasPrefix(prefix) {
                let name = demangleType(Substring(symbol.dropFirst(4))) ?? "mangled " + symbol.dropFirst(4)
                records[name, default: []].insert(kind)
            }
        }
        guard !records.isEmpty else { return [] }
        let names = records.keys.sorted()
        let rows = names.prefix(maxRows).map { name in
            name + " " + ["vtable", "typeinfo", "typeinfoName"].filter { records[name]!.contains($0) }.joined(separator: " ")
        }
        return ["classes = \(names.count)" + (names.count > maxRows ? " shown=\(maxRows)" : ""),
                "scope = defined vtable and typeinfo symbols; no hierarchy or layout"] + rows
    }

    /// Demangle a plain or nested Itanium type name; templates and other forms return nil.
    static func demangleType(_ text: Substring) -> String? {
        var rest = text
        var parts = [String]()
        func source() -> Bool {
            let digits = rest.prefix(while: \.isASCII).prefix(while: \.isNumber)
            guard let length = Int(digits), length > 0, length <= 1024 else { return false }
            rest = rest.dropFirst(digits.count)
            guard rest.count >= length else { return false }
            parts.append(String(rest.prefix(length)))
            rest = rest.dropFirst(length)
            return true
        }
        if rest.hasPrefix("St") { parts.append("std"); rest = rest.dropFirst(2); guard source() else { return nil } }
        else if rest.hasPrefix("N") {
            rest = rest.dropFirst()
            if rest.hasPrefix("St") { parts.append("std"); rest = rest.dropFirst(2) }
            while !rest.hasPrefix("E") { guard source() else { return nil } }
            rest = rest.dropFirst()
        } else if !source() { return nil }
        return rest.isEmpty && !parts.isEmpty ? parts.joined(separator: "::") : nil
    }

    /// UniFFI scaffolding exports: `uniffi_<crate>_fn_…`, `uniffi_<crate>_checksum_…`, `ffi_<crate>_…`.
    static func uniffi(_ symbols: Set<String>) -> [String] {
        var crates = Set<String>(), functions = [String](), checksums = 0, contract = false, buffers = 0
        var counts = [String: Int]()
        for symbol in symbols {
            if symbol.hasPrefix("uniffi_"), let split = symbol.range(of: "_fn_") {
                let crate = symbol[symbol.index(symbol.startIndex, offsetBy: 7)..<split.lowerBound]
                let tail = symbol[split.upperBound...]
                guard !crate.isEmpty else { continue }
                crates.insert(String(crate))
                let kinds = ["func_", "method_", "constructor_", "free_", "clone_", "init_callback_"]
                let kind = kinds.first { tail.hasPrefix($0) } ?? ""
                counts[kind.isEmpty ? "other" : String(kind.dropLast()), default: 0] += 1
                functions.append("\(crate) \(kind.isEmpty ? "other" : String(kind.dropLast())) \(tail.dropFirst(kind.count))")
            } else if symbol.hasPrefix("uniffi_"), symbol.contains("_checksum_") {
                checksums += 1
            } else if symbol.hasPrefix("ffi_"), symbol.hasSuffix("_uniffi_contract_version") {
                contract = true
                let crate = symbol.dropFirst(4).dropLast("_uniffi_contract_version".count)
                if !crate.isEmpty { crates.insert(String(crate)) }
            } else if symbol.hasPrefix("ffi_"), symbol.contains("_rustbuffer_") {
                buffers += 1
            }
        }
        guard !functions.isEmpty || contract else { return [] }
        functions.sort()
        var rows = ["crates = \(crates.sorted().joined(separator: ", "))", "contractVersionSymbol = \(contract)",
                    "checksumSymbols = \(checksums)", "rustBufferSymbols = \(buffers)",
                    "scope = exported symbol names; types and signatures come from the UniFFI bindings, not read here"]
        rows += counts.keys.sorted().map { "\($0) = \(counts[$0]!)" }
        if functions.count > maxRows { rows.append("shown = \(maxRows) of \(functions.count)") }
        return rows + functions.prefix(maxRows)
    }
}
