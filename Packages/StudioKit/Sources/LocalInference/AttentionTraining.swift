import Foundation

/// Fit independent coefficients of rank-one attention updates by evaluating the actual model.
/// The frozen directions and fitted coefficients are folded into ordinary LoRA tensors at export.
struct AttentionTraining: Sendable {
    let layers: [TrainingWeights.Attention]
    let directions: [LoRAPair]
    let perLayer: Int

    // Two groups bound the number of loaded probe adapters, independent of model depth.
    var groupSize: Int { (layers.count + 1) / 2 }
    var probes: [[LoRAPair]] {
        (0..<(2 * perLayer)).map { i in
            let start = (i / perLayer) * groupSize
            return (start..<min(start + groupSize, layers.count)).map { layer in
                directions[layer * perLayer + i % perLayer]
            }
        }
    }

    init(projections: [TrainingWeights.Attention], rank: Int, all: Bool = false) throws {
        layers = all ? projections : Array(projections.prefix(2))
        guard layers.count >= 2, Set(layers.map(\.block)).count == layers.count else {
            throw EngineError(String(localized: "This model lacks two supported attention projections. Choose output only."))
        }
        guard layers.count <= 256, layers.reduce(0, { $0 + $1.input + $1.output }) * rank <= 64 * 1024 * 1024 else {
            throw TrainingWeights.unsupported
        }
        let count = min(rank, 4)
        perLayer = count
        var state: UInt64 = 317
        func vector(_ length: Int, scale: Float) -> [Float] {
            (0..<length).map { _ in
                state = state &* 6364136223846793005 &+ 1
                return state >> 63 == 0 ? scale : -scale
            }
        }
        directions = layers.flatMap { layer in
            (0..<count).map { _ in
                LoRAPair(name: layer.name, a: vector(layer.input, scale: 1 / sqrt(Float(layer.input))),
                         b: vector(layer.output, scale: 0.025))
            }
        }
    }

    func writeProbes(in folder: URL, architecture: String) throws -> [URL] {
        try probes.enumerated().map { index, group in
            let url = folder.appending(path: "probe-\(index).gguf")
            try LoRAPair.write(group, rank: 1, architecture: architecture, to: url)
            return url
        }
    }

    func packed(scales: [Float], rank: Int) -> [LoRAPair] {
        layers.enumerated().compactMap { i, layer in
            let start = (i / groupSize) * perLayer
            guard scales[start..<(start + perLayer)].contains(where: { $0 != 0 }) else { return nil }
            var a = [Float](repeating: 0, count: rank * layer.input)
            var b = [Float](repeating: 0, count: rank * layer.output)
            for column in 0..<perLayer {
                let direction = directions[i * perLayer + column]
                a.replaceSubrange((column * layer.input)..<((column + 1) * layer.input), with: direction.a)
                for row in 0..<layer.output { b[row * rank + column] = direction.b[row] * scales[start + column] }
            }
            return LoRAPair(name: layer.name, a: a, b: b)
        }
    }

    func fit(client: TrainingFeatures, text: String, weights: TrainingWeights,
             output: @escaping @Sendable (String) async -> Void) async throws -> [Float] {
        let lines = text.split(separator: "\n")
        let n = min(lines.count, 4)
        let subset = (0..<n).map { lines[$0 * lines.count / n] }.joined(separator: "\n")
        let groups = probes
        var scales = [Float](repeating: 0, count: groups.count)
        try await client.setScales(scales)
        let baseline = try await client.collect(subset, limit: 4096) { _ in }
        var ids = Set(baseline.labels)
        for i in 0..<256 { ids.insert(i * weights.vocabulary / 256) }
        let classes = ids.sorted()
        let rows = try weights.rows(classes)
        func loss(_ examples: TrainingBatch) throws -> Float {
            guard examples.labels == baseline.labels else { throw TrainingWeights.unsupported }
            var frozen = OutputLoRA(width: weights.width, vocabulary: weights.vocabulary, rank: 1, classes: classes)
            let data = try frozen.samples(examples, rows: rows)
            return try frozen.step(data, range: data.labels.indices, rate: 0)
        }
        var best = try loss(baseline)
        await output(String(localized: "Attention training loss: \(best.formatted())") + "\n")
        for i in groups.indices {
            try Task.checkCancellation()
            var selected: Float = 0
            for sign: Float in [1, -1] {
                scales[i] = sign
                try await client.setScales(scales)
                let features = try await client.collect(subset, limit: 4096) { _ in }
                let score = try loss(features)
                if score < best { selected = sign; best = score }
            }
            scales[i] = selected
            let names = groups[i].map(\.name)
            let label = names.count == 1 ? names[0] : names[0] + " … " + names[names.count - 1]
            await output("\(label) · \(i + 1)/\(groups.count) · \(best.formatted())\n")
        }
        try await client.setScales(scales)
        return scales
    }
}
