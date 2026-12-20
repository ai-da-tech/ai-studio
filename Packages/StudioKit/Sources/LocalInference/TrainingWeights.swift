import Foundation

/// Read the frozen output projection only. Never map model weights writable.
struct TrainingWeights {
    struct Attention: Sendable {
        let block: Int
        let input: Int
        let output: Int
        var name: String { "blk.\(block).attn_output.weight" }
    }
    let attention: [Attention]
    let architecture: String
    let width: Int
    let vocabulary: Int
    let kind: UInt32
    let offset: Int
    let rowBytes: Int
    let data: Data

    static var unsupported: EngineError {
        EngineError(String(localized: "Training needs a single GGUF with an explicit F32, F16, BF16, Q8_0 or Q6_K output layer."))
    }

    init(_ url: URL) throws {
        let map = try Data(contentsOf: url, options: .alwaysMapped)
        var r = GGUFAdapter.Reader(data: map)
        guard try r.number(UInt32.self) == 0x46554747, [2,3].contains(try r.number(UInt32.self)) else { throw Self.unsupported }
        let tensors = try r.length()
        let count = try r.length()
        var arch = ""
        var alignment = 32
        for _ in 0..<count {
            let key = try r.string()
            let type = try r.number(UInt32.self)
            if key == "general.architecture", type == 8 {
                arch = try r.string()
            } else if key == "general.alignment", type == 4 {
                alignment = Int(try r.number(UInt32.self))
            } else if key == "split.count", type == 2 {
                guard try r.number(UInt16.self) <= 1 else { throw Self.unsupported }
            } else if type == 9 {
                let subtype = try r.number(UInt32.self)
                let size = try r.length()
                try r.skip(subtype, count: size)
            } else { try r.skip(type, count: 1) }
        }
        guard !arch.isEmpty, (1...65536).contains(alignment), tensors <= 1_000_000 else { throw Self.unsupported }
        var layers: [Attention] = []
        var info: (Int, Int, UInt32, Int)?
        for _ in 0..<tensors {
            let name = try r.string()
            let n = try r.number(UInt32.self)
            guard (1...4).contains(n) else { throw Self.unsupported }
            let dims = try (0..<n).map { _ in try r.length() }
            let type = try r.number(UInt32.self)
            let start = try r.length()
            if dims.count == 2, dims[0] > 0, dims[0] <= 32768,
               let match = name.wholeMatch(of: /blk\.([0-9]+)\.attn_output\.weight/), let block = Int(match.1) {
                layers.append(Attention(block: block, input: dims[0], output: dims[1]))
            }
            if name == "output.weight", dims.count == 2 { info = (dims[0], dims[1], type, start) }
        }
        guard let (w, v, type, start) = info, (1...16384).contains(w), (2...524288).contains(v) else { throw Self.unsupported }
        let stride: Int
        switch type {
        case 0: stride = w * 4
        case 1, 30: stride = w * 2
        case 8 where w % 32 == 0: stride = w / 32 * 34
        case 14 where w % 256 == 0: stride = w / 256 * 210
        default: throw Self.unsupported
        }
        let header = (r.position + alignment - 1) / alignment * alignment
        guard start <= map.count - header - v * stride else { throw Self.unsupported }
        attention = layers.filter { $0.output == w }.sorted { $0.block > $1.block }
        data = map
        width = w
        vocabulary = v
        architecture = arch
        kind = type
        rowBytes = stride
        offset = header + start
    }

    /// Decode IEEE binary16 weights and block scales on both Mac architectures.
    static func binary16(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exponent = UInt32(bits >> 10) & 31
        let fraction = UInt32(bits & 0x03ff)
        if exponent == 0 {
            let magnitude = Float(fraction) * 0x1p-24
            return sign == 0 ? magnitude : -magnitude
        }
        let biased: UInt32 = exponent == 31 ? 255 : exponent + 112
        return Float(bitPattern: sign | (biased << 23) | (fraction << 13))
    }

    func rows(_ ids: [Int]) throws -> [Float] {
        var result = [Float](repeating: 0, count: ids.count * width)
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            func half(_ i: Int) -> Float {
                Self.binary16(bytes.loadUnaligned(fromByteOffset: i, as: UInt16.self))
            }
            for (index, id) in ids.enumerated() {
                try Task.checkCancellation()
                guard (0..<vocabulary).contains(id) else { throw Self.unsupported }
                let base = offset + id * rowBytes
                for j in 0..<width {
                    let value: Float
                    switch kind {
                    case 0: value = bytes.loadUnaligned(fromByteOffset: base + j * 4, as: Float.self)
                    case 1: value = half(base + j * 2)
                    case 30: value = Float(bitPattern: UInt32(bytes.loadUnaligned(fromByteOffset: base + j * 2, as: UInt16.self)) << 16)
                    case 8:
                        let block = base + (j / 32) * 34
                        value = half(block) * Float(Int8(bitPattern: bytes[block + 2 + j % 32]))
                    default:
                        let block = base + (j / 256) * 210
                        let group = (j / 32) % 4
                        let section = (j / 128) % 2
                        let low = bytes[block + section * 64 + j % 64] >> (group / 2 * 4)
                        let high = bytes[block + 128 + section * 32 + j % 32] >> (group * 2)
                        let q = Int(low & 15) + Int(high & 3) * 16 - 32
                        let scale = Int8(bitPattern: bytes[block + 192 + j % 256 / 16])
                        value = half(block + 208) * Float(scale) * Float(q)
                    }
                    guard value.isFinite else { throw Self.unsupported }
                    result[index * width + j] = value
                }
            }
        }
        return result
    }
}
