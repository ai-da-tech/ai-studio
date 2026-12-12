import AgentKit
import Foundation
import Testing
@testable import Providers

@Suite struct OpenAIResponsesTests {
    private func feed(_ lines: [String]) throws -> [ModelEvent] {
        var decoder = ResponsesStreamDecoder()
        return try lines.flatMap { try decoder.consume(ServerSentEvent(name: nil, data: $0)) }
    }

    @Test func aTurnKeepsItsReasoningBeforeTheCallItLedTo() throws {
        let reasoning = #"{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"Look first."}],"encrypted_content":"gAAA"}"#
        let events = try feed([
            #"{"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"rs_1"}}"#,
            #"{"type":"response.reasoning_summary_text.delta","item_id":"rs_1","output_index":0,"delta":"Look first."}"#,
            #"{"type":"response.output_item.done","output_index":0,"item":\#(reasoning)}"#,
            #"{"type":"response.output_item.added","output_index":1,"item":{"type":"message","id":"m_1","role":"assistant","content":[]}}"#,
            #"{"type":"response.output_text.delta","item_id":"m_1","output_index":1,"delta":"Reading."}"#,
            #"{"type":"response.output_item.done","output_index":1,"item":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Reading."}]}}"#,
            #"{"type":"response.output_item.added","output_index":2,"item":{"type":"function_call","call_id":"call_1","name":"read_file","arguments":""}}"#,
            #"{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":2,"delta":"{\"path\":"}"#,
            #"{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":2,"delta":"\"a.txt\"}"}"#,
            #"{"type":"response.output_item.done","output_index":2,"item":{"type":"function_call","call_id":"call_1","name":"read_file","arguments":"{\"path\":\"a.txt\"}"}}"#,
            #"{"type":"response.completed","response":{"usage":{"input_tokens":1200,"input_tokens_details":{"cached_tokens":1024},"output_tokens":80}}}"#,
        ])
        #expect(events.prefix(3) == [.thinking("Look first."), .text("Reading."), .toolCall(id: "call_1", name: "read_file", inputSoFar: 0)])
        guard case .finished(let turn) = events.last else { Issue.record("no turn"); return }
        #expect(turn.stopReason == .toolUse)
        #expect(turn.usage == TokenUsage(input: 1200, output: 80, cached: 1024))
        let item = try JSONValue(json: Data(reasoning.utf8))
        #expect(turn.parts == [
            .opaque(provider: OpenAIResponsesBackend.provider, block: item),
            .text("Reading."),
            .toolCall(ToolCall(id: "call_1", name: "read_file", arguments: .object(["path": .string("a.txt")]))),
        ])

        // The next request sends the reasoning back as it came, before the call and its output.
        let input = OpenAIResponsesBackend.body(for: ModelRequest(
            model: "gpt-5", system: "S",
            messages: [.user("Read a.txt"), ModelMessage(role: .assistant, parts: turn.parts),
                       ModelMessage(role: .tool, parts: [.toolResult(callID: "call_1", result: ToolResult("hello"))])],
            tools: [], maxTokens: 1000))["input"]?.arrayValue ?? []
        #expect(input.count == 5)
        #expect(input[1] == item)
        #expect(input[2]["role"]?.stringValue == "assistant" && input[2]["content"]?.stringValue == "Reading.")
        #expect(input[3]["type"]?.stringValue == "function_call" && input[3]["call_id"]?.stringValue == "call_1")
        #expect(input[4]["type"]?.stringValue == "function_call_output" && input[4]["output"]?.stringValue == "hello")
    }

    @Test func otherProvidersReasoningStaysOut() {
        let message = ModelMessage(role: .assistant, parts: [
            .opaque(provider: "anthropic", block: .object(["type": .string("thinking")])),
            .opaque(provider: MessagePart.reasoningProvider, block: .object(["text": .string("x")])),
            .text("Done."),
        ])
        let items = OpenAIResponsesBackend.items(message)
        #expect(items.count == 1 && items.first?["content"]?.stringValue == "Done.")
    }

    @Test func onlyReasoningModelsAskForReasoning() {
        let request = ModelRequest(model: "gpt-5", system: "S", messages: [.user("hi")],
                                   tools: [ToolSpec(name: "read_file", description: "Reads a file.", risk: .read)],
                                   maxTokens: 1000, effort: "high")
        let body = OpenAIResponsesBackend.body(for: request)
        #expect(body["reasoning"]?["effort"]?.stringValue == "high")
        #expect(body["include"]?.arrayValue?.first?.stringValue == "reasoning.encrypted_content")
        #expect(body["store"] == .bool(false))
        #expect(body["instructions"]?.stringValue == "S")
        #expect(body["prompt_cache_key"]?.stringValue?.hasPrefix("ai-studio-") == true)
        #expect(body["tools"]?.arrayValue?.first?["name"]?.stringValue == "read_file")
        #expect(body["tools"]?.arrayValue?.first?["function"] == nil)

        let plain = OpenAIResponsesBackend.body(for: ModelRequest(model: "gpt-4.1", system: "", messages: [.user("hi")], tools: [],
                                                                  maxTokens: 1, effort: "high"))
        #expect(plain["reasoning"] == nil && plain["include"] == nil && plain["instructions"] == nil)
        #expect(plain["max_output_tokens"]?.intValue == 16)
    }

    @Test func aTurnCutShortEndsAtTheOutputLimit() throws {
        let events = try feed([
            #"{"type":"response.output_text.delta","output_index":0,"delta":"Partial"}"#,
            #"{"type":"response.output_item.done","output_index":0,"item":{"type":"message","content":[{"type":"output_text","text":"Partial"}]}}"#,
            #"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#,
        ])
        guard case .finished(let turn) = events.last else { Issue.record("no turn"); return }
        #expect(turn.stopReason == .maxTokens && turn.parts == [.text("Partial")])
    }

    @Test func errorsComeAsProviderErrorsAndRateLimitsPass() {
        #expect(throws: ProviderError.self) {
            try feed([#"{"type":"error","code":"rate_limit_exceeded","message":"Slow down"}"#])
        }
        do {
            _ = try feed([#"{"type":"response.failed","response":{"error":{"code":"server_error","message":"Oops"}}}"#])
            Issue.record("no error")
        } catch let error as ProviderError {
            #expect(error.isTransient)
        } catch {
            Issue.record("\(error)")
        }
        #expect(ProviderError.api(type: "rate_limit_exceeded", message: "").isTransient)
        #expect(!ProviderError.api(type: "invalid_prompt", message: "").isTransient)
    }

    @Test func brokenToolArgumentsAreAnError() {
        #expect(throws: ProviderError.self) {
            try feed([
                #"{"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"c","name":"x","arguments":"{oops"}}"#,
                #"{"type":"response.completed","response":{}}"#,
            ])
        }
    }

    @Test func aCallCutOffByTheOutputLimitIsReportedSoItIsAskedAgain() throws {
        let events = try feed([
            #"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"c1","name":"write_file","arguments":""}}"#,
            #"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"path\":\"a.txt\",\"content\":\"lo"}"#,
            #"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#,
        ])
        guard case .finished(let turn) = events.last else { Issue.record("no turn"); return }
        #expect(turn.stopReason == .maxTokens)
        #expect(turn.toolCalls == [ToolCall(id: "c1", name: "write_file", arguments: .object([:]))])
    }

    @Test func aRefusalIsShownAndEndsTheTurnRefused() throws {
        let events = try feed([
            #"{"type":"response.refusal.delta","output_index":0,"content_index":0,"delta":"I can't help with that."}"#,
            #"{"type":"response.output_item.done","output_index":0,"item":{"type":"message","content":[{"type":"refusal","refusal":"I can't help with that."}]}}"#,
            #"{"type":"response.completed","response":{}}"#,
        ])
        guard case .finished(let turn) = events.last else { Issue.record("no turn"); return }
        #expect(events.first == .text("I can't help with that."))
        #expect(turn.stopReason == .refusal && turn.parts == [.text("I can't help with that.")])
    }

    @Test func reasoningGoesOnlyWithWhatItLedToAndOnlyToAModelThatReasons() {
        let thought = JSONValue.object(["type": .string("reasoning"), "id": .string("rs_1")])
        let led = ModelMessage(role: .assistant, parts: [
            .opaque(provider: OpenAIResponsesBackend.provider, block: thought), .text("Hi."),
        ])
        #expect(OpenAIResponsesBackend.items(led).count == 2)
        #expect(OpenAIResponsesBackend.items(led, reasoning: false).count == 1)
        // Cut off while thinking: nothing followed, so it stays out.
        let alone = ModelMessage(role: .assistant, parts: [.opaque(provider: OpenAIResponsesBackend.provider, block: thought)])
        #expect(OpenAIResponsesBackend.items(alone).isEmpty)
        // An empty question is still a string, not an empty list.
        #expect(OpenAIResponsesBackend.items(ModelMessage(role: .user, parts: [])).first?["content"] == .string(""))
    }

    @Test func whichModelsReasonAndHowLittle() {
        #expect(OpenAIResponsesBackend.reasons("gpt-6.2-sol") && OpenAIResponsesBackend.reasons("o3") && OpenAIResponsesBackend.reasons("gpt-5-mini"))
        #expect(!OpenAIResponsesBackend.reasons("gpt-5-chat-latest") && !OpenAIResponsesBackend.reasons("gpt-4.1") && !OpenAIResponsesBackend.reasons("chatgpt-4o-latest"))
        #expect(OpenAIResponsesBackend.leastEffort(for: "gpt-5-mini") == "minimal")
        #expect(OpenAIResponsesBackend.leastEffort(for: "gpt-5.1-mini") == "none")
        #expect(OpenAIResponsesBackend.leastEffort(for: "o4-mini") == "low")
        #expect(OpenAIResponsesBackend.leastEffort(for: "gpt-4.1-mini") == nil)
        #expect(OpenAIResponsesBackend.leastEffort(for: "gpt-5.1-codex-mini") == "low")
        #expect(OpenAIResponsesBackend.leastEffort(for: "gpt-5-pro") == nil)
        #expect(!OpenAIResponsesBackend.reasons("ft:gpt-4.1-mini:acme::abc123"))
        #expect(OpenAIResponsesBackend.reasons("ft:o4-mini:acme::abc123"))
        let tool = OpenAIResponsesBackend.body(for: ModelRequest(model: "gpt-5", system: "", messages: [], tools: [
            ToolSpec(name: "read_file", description: "Reads.", risk: .read)], maxTokens: 100))["tools"]?.arrayValue?.first
        #expect(tool?["strict"] == .bool(false))
    }
}
