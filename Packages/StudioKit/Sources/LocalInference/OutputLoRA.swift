import Accelerate
import Foundation

struct TrainingBatch {
    var features: [Float] = []
    var labels: [Int] = []
}

/// Fit a low-rank residual on the frozen output projection with a sampled softmax.
/// One row per answer token. Prompt tokens supply context but never contribute loss.
struct OutputLoRA {
    let width: Int
    let vocabulary: Int
    let rank: Int
    let classes: [Int]
    var a: [Float]
    var b: [Float]

    init(width: Int, vocabulary: Int, rank: Int, classes: [Int]) {
        self.width = width
        self.vocabulary = vocabulary
        self.rank = rank
        self.classes = classes
        var state: UInt64 = 12345
        a = (0..<(rank * width)).map { _ in
            state = state &* 6364136223846793005 &+ 1
            return (Float(state >> 40) / 8388608 - 1) / sqrt(Float(width))
        }
        b = .init(repeating: 0, count: rank * classes.count)
    }

    static func product(_ x: [Float], _ y: [Float], _ m: Int, _ n: Int, _ k: Int,
                        transposeX: Bool = false, transposeY: Bool = false) -> [Float] {
        var z = [Float](repeating: 0, count: m * n)
        func transpose(_ values: [Float], columns: Int, rows: Int) -> [Float] {
            var result = [Float](repeating: 0, count: values.count)
            vDSP_mtrans(values, 1, &result, 1, vDSP_Length(columns), vDSP_Length(rows))
            return result
        }
        let left = transposeX ? transpose(x, columns: m, rows: k) : x
        let right = transposeY ? transpose(y, columns: k, rows: n) : y
        vDSP_mmul(left, 1, right, 1, &z, 1, vDSP_Length(m), vDSP_Length(n), vDSP_Length(k))
        return z
    }

    struct Samples {
        let x: [Float]
        let logits: [Float]
        let labels: [Int]
    }

    func samples(_ batch: TrainingBatch, rows: [Float]) throws -> Samples {
        let indices = Dictionary(uniqueKeysWithValues: classes.enumerated().map { ($1, $0) })
        let labels = batch.labels.compactMap { indices[$0] }
        guard !labels.isEmpty, labels.count == batch.labels.count, batch.features.count == labels.count * width,
              rows.count == classes.count * width else { throw TrainingWeights.unsupported }
        return Samples(x: batch.features, logits: Self.product(batch.features, rows, labels.count, classes.count, width,
                                                              transposeY: true), labels: labels)
    }

    mutating func step(_ data: Samples, range: Range<Int>, rate: Float) throws -> Float {
        let count = range.count
        let n = classes.count
        let x = Array(data.x[(range.lowerBound * width)..<(range.upperBound * width)])
        let hidden = Self.product(x, a, count, rank, width, transposeY: true)
        var scores = Self.product(hidden, b, count, n, rank, transposeY: true)
        var loss: Float = 0
        for row in 0..<count {
            let start = row * n
            let target = start + data.labels[range.lowerBound + row]
            var maxScore = -Float.infinity
            for j in start..<(start + n) {
                scores[j] += data.logits[range.lowerBound * n + j]
                maxScore = max(maxScore, scores[j])
            }
            loss += maxScore - scores[target]
            var sum: Float = 0
            for j in start..<(start + n) {
                scores[j] = exp(scores[j] - maxScore)
                sum += scores[j]
            }
            loss += log(sum)
            for j in start..<(start + n) { scores[j] /= sum }
            scores[target] -= 1
        }
        guard loss.isFinite else { throw CocoaError(.fileReadCorruptFile) }
        if rate > 0 {
            let dh = Self.product(scores, b, count, rank, n)
            let da = Self.product(dh, x, rank, width, count, transposeX: true)
            let db = Self.product(scores, hidden, n, rank, count, transposeX: true)
            func update(_ weights: inout [Float], _ gradient: [Float]) {
                let scale = -rate / max(Float(count), sqrt(vDSP.sumOfSquares(gradient)))
                weights = vDSP.add(multiplication: (gradient, scale), weights)
            }
            update(&a, da)
            update(&b, db)
        }
        return loss / Float(count)
    }

    func write(to file: URL, architecture: String, internalLayers: [LoRAPair] = []) throws {
        var full = [Float](repeating: 0, count: vocabulary * rank)
        for (i, token) in classes.enumerated() {
            full.replaceSubrange((token * rank)..<((token + 1) * rank), with: b[(i * rank)..<((i + 1) * rank)])
        }
        let output = LoRAPair(name: "output.weight", a: a, b: full)
        try LoRAPair.write(internalLayers + [output], rank: rank, architecture: architecture, to: file)
    }
}

struct LoRAPair: Sendable {
    let name: String
    let a: [Float]
    let b: [Float]

    static func write(_ pairs: [Self], rank: Int, architecture: String, to file: URL) throws {
        var data = Data("GGUF".utf8)
        func number<T: FixedWidthInteger>(_ x: T) { withUnsafeBytes(of: x.littleEndian) { data.append(contentsOf: $0) } }
        func string(_ s: String) { number(UInt64(s.utf8.count)); data.append(contentsOf: s.utf8) }
        number(UInt32(3))
        number(UInt64(pairs.count * 2))
        number(UInt64(4))
        for (key, value) in [("general.type", "adapter"), ("general.architecture", architecture), ("adapter.type", "lora")] {
            string(key)
            number(UInt32(8))
            string(value)
        }
        string("adapter.lora.alpha")
        number(UInt32(6))
        number(Float(rank).bitPattern)
        func tensor(_ name: String, _ columns: Int, _ rows: Int, _ offset: Int) {
            string(name)
            number(UInt32(2))
            number(UInt64(columns))
            number(UInt64(rows))
            number(UInt32(0))
            number(UInt64(offset))
        }
        var offset = 0
        for pair in pairs {
            guard rank > 0, pair.a.count.isMultiple(of: rank), pair.b.count.isMultiple(of: rank) else {
                throw CocoaError(.fileWriteUnknown)
            }
            tensor(pair.name + ".lora_a", pair.a.count / rank, rank, offset)
            offset += (pair.a.count * 4 + 31) / 32 * 32
            tensor(pair.name + ".lora_b", rank, pair.b.count / rank, offset)
            offset += (pair.b.count * 4 + 31) / 32 * 32
        }
        for pair in pairs {
            for values in [pair.a, pair.b] {
                while data.count % 32 != 0 { data.append(0) }
                values.withUnsafeBytes { data.append(contentsOf: $0) }
            }
        }
        try data.write(to: file)
    }
}
