import Foundation
@testable import LocalInference
import Testing

struct BlockTrainingTests {
    static let row = #"{"messages":[{"role":"user","content":"Hello"},{"role":"assistant","content":"World"}]}"#

    @Test func textPreservesTurns() throws {
        #expect(try BlockTraining.corpus(Self.row) == "user: Hello\nassistant: World")
        #expect(throws: (any Error).self) { try BlockTraining.corpus(Self.row.replacingOccurrences(of: "assistant", with: "user")) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_F32_MODEL"] != nil))
    func trainBlocks() async throws {
        let env = ProcessInfo.processInfo.environment
        let model = URL(fileURLWithPath: try #require(env["STUDIO_F32_MODEL"]))
        let helper = URL(fileURLWithPath: try #require(env["STUDIO_TRAINER"]))
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let prior = try Data(contentsOf: model)
        let training = Array(repeating: Self.row, count: 40).joined(separator: "\n")
        // A failed process must release the engine and discard the partial output before retry.
        await #expect(throws: EngineError.self) {
            _ = try await BlockTraining.run(URL(fileURLWithPath: "/usr/bin/false"), model: model,
                train: training, destination: folder, epochs: 1) { _ in }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        let result = try await BlockTraining.run(helper, model: model, train: training,
            destination: folder, epochs: 1) { _ in }
        #expect(try Data(contentsOf: model) == prior)
        #expect(try TrainingWeights(result).rows([0,1]) != TrainingWeights(model).rows([0,1]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
    }
}
