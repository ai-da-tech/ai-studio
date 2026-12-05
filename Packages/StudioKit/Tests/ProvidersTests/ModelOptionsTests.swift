import AgentKit
import Foundation
import Testing
@testable import Providers

@Suite struct ModelOptionsTests {
    private func request(_ model: String, effort: String?) -> ModelRequest {
        ModelRequest(model: model, system: "", messages: [.user("Hi")], tools: [], maxTokens: 100, effort: effort)
    }

    @Test func effortGoesWhereEachAPIReadsIt() {
        #expect(AnthropicBackend.body(for: request("claude-opus-5-5", effort: "xhigh"))["output_config"] == .object(["effort": .string("xhigh")]))
        #expect(AnthropicBackend.body(for: request("claude-opus-5-5", effort: nil))["output_config"] == nil)
        #expect(OpenAICompatibleBackend.body(for: request("deepseek-v4-pro", effort: "max"), outputLimitField: .maxTokens)["reasoning_effort"] == .string("max"))
        #expect(OpenAICompatibleBackend.body(for: request("gpt-6.2-sol", effort: ""), outputLimitField: .maxTokens)["reasoning_effort"] == nil)
    }

    @Test func openAIStyleListsGiveIDsAndWhatOpenRouterAdds() throws {
        let list = try JSONValue(json: Data(#"""
        {"object":"list","data":[
          {"id":"models/gemini-flash-latest","object":"model"},
          {"id":"anthropic/claude-opus-5-5","name":"Anthropic: Claude Opus 5.5","context_length":1000000},
          {"id":""}
        ]}
        """#.utf8))
        #expect(ModelCatalog.openAIModels(list) == [
            ModelChoice(id: "anthropic/claude-opus-5-5", name: "Anthropic: Claude Opus 5.5", context: 1_000_000),
            ModelChoice(id: "gemini-flash-latest"),
        ])
    }

    @Test func claudesListGivesItsWindowAndEfforts() throws {
        let page = try JSONValue(json: Data(#"""
        {"data":[
          {"id":"claude-opus-5-5","display_name":"Claude Opus 5.5","max_input_tokens":1000000,"max_tokens":128000,
           "capabilities":{"effort":{"supported":true,"low":{"supported":true},"medium":{"supported":true},"high":{"supported":true},"xhigh":{"supported":true},"max":{"supported":true}}}},
          {"id":"claude-haiku-4-5","display_name":"Claude Haiku 4.5","max_input_tokens":200000,
           "capabilities":{"effort":{"supported":false,"low":{"supported":false}}}}
        ],"has_more":false}
        """#.utf8))
        let models = ModelCatalog.anthropicModels(page)
        #expect(models[0] == ModelChoice(id: "claude-opus-5-5", name: "Claude Opus 5.5", context: 1_000_000, efforts: ["low", "medium", "high", "xhigh", "max"]))
        #expect(models[1].efforts == [])
    }
}
