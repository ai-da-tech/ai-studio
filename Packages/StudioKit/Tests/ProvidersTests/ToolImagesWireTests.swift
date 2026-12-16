import AgentKit
import Foundation
import Testing
@testable import Providers

/// Each API gets a tool result's pictures as it takes them.
@Suite struct ToolImagesWireTests {
    let picture = ImagePart(mediaType: "image/png", data: Data([1, 2, 3]))
    var turn: ModelMessage {
        ModelMessage(role: .tool, parts: [.toolResult(callID: "c1", result: ToolResult("The window.", images: [picture]))])
    }

    @Test func claudeTakesThemInTheResult() {
        let block = AnthropicBackend.block(turn.parts[0])
        let content = block?["content"]?.arrayValue ?? []
        #expect(content.count == 2)
        #expect(content[0]["type"]?.stringValue == "text" && content[0]["text"]?.stringValue == "The window.")
        #expect(content[1]["type"]?.stringValue == "image")
        #expect(content[1]["source"]?["data"]?.stringValue == Data([1, 2, 3]).base64EncodedString())
        // Without pictures, as before: the text alone.
        let plain = AnthropicBackend.block(.toolResult(callID: "c1", result: ToolResult("text")))
        #expect(plain?["content"]?.stringValue == "text")
        #expect(AnthropicBackend(apiKey: "").seesImages)
    }

    @Test func responsesTakeThemAfterTheOutputs() {
        let items = OpenAIResponsesBackend.items(turn)
        #expect(items.count == 2)
        #expect(items[0]["type"]?.stringValue == "function_call_output" && items[0]["output"]?.stringValue == "The window.")
        #expect(items[1]["role"]?.stringValue == "user")
        #expect(items[1]["content"]?.arrayValue?.last?["image_url"]?.stringValue == picture.dataURL)
        #expect(OpenAIResponsesBackend.items(ModelMessage(role: .tool, parts: [.toolResult(callID: "c", result: ToolResult("t"))])).count == 1)
    }

    @Test func chatCompletionsTakeThemAfterTheToolMessages() {
        let messages = OpenAICompatibleBackend.messages(turn)
        #expect(messages.count == 2)
        #expect(messages[0]["role"]?.stringValue == "tool")
        #expect(messages[1]["role"]?.stringValue == "user")
        #expect(messages[1]["content"]?.arrayValue?.last?["image_url"]?["url"]?.stringValue == picture.dataURL)
        #expect(OpenAICompatibleBackend(server: .openRouter).seesImages)
        #expect(!OpenAICompatibleBackend(server: .deepSeek).seesImages)
    }
}
