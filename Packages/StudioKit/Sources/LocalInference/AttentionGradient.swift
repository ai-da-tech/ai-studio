import Foundation

/// Simultaneous perturbation in normalized LoRA coordinates. Each step perturbs
/// both factors independently and estimates a gradient from two forward losses.
struct AttentionGradient {
    struct Trace: Codable, Sendable {
        let baseline: Float
        var losses: [Float] = []
        var selectedStep = 0

        mutating func record(_ loss: Float) throws -> Bool {
            guard loss.isFinite else { throw TrainingWeights.unsupported }
            let best = selectedStep == 0 ? baseline : losses[selectedStep - 1]
            losses.append(loss)
            guard loss < best else { return false }
            selectedStep = losses.count
            return true
        }
    }

    static let steps = 3
    static let rank = 4
    let layers: [TrainingWeights.Attention]

    init(_ weights: TrainingWeights) throws {
        let layers = weights.attention
        guard !layers.isEmpty, layers.count <= 256, Set(layers.map(\.block)).count == layers.count,
              layers.reduce(0, { $0 + $1.input + $1.output }) <= 2_000_000 else {
            throw TrainingWeights.unsupported
        }
        self.layers = layers
    }

    static func shifted(_ pairs: [LoRAPair], seed: UInt64, by amount: Float) -> [LoRAPair] {
        var state = seed
        func update(_ values: [Float], unit: Float) -> [Float] {
            values.map { value in
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return value + (state >> 63 == 0 ? amount : -amount) * unit
            }
        }
        return pairs.map { pair in
            LoRAPair(name: pair.name, a: update(pair.a, unit: 1 / sqrt(Float(pair.a.count / rank))),
                     b: update(pair.b, unit: 0.025))
        }
    }

    static func update(plus: Float, minus: Float, radius: Float, step: Int) throws -> Float {
        let gradient = (plus - minus) / (2 * radius)
        guard gradient.isFinite else { throw TrainingWeights.unsupported }
        return -min(1, max(-1, gradient)) * 0.5 / sqrt(Float(step))
    }

    func fit(engine: LocalEngine, settings: EngineSettings, folder: URL, weights: TrainingWeights,
             text: String, validation: String, output: @escaping @Sendable (String) async -> Void) async throws
        -> (TrainingFeatures, TrainingBatch, [LoRAPair], Trace) {
        var current = Self.shifted(layers.map {
            LoRAPair(name: $0.name, a: Array(repeating: 0, count: $0.input * Self.rank), b: [])
        }, seed: 317, by: 1).map {
            LoRAPair(name: $0.name, a: $0.a, b: Array(repeating: 0, count: weights.width * Self.rank))
        }
        func load(_ candidates: [[LoRAPair]], step: Int) async throws -> TrainingFeatures {
            try Task.checkCancellation()
            await engine.stop()
            let urls = try candidates.enumerated().map { index, candidate in
                let url = folder.appending(path: "gradient-\(step)-\(index).gguf")
                try LoRAPair.write(candidate, rank: Self.rank, architecture: weights.architecture, to: url)
                return url
            }
            let endpoint = try await engine.trainingEndpoint(settings, probes: urls)
            return TrainingFeatures(base: endpoint.baseURL.deletingLastPathComponent(), width: weights.width)
        }

        let base = try await load([], step: 0)
        let original = try await base.collect(validation, limit: 1024) { _ in }
        let baseline = try await base.collect(text, limit: 4096) { _ in }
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
        var trace = Trace(baseline: try loss(baseline))
        var selected: [LoRAPair] = []
        await output(String(localized: "Attention training loss: \(trace.baseline.formatted())") + "\n")
        for step in 1...Self.steps {
            let seed = UInt64(step) &* 0x9E3779B97F4A7C15
            let radius = Float(0.25) / pow(Float(step), 0.1)
            let client = try await load([Self.shifted(current, seed: seed, by: radius),
                                         Self.shifted(current, seed: seed, by: -radius)], step: step)
            try await client.setScales([1, 0])
            let plus = try loss(await client.collect(text, limit: 4096) { _ in })
            try await client.setScales([0, 1])
            let minus = try loss(await client.collect(text, limit: 4096) { _ in })
            let delta = try Self.update(plus: plus, minus: minus, radius: radius, step: step)
            current = Self.shifted(current, seed: seed, by: delta)
            let check = try await load([current], step: -step)
            try await check.setScales([1])
            let score = try loss(await check.collect(text, limit: 4096) { _ in })
            if try trace.record(score) { selected = current }
            await output("SPSA \(step)/\(Self.steps) · \(score.formatted())\n")
        }
        await output(String(localized: "Selected attention step: \(trace.selectedStep)") + "\n")
        let final = try await load(selected.isEmpty ? [] : [selected], step: Self.steps + 1)
        if !selected.isEmpty { try await final.setScales([1]) }
        return (final, original, selected, trace)
    }
}
