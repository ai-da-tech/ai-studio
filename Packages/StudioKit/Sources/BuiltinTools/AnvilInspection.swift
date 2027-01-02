import CryptoKit
import Foundation

/// Anvil and McRegion use the same big-endian location and timestamp tables.
enum AnvilInspection {
    static func inspect(_ file: FileHandle, source: URL) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let size = try file.seekToEnd()
        func read(_ offset: Int, _ length: Int) throws -> Data {
            guard offset <= size, length <= size - UInt64(offset) else { throw invalid }
            if length == 0 { return Data() }
            try file.seek(toOffset: UInt64(offset))
            guard let bytes = try file.read(upToCount: length), bytes.count == length else { throw invalid }
            return bytes
        }
        func word(_ data: Data, _ offset: Int) -> Int {
            data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        let header = try read(0, 8192)
        let sectors = size / 4096
        var entries = [(slot: Int, start: Int, end: Int, timestamp: Int)]()
        for slot in 0..<1024 {
            let location = word(header, slot * 4)
            if location == 0 { continue }
            let start = location >> 8, count = location & 255
            guard start >= 2, count > 0 else { throw invalid }
            entries.append((slot, start, start + count, word(header, 4096 + slot * 4)))
        }
        guard !entries.isEmpty else { throw invalid }
        entries.sort { $0.start < $1.start }
        for (lhs, rhs) in zip(entries, entries.dropFirst()) where lhs.end > rhs.start { throw invalid }

        let suffixes = [1: "gz", 2: "zlib", 3: "nbt", 4: "lz4", 127: "bin"]
        let timestamps = entries.allSatisfy { $0.timestamp >= 1_262_304_000 }
        let truncated = entries.contains { $0.end > sectors }
        var signature = false
        if entries[0].start == 2, size >= 8197 {
            let prefix = try read(8192, 5)
            let length = word(prefix, 0)
            signature = length > 0 && length <= (entries[0].end - 2) * 4096 - 4
                && suffixes[Int(prefix[4] & 127)] != nil
        }
        guard truncated ? (signature && timestamps) : (signature || timestamps) else { throw invalid }

        var free = sectors - 2
        var budget = 64 * 1024 * 1024
        var rows = [String](), warnings = [String](), regions = [GPUAssetRegion]()
        if size % 4096 != 0 { warnings.append("partialSector") }
        for entry in entries {
            try Task.checkCancellation()
            let id = "\(entry.slot % 32).\(entry.slot / 32)"
            let start = entry.start * 4096, capacity = (entry.end - entry.start) * 4096
            if entry.start < sectors { free -= min(UInt64(entry.end), sectors) - UInt64(entry.start) }
            guard entry.end <= sectors else { warnings.append("\(id) truncated"); continue }
            let prefix = try read(start, 5)
            let length = word(prefix, 0)
            guard length > 0, length <= capacity - 4 else {
                warnings.append("\(id) invalidLength=\(length)")
                continue
            }
            guard prefix[4] & 128 == 0 else { warnings.append("\(id) external"); continue }
            let type = Int(prefix[4])
            if suffixes[type] == nil { warnings.append("\(id) unknownCompression=\(type)") }
            let filename = "\(id)." + (suffixes[type] ?? "bin")
            let label = "chunks/\(filename) sectors=\(entry.start)..<\(entry.end) timestamp=\(entry.timestamp) compression=\(type) bytes=\(length - 1)"
            guard capacity - 5 <= budget else {
                rows.append(label)
                warnings.append("\(id) byteLimit")
                continue
            }
            budget -= capacity - 5
            let bytes = try read(start + 5, capacity - 5)
            if bytes.dropFirst(length - 1).contains(where: { $0 != 0 }) { warnings.append("\(id) nonzeroPadding") }
            let digest = SHA256.hash(data: bytes.prefix(length - 1))
            rows.append(label + " sha256=" + digest.map { String(format: "%02x", $0) }.joined())
            regions.append(GPUAssetRegion(label: label, source: source, offset: UInt64(start + 5),
                                          count: length - 1, digest: digest, suggestedFilename: filename))
        }
        if free > 0 { warnings.append("unallocatedSectors") }
        var groups: [ArtifactInspection.Group] = [
            .init(key: "header", rows: ["bytes = \(size)", "sectors = \(sectors)", "freeSectors = \(free)",
                                        "locations = \(entries.count)", "members = \(rows.count)"]),
            .init(key: "chunks", rows: rows)
        ]
        if !warnings.isEmpty { groups.append(.init(key: "regionWarnings", rows: warnings)) }
        return ArtifactInspection(format: source.pathExtension.lowercased() == "mca" ? "Anvil" : "McRegion",
                                  groups: groups, incomplete: !warnings.isEmpty, assetRegions: regions)
    }
}
