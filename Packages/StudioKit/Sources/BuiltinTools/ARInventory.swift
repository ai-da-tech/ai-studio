import Foundation

/// Preserve physical positions, including repeated names and BSD inline name padding.
enum ARInventory {
    static func read(_ file: FileHandle, debian: Bool) throws -> (rows: [String], package: [String]?, control: Data?) {
        let invalid = CocoaError(.fileReadCorruptFile)
        let end = try file.seekToEnd()
        var offset: UInt64 = 8
        var rows = [String](), names = [String]()
        let suffixes = ["", ".gz", ".xz", ".zst", ".bz2", ".lzma"]
        var controlData: Data?
        var longNames: Data?
        var budget = 2_000_000
        while offset < end {
            try Task.checkCancellation()
            guard rows.count < 5000, end - offset >= 60 else { throw invalid }
            try file.seek(toOffset: offset)
            guard let header = try file.read(upToCount: 60), header.count == 60,
                  header.suffix(2).elementsEqual([96, 10]),
                  var name = String(data: header.prefix(16), encoding: .utf8)?.trimmingCharacters(in: .whitespaces),
                  let size = UInt64(String(decoding: header[48..<58], as: UTF8.self).trimmingCharacters(in: .whitespaces)),
                  size <= end - offset - 60 else { throw invalid }
            var prefix: UInt64 = 0
            if name == "//" {
                guard longNames == nil, size <= 2_000_000 else { throw invalid }
                let table = try file.read(upToCount: Int(size)) ?? Data()
                guard table.count == size else { throw invalid }
                longNames = table
            } else if name.hasPrefix("/"), name.dropFirst().first?.isNumber == true {
                // GNU offsets are byte positions at entry boundaries, not character indices.
                guard let table = longNames, let start = Int(name.dropFirst()), start < table.count,
                      start == 0 || (start >= 2 && table[start - 2] == 47 && table[start - 1] == 10),
                      let newline = table[start..<min(table.count, start + 4098)].firstIndex(of: 10),
                      newline > start + 1, table[newline - 1] == 47 else { throw invalid }
                let raw = table[start..<(newline - 1)]
                guard !raw.contains(0), let decoded = String(data: raw, encoding: .utf8) else { throw invalid }
                name = decoded
            } else if name.hasPrefix("#1/") {
                guard let length = UInt64(name.dropFirst(3)), length > 0, length <= min(size, 4096),
                      let data = try file.read(upToCount: Int(length)), data.count == length,
                      let decoded = String(data: data.prefix { $0 != 0 }, encoding: .utf8) else { throw invalid }
                name = decoded
                prefix = length
            } else if name.hasSuffix("/"), name != "/", name != "//" {
                name.removeLast()
            }
            guard !name.isEmpty else { throw invalid }
            let bytes = size - prefix
            let row = "\(rows.count + 1)  offset=\(offset + 60 + prefix) bytes=\(bytes)  \(name.debugDescription)"
            budget -= row.utf8.count
            guard budget >= 0 else { throw invalid }
            if debian && rows.isEmpty {
                guard name == "debian-binary", bytes == 4,
                      try file.read(upToCount: 4) == Data("2.0\n".utf8) else { throw invalid }
            }
            if debian, suffixes.contains(where: { name == "control.tar" + $0 }), controlData == nil, bytes > 0, bytes <= 1_048_576 {
                guard let data = try file.read(upToCount: Int(bytes)), data.count == bytes else { throw invalid }
                controlData = data
            }
            rows.append(row)
            names.append(name)
            offset += 60 + size + size % 2
        }
        guard offset == end else { throw invalid }
        guard debian else { return (rows, nil, nil) }
        let control = names.filter { name in suffixes.contains { name == "control.tar" + $0 } }
        let payload = names.filter { name in suffixes.contains { name == "data.tar" + $0 } }
        guard control.count == 1, payload.count == 1, names.filter({ $0 == "debian-binary" }).count == 1,
              let first = names.firstIndex(of: control[0]), let second = names.firstIndex(of: payload[0]), first < second else { return (rows, nil, nil) }
        return (rows, ["debian-binary = 2.0", "control = " + control[0], "payload = " + payload[0]], controlData)
    }
}

extension ARInventory {
    /// Only read the control stanza. Never extract paths or run maintainer scripts.
    static func controlFields(_ archive: Data) async throws -> [String] {
        let invalid = CocoaError(.fileReadCorruptFile)
        func tar(_ args: [String]) async throws -> String {
            let result = try await ProcessRunner.run("/usr/bin/tar", args, timeout: .seconds(5),
                                                     limit: 262_144, input: archive, retainData: true)
            guard result.status == 0, !result.timedOut, let data = result.completeData,
                  let text = String(data: data, encoding: .utf8) else { throw invalid }
            return text
        }
        let listing = try await tar(["-tf", "-"])
        let names = listing.split(separator: "\n").filter { $0 == "control" || $0 == "./control" }
        guard names.count == 1, let name = names.first else { throw invalid }
        let text = try await tar(["-xOf", "-", String(name)])
        let keys: Set<String> = ["package", "version", "architecture", "section", "priority", "installed-size",
                                 "depends", "pre-depends", "recommends", "conflicts", "provides", "description"]
        var seen = Set<String>(), rows = [String]()
        var previous = ""
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
            if line.isEmpty { break }
            if line.first == " " || line.first == "\t" {
                if keys.contains(previous), previous != "description" {
                    rows[rows.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { throw invalid }
            previous = line[..<colon].lowercased()
            guard keys.contains(previous) else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty, seen.insert(previous).inserted else { throw invalid }
            rows.append(String(line[..<colon]) + " = " + value)
        }
        guard seen.isSuperset(of: ["package", "version", "architecture"]) else { throw invalid }
        return rows
    }
}
