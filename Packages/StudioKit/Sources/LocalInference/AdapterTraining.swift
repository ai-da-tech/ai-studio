import CryptoKit
import Foundation
import Store

/// Fit the output projection locally, using only training and validation examples.
public struct AdapterTraining: Sendable {
    public let model: URL
    public let iterations: Int
    public let rank: Int
    public enum Depth: String, Sendable { case output, lastTwo, allSupported, gradient }
    public let depth: Depth
    public var attention: Bool { depth != .output }

    public init(model: URL, iterations: Int, rank: Int, attention: Bool = false) {
        self.init(model: model, iterations: iterations, rank: rank, depth: attention ? .lastTwo : .output)
    }

    public init(model: URL, iterations: Int, rank: Int, depth: Depth) {
        self.depth = depth
        self.model = model
        self.iterations = iterations
        self.rank = rank
    }

    struct Receipt: Codable {
        let created: Date
        let build: String?
        let trainer: String
        let depth: String?
        let attentionScales: [Float]?
        let attentionLayers: [String]?
        let gradientTrace: AttentionGradient.Trace?
        let attentionValidationLoss: Float?
        let initialLoss: Float?
        let validationLoss: Float?
        let selectedStep: Int?
        let iterations: Int
        let rank: Int
        let train: String
        let validation: String
        let weights: [String]
        let adapter: String
    }

    private func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private struct Prepared {
        let train: TrainingBatch
        let valid: TrainingBatch
        let original: TrainingBatch?
        let layers: [LoRAPair]
        let scales: [Float]?
        let trace: AttentionGradient.Trace?
    }

