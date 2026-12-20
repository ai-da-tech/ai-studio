import Foundation
@testable import LocalInference
import Testing

@Suite struct ModelResourcesTests {
    @Test func groupedKeysAndBudget() throws {
        var data = Data("GGUF".utf8)
        func add<T: FixedWidthInteger>(_ x: T) { withUnsafeBytes(of: x.littleEndian) { data.append(contentsOf: $0) } }
        func string(_ s: String) { add(UInt64(s.utf8.count)); data.append(contentsOf: s.utf8) }
        add(UInt32(3)); add(UInt64(1)); add(UInt64(6))
        string("general.architecture"); add(UInt32(8)); string("llama")
        for (key, value) in [("context_length", 65536), ("block_count", 32), ("embedding_length", 4096),
                             ("attention.head_count", 32), ("attention.head_count_kv", 8)] {
            string("llama." + key); add(UInt32(4)); add(UInt32(value))
        }
        var reader = GGUFAdapter.Reader(data: data)
        let fields = try reader.resourceFields()
        #expect(fields.stride == 131072)
        let plan = ModelResources(weights: 10 << 30, freeDisk: nil, physicalMemory: 16 << 30,
                                  trainedContext: fields.context, bytesPerToken: fields.stride)
        #expect(plan.suggestedContext == 16384)
        #expect(plan.cache(Int.max) == nil)
        #expect(plan.cache(-1) == nil)
        #expect(ModelResources(weights: 1, freeDisk: nil, physicalMemory: 1024, trainedContext: nil, bytesPerToken: nil).suggestedContext == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LLAMA_MODEL"] != nil))
    func inspectInstalledModel() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["STUDIO_LLAMA_MODEL"])
        let info = try await ModelResources.inspect(model: path, adapter: nil)
        #expect(info.weights > 0)
        print("Weights", info.weights, "KV bytes/token", info.bytesPerToken ?? 0, "suggested", info.suggestedContext ?? 0)
    }
}
