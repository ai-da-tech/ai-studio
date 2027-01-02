import Foundation

/// Recorded linker coordinates only. Do not follow source paths or infer virtual addresses.
enum DelphiMap {
    private enum Section { case none, names, values, lines, segments, summary }
    private struct Symbol: Hashable {
        let address: String
        let name: String
    }
    private struct Observations {
        var names = 0
        var values = 0
        var firstName: Int?
        var firstValue: Int?
    }

    private static func coordinate(_ token: Substring) -> String? {
        let pair = token.split(separator: ":", omittingEmptySubsequences: false)
        guard pair.count == 2, pair[0].count == 4, (1...16).contains(pair[1].count),
              pair.allSatisfy({ $0.allSatisfy(\.isHexDigit) }) else { return nil }
        return token.uppercased()
    }

    static func inspect(_ file: FileHandle) throws -> ArtifactInspection {
        let size = try file.seekToEnd()
        guard size > 0, size <= 16 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: Int(size)), data.count == size,
              let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        var section = Section.none
        var tables = [String]()
        var symbols = [Symbol]()
        var observations = [Symbol: Observations]()
        var lines = [String]()
        var segments = [String]()
        var entries = [String]()
        var malformed = 0
        var partial = false
        var header = 0
        var row = 0
        var start = text.startIndex
        while start < text.endIndex {
            if row % 256 == 0 { try Task.checkCancellation() }
            if row >= 200000 || symbols.count + lines.count + segments.count + tables.count + entries.count >= 10000 {
                partial = true
                break
            }
            row += 1
            let end = text[start...].firstIndex(where: \.isNewline) ?? text.endIndex
            let line = text[start..<end]
            start = end == text.endIndex ? end : text.index(after: end)
            guard line.utf8.count <= 8192 else { malformed += 1; continue }
            let words = line.split(whereSeparator: \.isWhitespace)
            guard let first = words.first else { continue }
            let title = words.prefix(5).joined(separator: " ").lowercased()
            if title.hasPrefix("program entry point at ") {
                if let address = coordinate(words[4]) { entries.append("line=\(row) address=\(address)") }
                else { malformed += 1 }
                section = .none
                continue
            }
            if title == "address publics by name" { section = .names }
            else if title == "address publics by value" { section = .values }
            else if title.hasPrefix("line numbers for ") { section = .lines }
            else if title.hasPrefix("detailed map of segments") { section = .segments }
            else if title == "start length name class" { section = .summary }
            else {
                switch section {
                case .none: continue
                case .lines:
                    for index in stride(from: 0, to: words.count, by: 2) {
                        guard index + 1 < words.count, let number = UInt64(words[index]),
                              let address = coordinate(words[index + 1]) else { malformed += 1; continue }
                        guard lines.count < 10000 else { partial = true; break }
                        lines.append("header=\(header) line=\(row) sourceLine=\(number) address=\(address)")
                    }
                case .names, .values:
                    guard words.count >= 2, let address = coordinate(first) else { malformed += 1; continue }
                    let key = Symbol(address: address, name: words.dropFirst().joined(separator: " "))
                    var value = observations[key] ?? Observations()
                    if observations[key] == nil { symbols.append(key) }
                    if section == .names {
                        value.names += 1
                        if value.firstName == nil { value.firstName = row }
                    } else {
                        value.values += 1
                        if value.firstValue == nil { value.firstValue = row }
                    }
                    observations[key] = value
                case .segments, .summary:
                    guard words.count >= 3, let address = coordinate(first) else { malformed += 1; continue }
                    let length = words[1].last?.uppercased() == "H" ? words[1].dropLast() : words[1]
                    guard let bytes = UInt64(length, radix: 16) else { malformed += 1; continue }
                    let info = words.dropFirst(2).joined(separator: " ")
                    segments.append("header=\(header) line=\(row) address=\(address) bytes=\(bytes) \(info.debugDescription)")
                }
                continue
            }
            header = row
            tables.append("line=\(row) \(line.debugDescription)")
        }
        guard !tables.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let publics = symbols.compactMap { key -> String? in
            guard let value = observations[key] else { return nil }
            var result = "\(key.address) \(key.name.debugDescription) names=\(value.names) values=\(value.values)"
            if let line = value.firstName { result += " firstNameLine=\(line)" }
            if let line = value.firstValue { result += " firstValueLine=\(line)" }
            return result
        }
        return ArtifactInspection(format: "Delphi MAP", groups: [
            .init(key: "header", rows: ["symbols = \(publics.count)", "malformed = \(malformed)", "scope = recorded coordinates"]),
            .init(key: "tables", rows: tables), .init(key: "publics", rows: publics),
            .init(key: "lines", rows: lines), .init(key: "segments", rows: segments),
            .init(key: "entryPoints", rows: entries)
        ], incomplete: partial || malformed > 0)
    }
}