    private func features(_ training: String, _ validation: String, settings: EngineSettings, weights: TrainingWeights,
                          output: @escaping @Sendable (String) async -> Void) async throws -> Prepared {
        let internalFit = attention && depth != .gradient ? try AttentionTraining(projections: weights.attention, rank: rank, all: depth == .allSupported) : nil
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        if attention { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        defer { if attention { try? FileManager.default.removeItem(at: folder) } }
        let probes = try internalFit?.writeProbes(in: folder, architecture: weights.architecture) ?? []
        let engine = await LocalEngine.llama
        try await engine.acquire()
        do {
            try Task.checkCancellation()
            try await engine.stopForTraining()
            let client: TrainingFeatures
            var original: TrainingBatch?
            let layers: [LoRAPair]
            var scales: [Float]?
            var trace: AttentionGradient.Trace?
            if depth == .gradient {
                (client, original, layers, trace) = try await AttentionGradient(weights).fit(
                    engine: engine, settings: settings, folder: folder, weights: weights,
                    text: training, validation: validation, output: output)
            } else {
                let endpoint = try await engine.trainingEndpoint(settings, probes: probes)
                client = TrainingFeatures(base: endpoint.baseURL.deletingLastPathComponent(), width: weights.width)
                if attention {
                    try await client.setScales(Array(repeating: 0, count: probes.count))
                    await output(String(localized: "Checking the base model…") + "\n")
                    original = try await client.collect(validation, limit: 1024) { _ in }
                }
                scales = try await internalFit?.fit(client: client, text: training, weights: weights, output: output)
                layers = internalFit?.packed(scales: scales ?? [], rank: rank) ?? []
            }
            if attention && layers.isEmpty {
                await output(String(localized: "No attention update improved training loss. Saving the output layer only.") + "\n")
            }
            await output("train.jsonl\n")
            let train = try await client.collect(training, limit: 4096, progress: output)
            await output("valid.jsonl\n")
            let valid = try await client.collect(validation, limit: 1024, progress: output)
            try await engine.stopForTraining()
            await engine.release()
            return Prepared(train: train, valid: valid, original: original, layers: layers, scales: scales, trace: trace)
        } catch {
            await engine.stop()
            await engine.release()
            throw error
        }
    }

    public func run(train: String, validation: String, in parent: URL,
                    output: @escaping @Sendable (String) async -> Void) async throws -> URL {
        let fm = FileManager.default
        guard depth != .gradient || rank == AttentionGradient.rank, (1...10000).contains(iterations), [4, 8, 16, 32, 64].contains(rank),
              model.pathExtension.lowercased() == "gguf" else { throw TrainingWeights.unsupported }
        let training = train.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = validation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !training.isEmpty, !valid.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        try AnswerDataset.validate(training + "\n" + valid)
        var settings = EngineSettings(model: model.path(percentEncoded: false), contextLength: 1024)
        settings.adapter = nil
        let weights = try TrainingWeights(model)
        guard weights.width <= 8192, weights.vocabulary <= 300000 else { throw TrainingWeights.unsupported }
        guard let base = try await ProfileFiles.capture(settings) else { throw ProfileFiles.Failure.incomplete }
        let prepared = try await features(training, valid, settings: settings, weights: weights, output: output)
        let examples = prepared.train
        let evaluation = prepared.valid
        let layers = prepared.layers
        let scales = prepared.scales
        var chosen = Set(examples.labels)
        for i in 0..<min(256, weights.vocabulary) { chosen.insert(i * weights.vocabulary / min(256, weights.vocabulary)) }
        let ids = chosen.sorted()
        var fit = OutputLoRA(width: weights.width, vocabulary: weights.vocabulary, rank: rank, classes: ids)
        let samples = try fit.samples(examples, rows: weights.rows(ids))
        let validationIDs = ids + Set(evaluation.labels).subtracting(chosen).sorted()
        var evaluator = OutputLoRA(width: weights.width, vocabulary: weights.vocabulary, rank: rank, classes: validationIDs)
        let validationRows = try weights.rows(validationIDs)
        let holdout = try evaluator.samples(evaluation, rows: validationRows)
        let beforeOutput = try evaluator.step(holdout, range: holdout.labels.indices, rate: 0)
        var initialLoss = beforeOutput
        if let original = prepared.original {
            guard original.labels == evaluation.labels else { throw TrainingWeights.unsupported }
            let baseline = try evaluator.samples(original, rows: validationRows)
            initialLoss = try evaluator.step(baseline, range: baseline.labels.indices, rate: 0)
        }
        var best = fit
        await output(String(localized: "Initial validation loss: \(initialLoss.formatted())") + "\n")
        if !layers.isEmpty {
            await output(String(localized: "Validation loss after attention: \(beforeOutput.formatted())") + "\n")
        }
        // The fitted attention adapter is already usable before the first output update.
        var loss = layers.isEmpty ? Float.infinity : beforeOutput
        var selectedStep = 0
        let size = min(16, samples.labels.count)
        var cursor = 0
        for step in 1...iterations {
            try Task.checkCancellation()
            let end = min(cursor + size, samples.labels.count)
            let current = try fit.step(samples, range: cursor..<end, rate: 0.015)
            cursor = end == samples.labels.count ? 0 : end
            if step == 1 || step == iterations || step.isMultiple(of: max(1, iterations / 10)) {
                evaluator.a = fit.a
                evaluator.b.replaceSubrange(0..<fit.b.count, with: fit.b)
                let score = try evaluator.step(holdout, range: holdout.labels.indices, rate: 0)
                if score < loss { best = fit; loss = score; selectedStep = step }
                await output("\(step)/\(iterations) · train \(current.formatted()) · valid \(score.formatted())\n")
            }
        }
        try Task.checkCancellation()
        let id = UUID().uuidString
        let stage = parent.appending(path: ".training-\(id)")
        let folder = parent.appending(path: "LoRA-\(id)")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let result = stage.appending(path: "adapter.gguf")
        try best.write(to: result, architecture: weights.architecture, internalLayers: layers)
        try GGUFAdapter.validate(result, model: settings.model)
        settings.adapter = result.path
        guard let final = try await ProfileFiles.capture(settings), final.weights == base.weights,
              let fingerprint = final.adapter else { throw ProfileFiles.Failure.changed }
        let receipt = Receipt(created: Date(), build: LlamaInstaller.installed()?.tag, trainer: depth == .gradient ? "attention-spsa-v1" : layers.isEmpty ? "output-lora-v1" : "attention-output-lora-v1",
                              depth: depth.rawValue, attentionScales: scales, attentionLayers: layers.map(\.name),
                              gradientTrace: prepared.trace,
                              attentionValidationLoss: layers.isEmpty ? nil : beforeOutput,
                              initialLoss: initialLoss, validationLoss: loss, selectedStep: selectedStep,
                              iterations: iterations, rank: rank, train: digest(train), validation: digest(validation),
                              weights: base.weights.map(\.digest), adapter: fingerprint.digest)
        try JSONEncoder().encode(receipt).write(to: stage.appending(path: "adapter.gguf.training.json"))
        try Task.checkCancellation()
        try fm.moveItem(at: stage, to: folder)
        await output(String(localized: "Saved step \(selectedStep) with validation loss \(loss.formatted()).") + "\n")
        if loss >= initialLoss {
            await output(String(localized: "Validation did not improve. Compare answers before enabling the adapter.") + "\n")
        }
        return folder.appending(path: "adapter.gguf")
    }

    public static func verifyBinding(_ settings: EngineSettings) async throws {
        guard let path = settings.adapter else { return }
        let file = URL(filePath: path + ".training.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let receipt = try JSONDecoder().decode(Receipt.self, from: handle.read(upToCount: 1_048_576) ?? Data())
        guard let files = try await ProfileFiles.capture(settings), files.weights.map(\.digest) == receipt.weights,
              files.adapter?.digest == receipt.adapter else {
            throw EngineError(String(localized: "The adapter or base weights differ from the training record."))
        }
    }
}
