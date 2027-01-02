import Foundation

/// `deno compile` payload markers in a host executable. Nothing is extracted or run.
/// Legacy builds end with `d3n0l4nd` and big-endian offsets; newer builds embed a section
/// that starts with `d3n0l4nd` followed by length-prefixed metadata JSON.
enum DenoCompile {
    static let magic = Array("d3n0l4nd".utf8)
    static let scanLimit: UInt64 = 512 << 20

    static func inspect(_ file: FileHandle) throws -> ArtifactInspection? {
        let size = try file.seekToEnd()
        guard size > UInt64(magic.count) else { return nil }
        func read(_ offset: UInt64, _ count: Int) throws -> [UInt8] {
            try file.seek(toOffset: offset)
            return [UInt8](try file.read(upToCount: count) ?? Data())
        }
        var markers = [UInt64](), eszip = [String]()
        let chunk = 4 << 20, overlap = 16
        var offset: UInt64 = 0
        let end = min(size, scanLimit)
        let eszipMagics = ["ESZIP_V2", "ESZIP2.1", "ESZIP2.2", "ESZIP2.3"].map { Array($0.utf8) }
        while offset < end, markers.count < 16 {
            try Task.checkCancellation()
            let bytes = try read(offset, Int(min(UInt64(chunk + overlap), end - offset)))
            if bytes.count < magic.count { break }
            for index in 0...(bytes.count - magic.count) where index < chunk || offset + UInt64(chunk) >= end {
                let byte = bytes[index]
                if byte == 0x64, bytes[index..<(index + 8)].elementsEqual(magic) {
                    let at = offset + UInt64(index)
                    if markers.last != at, markers.count < 16 { markers.append(at) }
                } else if byte == 0x45, eszip.count < 16, let found = eszipMagics.first(where: { bytes[index..<(index + 8)].elementsEqual($0) }) {
                    eszip.append("\(String(decoding: found, as: UTF8.self)) offset=\(offset + UInt64(index))")
                }
            }
            offset += UInt64(chunk)
        }
        guard !markers.isEmpty else { return nil }
        var facts = ["scope = marker scan; payload not extracted, modules and file contents not read",
                     "hostBytes = \(size)", "markers = \(markers.count)", "scannedBytes = \(end)"]
        var metadataKeys = [String]()

        func keys(_ data: [UInt8]) -> [String]? {
            guard data.first == UInt8(ascii: "{"),
                  let object = try? JSONSerialization.jsonObject(with: Data(data)) as? [String: Any] else { return nil }
            return object.keys.sorted()
        }

        // Legacy trailer: magic + eszip and metadata positions (24 bytes), or + npm positions (40 bytes).
        for length in [40, 24] where size >= UInt64(length) && markers.contains(size - UInt64(length)) {
            let trailer = try read(size - UInt64(length), length)
            let values = stride(from: 8, to: length, by: 8).map { trailer[$0..<($0 + 8)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
            let trailerStart = size - UInt64(length)
            guard values.allSatisfy({ $0 <= trailerStart }), zip(values, values.dropFirst()).allSatisfy({ $0 <= $1 }) else {
                facts.append("legacyTrailer = invalid offsets")
                break
            }
            facts += ["layout = legacy trailer (\(length) bytes)", "eszipOffset = \(values[0])", "metadataOffset = \(values[1])",
                      "eszipBytes = \(values[1] - values[0])"]
            let metadataEnd = values.count > 2 ? values[2] : trailerStart
            let metadataBytes = metadataEnd - values[1]
            facts.append("metadataBytes = \(metadataBytes)")
            if metadataBytes <= 1 << 20, let found = keys(try read(values[1], Int(metadataBytes))) { metadataKeys = found }
            break
        }
        // Section layout: magic, then a little-endian u64 length and the metadata JSON.
        if metadataKeys.isEmpty, !facts.contains(where: { $0.hasPrefix("layout") }) {
            for marker in markers where marker + 16 < size {
                let prefix = try read(marker + 8, 8)
                guard prefix.count == 8 else { continue }
                let length = prefix.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                guard length > 1, length <= 1 << 20, marker + 16 + length <= size,
                      let found = keys(try read(marker + 16, Int(length))) else { continue }
                facts += ["layout = embedded section", "sectionOffset = \(marker)", "metadataBytes = \(length)"]
                metadataKeys = found
                break
            }
            if metadataKeys.isEmpty { facts.append("layout = unrecognized") }
        }
        facts.append("metadataKeys = \(metadataKeys.count)")
        var groups: [ArtifactInspection.Group] = [
            .init(key: "header", rows: facts),
            .init(key: "markers", rows: markers.map { "d3n0l4nd offset=\($0)" }),
        ]
        // Values can hold permissions, environment and argv, so only key names are listed.
        if !metadataKeys.isEmpty { groups.append(.init(key: "metadataKeys", rows: metadataKeys)) }
        if !eszip.isEmpty { groups.append(.init(key: "eszip", rows: eszip)) }
        return ArtifactInspection(format: "Deno compile", groups: groups,
                                  incomplete: size > scanLimit || markers.count >= 16 || metadataKeys.isEmpty)
    }
}
