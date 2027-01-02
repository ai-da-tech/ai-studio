import Foundation

/// Little-endian GGUF v2/v3. Skip metadata arrays without constructing model objects.
enum GGUFInspection {
    static func inspect(_ file: FileHandle) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        var buffer = Data()
        var cursor = 0
        func take(_ length: UInt64) throws -> Range<Int> {
            guard length <= 32 * 1024 * 1024 - cursor else { throw CocoaError(.fileReadTooLarge) }
            let end = cursor + Int(length)
            guard end <= size else { throw invalid }
            while buffer.count < end {
                try Task.checkCancellation()
                guard let chunk = try file.read(upToCount: 65536), !chunk.isEmpty else { throw invalid }
                buffer.append(chunk)
            }
            defer { cursor = end }
            return cursor..<end
        }
        func integer(_ length: UInt64) throws -> UInt64 {
            let range = try take(length)
            return buffer[range].reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        func name() throws -> String {
            let length = try integer(8)
            guard length > 0, length <= 1024 else { throw invalid }
            let range = try take(length)
            guard let value = String(data: buffer[range], encoding: .utf8) else { throw invalid }
            return value
        }
        func skip(_ type: UInt64, count: UInt64 = 1, depth: Int = 0) throws {
            guard depth <= 4, count <= 32 * 1024 * 1024 else { throw invalid }
            switch type {
            case 0, 1, 7: _ = try take(count)
            case 2, 3: _ = try take(count * 2)
            case 4, 5, 6: _ = try take(count * 4)
            case 10, 11, 12: _ = try take(count * 8)
            case 8, 9:
                for index in 0..<count {
                    if index % 1024 == 0 { try Task.checkCancellation() }
                    if type == 8 {
                        _ = try take(integer(8))
                    } else {
                        try skip(integer(4), count: integer(8), depth: depth + 1)
                    }
                }
            default: throw invalid
            }
        }
        guard try integer(4) == 0x46554747 else { throw invalid }
        let version = try integer(4)
        guard version == 2 || version == 3 else { throw CocoaError(.fileReadUnsupportedScheme) }
        let count = try integer(8), metadata = try integer(8)
        guard count <= 100_000, metadata <= 100_000 else { throw CocoaError(.fileReadTooLarge) }
        var alignment: UInt64 = 32
        var facts = ["version = \(version)", "tensors = \(count)", "metadata = \(metadata)"]
        for _ in 0..<metadata {
            try Task.checkCancellation()
            let key = try name(), type = try integer(4)
            if key == "general.alignment" {
                guard type == 4 else { throw invalid }
                alignment = try integer(4)
                guard alignment > 0, alignment.nonzeroBitCount == 1 else { throw invalid }
            } else if key == "general.architecture", type == 8 {
                facts.append("architecture = " + (try name()).debugDescription)
            } else {
                try skip(type)
            }
        }
        let layouts: [UInt64: (block: UInt64, bytes: UInt64)] = [
            0: (1, 4), 1: (1, 2), 2: (32, 18), 3: (32, 20), 6: (32, 22),
            7: (32, 24), 8: (32, 34), 12: (256, 144), 14: (256, 210), 30: (1, 2)
        ]
        var tensors = [(offset: UInt64, bytes: UInt64?)]()
        var rows = [String]()
        var unchecked = 0
        for _ in 0..<count {
            try Task.checkCancellation()
            let key = try name(), rank = try integer(4)
            guard (1...4).contains(rank) else { throw invalid }
            var shape = [UInt64]()
            for _ in 0..<rank {
                let dimension = try integer(8)
                guard dimension > 0 else { throw invalid }
                shape.append(dimension)
            }
            let type = try integer(4), offset = try integer(8)
            guard offset % alignment == 0 else { throw invalid }
            var bytes: UInt64?
            if let layout = layouts[type] {
                guard shape[0] % layout.block == 0 else { throw invalid }
                var length = shape[0] / layout.block
                for factor in Array(shape.dropFirst()) + [layout.bytes] {
                    let product = length.multipliedReportingOverflow(by: factor)
                    guard !product.overflow else { throw invalid }
                    length = product.partialValue
                }
                bytes = length
            } else { unchecked += 1 }
            tensors.append((offset, bytes))
            if rows.count < 256 {
                let length = bytes.map { String($0) } ?? "unknown"
                rows.append("\(key.debugDescription) type=\(type) shape=\(shape) relativeOffset=\(offset) bytes=\(length)")
            }
        }
        let start = (UInt64(cursor) + alignment - 1) & ~(alignment - 1)
        if count > 0 {
            guard start <= size else { throw invalid }
            var next = size - start
            for tensor in tensors.sorted(by: { $0.offset > $1.offset }) {
                guard tensor.offset < next, (tensor.bytes ?? 1) <= next - tensor.offset else { throw invalid }
                next = tensor.offset
            }
            facts.append("dataOffset = \(start)")
        }
        facts += ["alignment = \(alignment)", "uncheckedTypes = \(unchecked)"]
        return ArtifactInspection(format: "GGUF", groups: [
            .init(key: "header", rows: facts), .init(key: "tensors", rows: rows)
        ], incomplete: count > 256 || unchecked > 0)
    }
}
