import Foundation

/// Shard names are declarations only. Never resolve them relative to the index.
enum SafeTensorInspection {
    private struct Index: Decodable {
        let weight_map: [String: String]
    }

    private struct Tensor: Decodable {
        let dtype: String
        let shape: [UInt64]
        let data_offsets: [UInt64]
    }

    private enum Entry: Decodable {
        case metadata, tensor(Tensor)

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if decoder.codingPath.last?.stringValue == "__metadata__" {
                _ = try value.decode([String: String].self)
                self = .metadata
            } else {
                self = .tensor(try value.decode(Tensor.self))
            }
        }
    }

    static func inspect(_ file: FileHandle, index: Bool) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        var length = size
        if !index {
            guard size >= 8, let prefix = try file.read(upToCount: 8), prefix.count == 8 else { throw invalid }
            length = prefix.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
            guard length <= size - 8 else { throw invalid }
        }
        guard length <= 8 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        guard length > 0, let data = try file.read(upToCount: Int(length)), data.count == length else { throw invalid }
        try Task.checkCancellation()
        let decoder = JSONDecoder()
        let limit = 256
        var rows = [String]()
        if index {
            let map = try decoder.decode(Index.self, from: data).weight_map
            guard !map.isEmpty else { throw invalid }
            for name in map.keys.sorted().prefix(limit) {
                guard let shard = map[name] else { throw invalid }
                rows.append("\(name.debugDescription) → \(shard.debugDescription)")
            }
            return ArtifactInspection(format: "Safetensors index", groups: [
                .init(key: "header", rows: ["tensors = \(map.count)", "shards = \(Set(map.values).count)"]),
                .init(key: "weightMap", rows: rows)
            ], incomplete: map.count > limit)
        }
        guard data.first == 0x7b else { throw invalid }
        let entries = try decoder.decode([String: Entry].self, from: data)
        let payload = size - 8 - length
        let widths: [String: UInt64] = [
            "BOOL": 1, "I8": 1, "U8": 1, "F8_E4M3": 1, "F8_E5M2": 1,
            "I16": 2, "U16": 2, "F16": 2, "BF16": 2, "I32": 4, "U32": 4, "F32": 4,
            "I64": 8, "U64": 8, "F64": 8, "C64": 8
        ]
        var ranges = [Range<UInt64>]()
        var unchecked = 0
        for name in entries.keys.sorted() {
            try Task.checkCancellation()
            guard case .tensor(let tensor)? = entries[name] else { continue }
            let offsets = tensor.data_offsets
            guard offsets.count == 2, offsets[0] <= offsets[1], offsets[1] <= payload,
                  !tensor.dtype.isEmpty else { throw invalid }
            let bytes = offsets[1] - offsets[0]
            if let width = widths[tensor.dtype] {
                var expected = tensor.shape.contains(0) ? 0 : width
                for dimension in tensor.shape {
                    let product = expected.multipliedReportingOverflow(by: dimension)
                    guard !product.overflow else { throw invalid }
                    expected = product.partialValue
                }
                guard expected == bytes else { throw invalid }
            } else {
                unchecked += 1
            }
            ranges.append(offsets[0]..<offsets[1])
            if rows.count < limit {
                rows.append("\(name.debugDescription) dtype=\(tensor.dtype.debugDescription) shape=\(tensor.shape) offset=\(8 + length + offsets[0]) bytes=\(bytes)")
            }
        }
        var end: UInt64 = 0
        for range in ranges.sorted(by: { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }) {
            guard range.lowerBound == end else { throw invalid }
            end = range.upperBound
        }
        guard end == payload else { throw invalid }
        return ArtifactInspection(format: "Safetensors", groups: [
            .init(key: "header", rows: ["tensors = \(ranges.count)", "payloadBytes = \(payload)", "uncheckedDTypes = \(unchecked)"]),
            .init(key: "tensors", rows: rows)
        ], incomplete: ranges.count > limit || unchecked > 0)
    }
}
