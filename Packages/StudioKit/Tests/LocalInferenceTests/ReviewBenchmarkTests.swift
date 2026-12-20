import Foundation
@testable import LocalInference
import Store
import Testing

@Suite struct ReviewBenchmarkTests {
    static func dataset(_ name: String = "swift-review") throws -> ProjectDataset {
        let root = (0..<5).reduce(URL(filePath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        return try ProjectDataset.open(in: root.appending(path: "docs/examples/\(name)"))
    }

    @Test func balancedReviewCases() throws {
        let project = try Self.dataset("studio-review")
        let generic = try Self.dataset()
        #expect(project.files.prefix(2) == generic.files.prefix(2))
        let cases = project.files[2].split(separator: "\n")
        #expect(cases.count == 12)
        #expect(cases.filter { $0.contains("\"BUG\"") }.count == 6)
        #expect(cases.filter { $0.contains("\"OK\"") }.count == 6)
        let rows = generic.files[2].split(separator: "\n")
        #expect(rows.count == 20)
        #expect(rows.filter { $0.contains("\"BUG\"") }.count == 10)
        #expect(rows.filter { $0.contains("\"OK\"") }.count == 10)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_REVIEW_LIVE"] == "1"))
    @MainActor func compareReviewCases() async throws {
        let model = URL(filePath: try #require(ProcessInfo.processInfo.environment["STUDIO_LLAMA_MODEL"]))
        let project = ProcessInfo.processInfo.environment["STUDIO_REVIEW_PROJECT"] == "1"
        let data = try Self.dataset(project ? "studio-review" : "swift-review")
        let count = project ? 12 : 20
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root); LocalEngine.llama.stop() }
        let training = AdapterTraining(model: model, iterations: 10, rank: 4, depth: ProcessInfo.processInfo.environment["STUDIO_ATTENTION"] == "gradient" ? .gradient : .allSupported)
        let file = try await training.run(train: data.files[0], validation: data.files[1], in: root) { print($0) }
        let record = try Data(contentsOf: URL(filePath: file.path + ".training.json"))
        let receipt = try JSONDecoder().decode(AdapterTraining.Receipt.self, from: record)
        if let before = receipt.attentionValidationLoss {
            let final = try #require(receipt.validationLoss)
            #expect(final <= before)
        }
        if training.depth == .gradient {
            let trace = try #require(receipt.gradientTrace)
            #expect(trace.losses.count == AttentionGradient.steps)
            #expect((trace.selectedStep == 0) == (receipt.attentionLayers?.isEmpty == true))
        }
        let run = try await AdapterEvaluation.run(model: model, adapter: file, dataset: data, directAnswers: true) { _, _ in }
        #expect(run.pairs.count == count)
        let scores = run.summary(votes: [:])
        for (name, performance) in [("base", scores.base), ("adapter", scores.adapted)] {
            let counts = try #require(performance.review)
            #expect(counts.hits + counts.correctClean == performance.exactMatches)
            #expect(counts.hits + counts.misses + counts.falseAlarms + counts.correctClean + counts.invalid == count)
            print(name, counts)
        }
    }
}
