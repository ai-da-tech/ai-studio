import Foundation
import Store
@testable import LocalInference
import Testing

@Suite struct TrainingTests {
    @Test func binary16Weights() {
        #expect(TrainingWeights.binary16(0x8000).bitPattern == 0x80000000)
        #expect(TrainingWeights.binary16(1) == 0x1p-24)
        #expect(TrainingWeights.binary16(0x0400) == 0x1p-14)
        #expect(TrainingWeights.binary16(0x3800) == 0.5)
        #expect(TrainingWeights.binary16(0xfbff) == -65504)
        #expect(TrainingWeights.binary16(0x7c00) == .infinity)
        #expect(TrainingWeights.binary16(0xfc00) == -.infinity)
        #expect(TrainingWeights.binary16(0x7e00).isNaN)
        #if arch(arm64)
        for bits in UInt16.min...UInt16.max {
            let expected = Float(Float16(bitPattern: bits))
            let actual = TrainingWeights.binary16(bits)
            if expected.isNaN ? !actual.isNaN : expected.bitPattern != actual.bitPattern {
                Issue.record("Incorrect binary16 conversion for \(bits)")
                break
            }
        }
        #endif
    }

    @Test func quantizedOutputRows() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".gguf")
        defer { try? FileManager.default.removeItem(at: path) }
        for kind in [2, 3, 8, 12, 13, 14] {
            var bytes = Data("GGUF".utf8)
            func append<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { bytes.append(contentsOf: $0) } }
            func string(_ s: String) { append(UInt64(s.utf8.count)); bytes.append(contentsOf: s.utf8) }
            append(UInt32(3))
            append(UInt64(1))
            append(UInt64(1))
            string("general.architecture")
            append(UInt32(8))
            string("test")
            string("output.weight")
            append(UInt32(2))
            append(UInt64(kind <= 8 ? 32 : 256))
            append(UInt64(2))
            append(UInt32(kind))
            append(UInt64(0))
            while !bytes.count.isMultiple(of: 32) { bytes.append(0) }
            for _ in 0..<2 {
                if kind == 2 || kind == 3 {
                    append(UInt16(0x3800))
                    if kind == 3 { append(UInt16(0xbc00)) }
                    bytes.append(Data(repeating: 0xf1, count: 16))
                } else if kind == 12 || kind == 13 {
                    append(UInt16(0x3800))
                    append(UInt16(0x3c00))
                    bytes.append(contentsOf: [0x41,2,3,4,0x82,3,4,5,0x32,0x43,0x54,0x65])
                    if kind == 13 { bytes.append(Data(repeating: 0x81, count: 32)) }
                    bytes.append(Data(repeating: 0x21, count: 128))
                } else if kind == 8 {
                    append(UInt16(0x3800))
                    bytes.append(Data(repeating: 254, count: 32))
                } else {
                    bytes.append(Data(repeating: 0x21, count: 128))
                    bytes.append(Data(repeating: 0b11100100, count: 64))
                    bytes.append(Data(repeating: 2, count: 16))
                    append(UInt16(0x3800))
                }
            }
            try bytes.write(to: path, options: .atomic)
            let weights = try TrainingWeights(path)
            let row = try weights.rows([1])
            if kind == 2 { #expect(row[0] == -3.5 && row[31] == 3.5) }
            else if kind == 3 { #expect(row[0] == -0.5 && row[31] == 6.5) }
            else if kind == 12 || kind == 13 {
                #expect(row[0] == (kind == 12 ? -1.5 : 6.5))
                #expect(row[32] == -1)
                #expect(row[128] == -26)
                #expect(row[255] == (kind == 12 ? -1 : 39))
            }
            else if kind == 8 { #expect(row == [Float](repeating: -1, count: 32)) }
            else {
                #expect([row[0], row[32], row[64], row[96], row[255]] == [-31, -15, 2, 18, 18])
            }
            #expect(throws: EngineError.self) { try weights.rows([2]) }
            try bytes.dropLast().write(to: path, options: .atomic)
            #expect(throws: EngineError.self) { try TrainingWeights(path) }
        }
    }

    @Test func packedAttentionPreservesSignedDirections() throws {
        let layers = [TrainingWeights.Attention(block: 3, input: 7, output: 5),
                      TrainingWeights.Attention(block: 2, input: 9, output: 5)]
        let fit = try AttentionTraining(projections: layers, rank: 8)
        let scales: [Float] = [1, 0, -1, 1, 0, -1, 0, 0]
        let packed = fit.packed(scales: scales, rank: 8)
        #expect(packed.map(\.name) == layers.map(\.name))
        for (i, layer) in layers.enumerated() {
            for row in 0..<layer.output {
                for col in 0..<layer.input {
                    var expected: Float = 0
                    var actual: Float = 0
                    for j in (i * 4)..<(i * 4 + 4) {
                        let pair = fit.directions[j]
                        expected += scales[j] * pair.a[col] * pair.b[row]
                    }
                    for j in 0..<8 { actual += packed[i].a[j * layer.input + col] * packed[i].b[row * 8 + j] }
                    #expect(abs(expected - actual) < 0.000001)
                }
            }
        }
        #expect(fit.packed(scales: Array(repeating: 0, count: 8), rank: 8).isEmpty)
        #expect(throws: EngineError.self) { try AttentionTraining(projections: [], rank: 4) }
    }

    @Test func groupedAttentionCoversOddLayerCountsAndPreservesScales() throws {
        let layers = (0..<5).map { TrainingWeights.Attention(block: 4 - $0, input: 5 + $0, output: 7) }
        let fit = try AttentionTraining(projections: layers, rank: 4, all: true)
        let probes = fit.probes
        #expect(probes.count == 8)
        #expect(probes[0].map(\.name) == layers.prefix(3).map(\.name))
        #expect(probes[4].map(\.name) == layers.suffix(2).map(\.name))
        let scales: [Float] = [1, -1, 0, 0, 0, 0, -1, 1]
        let result = fit.packed(scales: scales, rank: 4)
        #expect(result.map(\.name) == layers.map(\.name))
        for (index, pair) in result.enumerated() {
            for j in 0..<4 {
                let probe = (index / 3) * 4 + j
                let direction = probes[probe][index % 3]
                let width = direction.a.count
                #expect(Array(pair.a[j * width..<(j + 1) * width]) == direction.a)
                for row in 0..<7 { #expect(pair.b[row * 4 + j] == direction.b[row] * scales[probe]) }
            }
        }
        let partial = fit.packed(scales: [0, 0, 0, 0, 1, 0, 0, 0], rank: 4)
        #expect(partial.map(\.name) == layers.suffix(2).map(\.name))
        #expect(throws: EngineError.self) { try AttentionTraining(projections: layers + [layers[0]], rank: 4, all: true) }
    }

    @Test func gradientTraceKeepsEarliestImprovement() throws {
        var trace = AttentionGradient.Trace(baseline: 1)
        #expect(try !trace.record(2))
        #expect(trace.selectedStep == 0)
        #expect(try trace.record(0.7))
        #expect(try !trace.record(0.7))
        #expect(try !trace.record(0.9))
        #expect(throws: EngineError.self) { try trace.record(.infinity) }
        let decoded = try JSONDecoder().decode(AttentionGradient.Trace.self, from: JSONEncoder().encode(trace))
        #expect(decoded.selectedStep == 2 && decoded.losses == [2, 0.7, 0.7, 0.9])
    }

    @Test func symmetricPerturbationUpdatesBothFactors() throws {
        let start = [LoRAPair(name: "test", a: [Float](repeating: 1, count: 8), b: [Float](repeating: 0, count: 12))]
        let plus = AttentionGradient.shifted(start, seed: 12, by: 0.25)
        let minus = AttentionGradient.shifted(start, seed: 12, by: -0.25)
        for (x, y) in zip(plus[0].a, minus[0].a) { #expect(abs(x + y - 2) < 0.00001) }
        for (x, y) in zip(plus[0].b, minus[0].b) { #expect(x == -y) }
        let delta = try AttentionGradient.update(plus: 1, minus: 2, radius: 0.25, step: 1)
        #expect(delta > 0)
        let next = AttentionGradient.shifted(start, seed: 12, by: delta)
        #expect(next[0].a != start[0].a && next[0].b != start[0].b)
        #expect(try AttentionGradient.update(plus: 2, minus: 1, radius: 0.25, step: 1) == -delta)
        #expect(throws: EngineError.self) { try AttentionGradient.update(plus: .nan, minus: 0, radius: 0.25, step: 1) }
    }

    @Test func nonSquareProducts() {
        let x: [Float] = [1, 2, 3, 4, 5, 6]
        let transposed: [Float] = [1, 4, 2, 5, 3, 6]
        #expect(OutputLoRA.product(x, x, 2, 2, 3, transposeY: true) == [14, 32, 32, 77])
        #expect(OutputLoRA.product(transposed, transposed, 2, 2, 3, transposeX: true) == [14, 32, 32, 77])
    }

    @Test func outputLossFalls() throws {
        var fit = OutputLoRA(width: 4, vocabulary: 2, rank: 4, classes: [0, 1])
        let data = OutputLoRA.Samples(x: [1,2,3,4,-1,-2,-3,-4], logits: [0,0,0,0], labels: [0,1])
        let initial = try fit.step(data, range: 0..<2, rate: 0)
        for _ in 0..<60 { _ = try fit.step(data, range: 0..<2, rate: 0.015) }
        let final = try fit.step(data, range: 0..<2, rate: 0)
        #expect(final < initial / 2)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_TRAIN_LIVE"] == "1"))
    @MainActor func trainAndLoad() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["STUDIO_LLAMA_MODEL"])
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root); LocalEngine.llama.stop() }
        let mode = ProcessInfo.processInfo.environment["STUDIO_ATTENTION"]
        let training = AdapterTraining(model: URL(filePath: path), iterations: 10, rank: 4,
                                       depth: mode == "all" ? .allSupported : mode == "1" ? .lastTwo : .output)
        let train = #"{"messages":[{"role":"user","content":"Name a fruit."},{"role":"assistant","content":"A yellow pear."}]}"#
        let valid = #"{"messages":[{"role":"user","content":"Give one example of a fruit."},{"role":"assistant","content":"A yellow pear."}]}"#
        let file = try await training.run(train: train, validation: valid, in: root) { text in print(text) }
        if training.attention {
            let receipt = try JSONDecoder().decode(AdapterTraining.Receipt.self, from: Data(contentsOf: URL(filePath: file.path + ".training.json")))
            #expect(receipt.attentionLayers?.isEmpty == false)
            #expect(receipt.depth == training.depth.rawValue)
            if mode == "all" { #expect((receipt.attentionLayers?.count ?? 0) > 2) }
            print("Fitted layers", receipt.attentionLayers ?? [])
        }
        var settings = EngineSettings(model: path, contextLength: 1024)
        settings.adapter = file.path
        _ = try await LocalEngine.llama.endpoint(for: settings)
        let check = try await ModelCheck.run(LocalEngineBackend(settings: settings), model: path)
        #expect(!check.sample.isEmpty)
        var profile = CheckedProfile(settings: settings, idleMinutes: 10, sampling: Sampling.stored(model: path),
                                     build: try #require(LlamaInstaller.installed()?.tag), callsTools: check.callsTools)
        profile.files = try await ProfileFiles.capture(settings)
        let saved = try await profile.backup(in: root)
        let opened = try await CheckedProfile.openBackup(in: URL(filePath: saved.settings.model).deletingLastPathComponent())
        #expect(opened.matches(saved))
        #expect(opened.settings.model != path)
        #expect(opened.settings.adapter != file.path)
        _ = try await LocalEngine.llama.endpoint(for: opened.settings, reload: true)
        let restored = try await ModelCheck.run(LocalEngineBackend(settings: opened.settings, sampling: opened.sampling),
                                                model: opened.settings.model)
        #expect(opened.accepts(restored))
        settings.adapter = nil
        _ = try await LocalEngine.llama.endpoint(for: settings)
        #expect(LocalEngine.llama.settings?.adapter == nil)
        let baseline = try await ModelCheck.run(LocalEngineBackend(settings: settings), model: path)
        #expect(!baseline.sample.isEmpty)
        let test = #"{"messages":[{"role":"user","content":"Write a Swift function that returns the larger of two Int arguments."},{"role":"assistant","content":"func larger(_ a: Int, _ b: Int) -> Int { max(a,b) }"}]}"#
        for (name, split) in zip(ProjectDataset.names, [train, valid, test]) {
            try split.write(to: root.appending(path: name), atomically: true, encoding: .utf8)
        }
        let dataset = try ProjectDataset.open(in: root)
        let comparison = try await AdapterEvaluation.run(model: URL(filePath: path), adapter: file, dataset: dataset) { _, _ in }
        let pair = try #require(comparison.pairs.first)
        #expect(!pair.first.text.isEmpty && !pair.second.text.isEmpty)
        #expect(pair.prompt.hasPrefix("Write a Swift function"))
        #expect(LocalEngine.llama.settings == settings)
        let report = try comparison.report(votes: [0: .first])
        #expect(!String(decoding: report, as: UTF8.self).contains("Write a Swift function"))
        try (train + "\n").write(to: root.appending(path: "train.jsonl"), atomically: true, encoding: .utf8)
        let changed = try ProjectDataset.open(in: root)
        await #expect(throws: EngineError.self) {
            try await AdapterEvaluation.run(model: URL(filePath: path), adapter: file, dataset: changed) { _, _ in }
        }
    }
}
