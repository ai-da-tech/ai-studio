import Foundation

/// A bounded VCD inventory. Count assignments without retaining sample values.
enum LogicInventory {
    static func inspect(_ file: FileHandle) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let size = try file.seekToEnd()
        guard size > 0, size <= 8 * 1024 * 1024 else { throw invalid }
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: Int(size)), data.count == size,
              let text = String(data: data, encoding: .utf8) else { throw invalid }
        var tokens = text.split(maxSplits: 500000, whereSeparator: \.isWhitespace).makeIterator()
        var remaining = 500000
        func next() throws -> Substring {
            guard remaining > 0, let token = tokens.next(), token.utf8.count <= 65536 else { throw invalid }
            remaining -= 1
            return token
        }
        var scopes = [String]()
        var signals = [(id: String, name: String, width: Int)]()
        var widths = [String: Int]()
        var assignments = [String: Int]()
        var definitions = true
        var scale = "unspecified"
        var time: UInt64 = 0
        var first: UInt64?
        var markers = 0
        var dumping = false
        while remaining > 0, let token = tokens.next() {
            remaining -= 1
            if remaining % 512 == 0 { try Task.checkCancellation() }
            guard token.utf8.count <= 65536 else { throw invalid }
            switch token {
            case "$date", "$version", "$comment":
                while try next() != "$end" {}
            case "$timescale" where definitions:
                var unit = String(try next())
                let second = try next()
                if second != "$end" {
                    unit += second
                    guard try next() == "$end" else { throw invalid }
                }
                let magnitude = unit.prefix(while: \.isNumber)
                guard ["1", "10", "100"].contains(String(magnitude)),
                      ["s", "ms", "us", "ns", "ps", "fs"].contains(String(unit.dropFirst(magnitude.count))) else { throw invalid }
                scale = unit
            case "$scope" where definitions:
                _ = try next()
                let name = try next()
                guard scopes.count < 32, name.utf8.count <= 128, try next() == "$end" else { throw invalid }
                scopes.append(String(name))
            case "$upscope" where definitions:
                guard scopes.popLast() != nil, try next() == "$end" else { throw invalid }
            case "$var" where definitions:
                _ = try next()
                guard let width = Int(try next()), (1...65536).contains(width) else { throw invalid }
                let id = String(try next()), reference = String(try next())
                let name = (scopes + [reference]).joined(separator: ".")
                guard signals.count < 5000, name.utf8.count <= 512, id.utf8.count <= 128,
                      widths[id] == nil || widths[id] == width else { throw invalid }
                let range = try next()
                if range != "$end" {
                    guard range.hasPrefix("["), range.hasSuffix("]"), range.utf8.count <= 64,
                          try next() == "$end" else { throw invalid }
                }
                widths[id] = width
                signals.append((id, name + (range == "$end" ? "" : String(range)), width))
            case "$enddefinitions" where definitions:
                guard scopes.isEmpty, try next() == "$end" else { throw invalid }
                definitions = false
            case "$dumpvars", "$dumpall", "$dumpon", "$dumpoff":
                guard !definitions, !dumping else { throw invalid }
                dumping = true
            case "$end" where dumping:
                dumping = false
            default:
                guard !definitions, let kind = token.first else { throw invalid }
                let value = token.dropFirst()
                if kind == "#" {
                    guard !dumping, let stamp = UInt64(value), stamp >= time else { throw invalid }
                    if first == nil { first = stamp }
                    time = stamp
                    markers += 1
                    continue
                }
                let id: String
                if "01xXzZ".contains(kind) {
                    id = String(value)
                    guard widths[id] == 1 else { throw invalid }
                } else if kind == "b" || kind == "B" {
                    id = String(try next())
                    guard let width = widths[id], !value.isEmpty, value.utf8.count <= width,
                          value.allSatisfy({ "01xXzZ".contains($0) }) else { throw invalid }
                } else { throw invalid }
                assignments[id, default: 0] += 1
            }
        }
        guard !definitions, !dumping, !signals.isEmpty else { throw invalid }
        let facts = ["timescale = \(scale)", "signals = \(signals.count)", "identifiers = \(widths.count)",
                     "timeMarkers = \(markers)", "firstTick = \(first ?? 0)", "lastTick = \(time)",
                     "assignments = \(assignments.values.reduce(0, +))"]
        let rows = signals.map { "\($0.name.debugDescription) width=\($0.width) assignments=\(assignments[$0.id, default: 0])" }
        return ArtifactInspection(format: "VCD", groups: [
            .init(key: "header", rows: facts), .init(key: "signals", rows: rows)
        ], incomplete: remaining == 0 && tokens.next() != nil)
    }
}
