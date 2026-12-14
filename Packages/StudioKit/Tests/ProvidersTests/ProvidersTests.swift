import AgentKit
import Foundation
import Testing
@testable import Providers

/// Feeds raw SSE text through the line parser and a decoder.
private func decode<Decoder>(_ text: String, with decoder: inout Decoder, _ consume: (inout Decoder, ServerSentEvent) throws -> [ModelEvent]) throws -> [ModelEvent] {
    var parser = SSELineParser()
    var events: [ModelEvent] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
        if let event = parser.consume(line) { events += try consume(&decoder, event) }
    }
    return events
}

private func turn(_ events: [ModelEvent]) -> ModelTurn? {
    if case .finished(let turn) = events.last { turn } else { nil }
}

private let tools = [ToolSpec(name: "read_file", description: "Reads a file.", risk: .read)]

@Suite struct SSELineParserTests {
    @Test func namedAndUnnamedEvents() {
        var parser = SSELineParser()
        #expect(parser.consume("event: ping") == nil)
        #expect(parser.consume("data: {}") == ServerSentEvent(name: "ping", data: "{}"))
        #expect(parser.consume(": comment") == nil)
        #expect(parser.consume("data:[DONE]") == ServerSentEvent(name: nil, data: "[DONE]"))
    }

    @Test func errorBodiesGiveTheirMessage() {
        #expect(ServerSentEvents.errorMessage(in: Data(#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#.utf8)) == "invalid x-api-key")
        #expect(ServerSentEvents.errorMessage(in: Data("Bad Gateway".utf8)) == "Bad Gateway")
    }
}

@Suite struct AnthropicTests {
    @Test func aToolTurnKeepsThinkingTextAndCallInOrder() throws {
        let stream = """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","content":[]}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig=="}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: content_block_start
        data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Let me "}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"look."}}

        event: content_block_start
        data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\\"path\\": \\"READ"}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"ME.md\\"}"}}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":40}}

        event: message_stop
        data: {"type":"message_stop"}
        """
        var decoder = AnthropicStreamDecoder()
        let events = try decode(stream, with: &decoder) { try $0.consume($1) }

        #expect(events.prefix(2) == [.text("Let me "), .text("look.")])
        let finished = try #require(turn(events))
        #expect(finished.stopReason == .toolUse)
        #expect(finished.parts == [
            .opaque(provider: "anthropic", block: .object(["type": .string("thinking"), "thinking": .string(""), "signature": .string("sig==")])),
            .text("Let me look."),
            .toolCall(ToolCall(id: "toolu_1", name: "read_file", arguments: .object(["path": .string("README.md")])))
        ])
    }

    @Test func aStreamedErrorThrows() {
        var decoder = AnthropicStreamDecoder()
        #expect(throws: ProviderError.api(type: "overloaded_error", message: "Overloaded")) {
            _ = try decoder.consume(ServerSentEvent(name: "error", data: #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#))
        }
    }

    @Test func blocksOfADeclinedAttemptAreDropped() {
        let thinking = MessagePart.opaque(provider: "anthropic", block: .object(["type": .string("thinking")]))
        let fallback = MessagePart.opaque(provider: "anthropic", block: .object(["type": .string("fallback")]))
        let call = MessagePart.toolCall(ToolCall(id: "1", name: "read_file"))
        let parts = AnthropicStreamDecoder.droppingDeclinedPartial([thinking, .text("Partial"), call, fallback, thinking, .text("Rest")])
        #expect(parts == [.text("Partial"), fallback, thinking, .text("Rest")])
    }

    @Test func requestBodyJoinsToolResultsWithTheNextUserTurn() {
        let thinking = JSONValue.object(["type": .string("thinking"), "thinking": .string(""), "signature": .string("s")])
        let call = ToolCall(id: "toolu_1", name: "read_file", arguments: .object(["path": .string("a")]))
        let request = ModelRequest(
            model: "claude-opus-5-5",
            system: "Be brief.",
            messages: [
                .user("Read a"),
                ModelMessage(role: .assistant, parts: [.opaque(provider: "anthropic", block: thinking), .opaque(provider: "openai", block: .null), .toolCall(call)]),
                ModelMessage(role: .tool, parts: [.toolResult(callID: "toolu_1", result: ToolResult("no such file", isError: true))]),
                .user("Try b")
            ],
            tools: tools,
            maxTokens: 64000
        )
        let body = AnthropicBackend.body(for: request)
        // The instructions, the opening question and the last message carry the prompt cache's marks, nothing else.
        let mark = JSONValue.object(["type": .string("ephemeral")])
        #expect(body["system"] == .array([.object(["type": .string("text"), "text": .string("Be brief."), "cache_control": mark])]))
        #expect(body["fallbacks"] == .string("default"))
        #expect(body["tools"]?.arrayValue?.first?["input_schema"] == .object(["type": .string("object")]))
        let messages = body["messages"]?.arrayValue ?? []
        #expect(messages.count == 3)
        #expect(messages[1]["content"] == .array([thinking, .object(["type": .string("tool_use"), "id": .string("toolu_1"), "name": .string("read_file"), "input": .object(["path": .string("a")])])]))
        #expect(messages[2]["content"] == .array([
            .object(["type": .string("tool_result"), "tool_use_id": .string("toolu_1"), "content": .string("no such file"), "is_error": .bool(true)]),
            .object(["type": .string("text"), "text": .string("Try b"), "cache_control": mark])
        ]))
        #expect(messages[0]["content"] == .array([.object(["type": .string("text"), "text": .string("Read a"), "cache_control": mark])]))
    }

    @Test func headersAndFallbacksDependOnTheModel() {
        let backend = AnthropicBackend(apiKey: "key")
        let opus = backend.makeURLRequest(ModelRequest(model: "claude-opus-5-5", system: "", messages: [.user("Hi")], tools: [], maxTokens: 1000))
        #expect(opus.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(opus.value(forHTTPHeaderField: "x-api-key") == "key")
        #expect(opus.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(opus.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01")
        let haiku = backend.makeURLRequest(ModelRequest(model: "claude-haiku-5-5", system: "", messages: [.user("Hi")], tools: [], maxTokens: 1000))
        #expect(haiku.value(forHTTPHeaderField: "anthropic-beta") == nil)
        #expect(AnthropicBackend.body(for: ModelRequest(model: "claude-haiku-5-5", system: "", messages: [], tools: [], maxTokens: 1))["fallbacks"] == nil)
    }

    @Test func whichProviderErrorsAreWorthAnotherTry() {
        #expect(ProviderError.http(status: 529, message: "Overloaded").isTransient)
        #expect(ProviderError.http(status: 429, message: "Slow down", retryAfter: 12).retryAfter == 12)
        #expect(ProviderError.api(type: "overloaded_error", message: "Overloaded").isTransient)
        #expect(!ProviderError.http(status: 401, message: "invalid x-api-key").isTransient)
        #expect(!ProviderError.http(status: 400, message: "prompt is too long").isTransient)
        #expect(Retry.delay(for: ProviderError.http(status: 429, message: "", retryAfter: 600), attempt: 0) == 60)
        #expect(Retry.delay(for: ProviderError.http(status: 404, message: ""), attempt: 0) == nil)
    }

    @Test func toolCallsAreToldAsTheyAreWritten() throws {
        var decoder = AnthropicStreamDecoder()
        #expect(try decoder.consume(ServerSentEvent(name: nil, data: #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"write_file","input":{}}}"#))
                == [.toolCall(id: "t1", name: "write_file", inputSoFar: 0)])
        let piece = String(repeating: "a", count: 1_500)
        let delta = #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\#(piece)"}}"#
        #expect(try decoder.consume(ServerSentEvent(name: nil, data: delta)) == [])
        #expect(try decoder.consume(ServerSentEvent(name: nil, data: delta)) == [.toolCall(id: "t1", name: "write_file", inputSoFar: 3_000)])

        var openAI = OpenAIStreamDecoder()
        #expect(try openAI.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"read","arguments":""}}]}}]}"#))
                == [.toolCall(id: "c1", name: "read", inputSoFar: 0)])
        #expect(try openAI.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{}"}}]}}]}"#)) == [])
    }

    @Test func effortGoesOnlyToModelsThatTakeIt() {
        #expect(AnthropicBackend.effort("xhigh", for: "claude-opus-5-5") == "xhigh")
        #expect(AnthropicBackend.effort("xhigh", for: "claude-opus-4-7") == "xhigh")
        #expect(AnthropicBackend.effort("xhigh", for: "claude-sonnet-4-6") == "high")
        #expect(AnthropicBackend.effort("max", for: "claude-sonnet-4-6") == "max")
        #expect(AnthropicBackend.effort("max", for: "claude-opus-4-5-20251101") == "high")
        #expect(AnthropicBackend.effort("low", for: "claude-haiku-4-5") == nil)
        #expect(AnthropicBackend.effort("low", for: "claude-sonnet-4-5") == nil)
        #expect(AnthropicBackend.effort("", for: "claude-opus-5-5") == nil)
    }

    @Test func thinkingIsAskedForAndStreamed() throws {
        let adaptive: JSONValue = .object(["type": .string("adaptive"), "display": .string("summarized")])
        for model in ["claude-opus-5-5", "claude-fable-5-2", "claude-sonnet-4-6", "claude-opus-4-7", "claude-haiku-5-5"] {
            #expect(AnthropicBackend.body(for: ModelRequest(model: model, system: "", messages: [], tools: [], maxTokens: 1))["thinking"] == adaptive)
        }
        for model in ["claude-haiku-4-5", "claude-sonnet-4-5-20250929", "claude-3-7-sonnet-latest", "gpt-5"] {
            #expect(AnthropicBackend.body(for: ModelRequest(model: model, system: "", messages: [], tools: [], maxTokens: 1))["thinking"] == nil)
        }
        var decoder = AnthropicStreamDecoder()
        _ = try decoder.consume(ServerSentEvent(name: nil, data: #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#))
        #expect(try decoder.consume(ServerSentEvent(name: nil, data: #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"The tests "}}"#)) == [.thinking("The tests ")])
        #expect(try decoder.consume(ServerSentEvent(name: nil, data: #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"fail."}}"#)) == [.thinking("fail.")])
        #expect(try decoder.consume(ServerSentEvent(name: nil, data: #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"s"}}"#)) == [])
        let finished = try decoder.consume(ServerSentEvent(name: nil, data: #"{"type":"message_stop"}"#))
        #expect(finished == [.finished(ModelTurn(parts: [.opaque(provider: "anthropic", block: .object([
            "type": .string("thinking"), "thinking": .string("The tests fail."), "signature": .string("s"),
        ]))], stopReason: .endTurn))])
    }
}

@Suite struct OpenAICompatibleTests {
    @Test func toolCallsArriveInPieces() throws {
        let stream = """
        data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Reading"}}]}

        data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read_file","arguments":""}}]}}]}

        data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\\"path\\":"}}]}}]}

        data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"a\\"}"}}]}}]}

        data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

        data: [DONE]
        """
        var decoder = OpenAIStreamDecoder()
        let events = try decode(stream, with: &decoder) { try $0.consume($1) }
        #expect(try decoder.finish().isEmpty)

        #expect(events.first == .text("Reading"))
        let finished = try #require(turn(events))
        #expect(finished.stopReason == .toolUse)
        #expect(finished.parts == [.text("Reading"), .toolCall(ToolCall(id: "call_1", name: "read_file", arguments: .object(["path": .string("a")])))])
    }

    @Test func reasoningComesAsThinking() throws {
        var decoder = OpenAIStreamDecoder()
        #expect(try decoder.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{"reasoning_content":"Two plus two"}}]}"#)) == [.thinking("Two plus two")])
        #expect(try decoder.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{"reasoning":" is four."}}]}"#)) == [.thinking(" is four.")])
        _ = try decoder.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{"content":"4"},"finish_reason":"stop"}]}"#))
        #expect(try decoder.finish() == [.finished(ModelTurn(parts: [.text("4")], stopReason: .endTurn))])
    }

    @Test func thinkTagsInTheAnswerComeAsThinkingAcrossChunks() throws {
        var decoder = OpenAIStreamDecoder()
        var events: [ModelEvent] = []
        for piece in ["\n<thi", "nk>Two plus", " two</th", "ink>\n\n", "It is 4."] {
            let chunk = ##"{"choices":[{"delta":{"content":""## + piece.replacingOccurrences(of: "\n", with: "\\n") + ##""}}]}"##
            events += try decoder.consume(ServerSentEvent(name: nil, data: chunk))
        }
        _ = try decoder.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#))
        events += try decoder.finish()
        let thought = events.compactMap { if case .thinking(let text) = $0 { text } else { nil } }.joined()
        let shown = events.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
        #expect(thought == "Two plus two")
        #expect(shown == "It is 4.")
        #expect(turn(events)?.parts == [.text("It is 4.")])
    }

    @Test func anAnswerWithoutThinkTagsIsLeftAsItIs() {
        var tags = ThinkTags()
        #expect(tags.split("<") == [])
        #expect(tags.split("b>Bold</b> <think>") == [.text("<b>Bold</b> <think>")])
        #expect(tags.flush() == [])
        var open = ThinkTags()
        #expect(open.split("<thought>cut off") == [.thinking("cut off")])
        #expect(open.flush() == [])
    }

    @Test func reasoningIsKeptAndGoesBackToItsServerOnly() throws {
        var decoder = OpenAIStreamDecoder(host: "api.deepseek.com")
        _ = try decoder.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{"reasoning_content":"Need the file."}}]}"#))
        _ = try decoder.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"read","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#))
        guard case .finished(let turn)? = try decoder.finish().last else { Issue.record("no turn"); return }
        let reasoning = MessagePart.opaque(provider: MessagePart.reasoningProvider, block: .object([
            "field": .string("reasoning_content"), "text": .string("Need the file."), "server": .string("api.deepseek.com"),
        ]))
        #expect(turn.parts.first == reasoning)
        #expect(!reasoning.isOwnBlock)

        let message = ModelMessage(role: .assistant, parts: turn.parts)
        let back = OpenAICompatibleBackend.messages(message, host: "api.deepseek.com")
        #expect(back.first?["reasoning_content"] == .string("Need the file."))
        #expect(OpenAICompatibleBackend.messages(message, host: "api.openai.com").first?["reasoning_content"] == nil)
    }

    @Test func cacheFieldsFitTheServer() {
        let request = ModelRequest(model: "anthropic/claude-opus-5-5", system: "Be brief.", messages: [.user("Hi")], tools: [], maxTokens: 10)
        let openRouter = OpenAICompatibleBackend.body(for: request, outputLimitField: .maxTokens, host: "openrouter.ai")
        #expect(openRouter["cache_control"] == .object(["type": .string("ephemeral")]))
        #expect(OpenAICompatibleBackend.body(for: ModelRequest(model: "openai/gpt-5", system: "S", messages: [], tools: [], maxTokens: 1),
                                             outputLimitField: .maxTokens, host: "openrouter.ai")["cache_control"] == nil)
        let openAI = OpenAICompatibleBackend.body(for: request, outputLimitField: .maxCompletionTokens, host: "api.openai.com")
        let key = openAI["prompt_cache_key"]?.stringValue
        #expect(key?.hasPrefix("ai-studio-") == true && key == OpenAICompatibleBackend.body(
            for: request, outputLimitField: .maxCompletionTokens, host: "api.openai.com")["prompt_cache_key"]?.stringValue)
        #expect(OpenAICompatibleBackend.body(for: request, outputLimitField: .maxTokens, host: "api.deepseek.com")["prompt_cache_key"] == nil)
    }

    @Test func aRefusalIsShownAndEndsTheTurnRefused() throws {
        var decoder = OpenAIStreamDecoder()
        #expect(try decoder.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{"refusal":"No."}}]}"#)) == [.text("No.")])
        _ = try decoder.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#))
        #expect(try decoder.finish() == [.finished(ModelTurn(parts: [.text("No.")], stopReason: .refusal))])
        var cut = OpenAIStreamDecoder()
        _ = try cut.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{"refusal":"No."}}]}"#))
        #expect(try cut.finish() == [.finished(ModelTurn(parts: [.text("No.")], stopReason: .refusal))])
    }

    @Test func aStreamWithoutDoneStillFinishes() throws {
        var decoder = OpenAIStreamDecoder()
        _ = try decoder.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{"content":"Hi"},"finish_reason":"stop"}]}"#))
        #expect(try decoder.finish() == [.finished(ModelTurn(parts: [.text("Hi")], stopReason: .endTurn))])
    }

    @Test func requestBodyUsesToolMessagesAndTheServersLimitField() {
        let call = ToolCall(id: "call_1", name: "read_file", arguments: .object(["path": .string("a")]))
        let request = ModelRequest(
            model: "gpt-5",
            system: "Be brief.",
            messages: [
                .user("Read a"),
                ModelMessage(role: .assistant, parts: [.opaque(provider: "anthropic", block: .null), .toolCall(call)]),
                ModelMessage(role: .tool, parts: [.toolResult(callID: "call_1", result: ToolResult("text"))])
            ],
            tools: tools,
            maxTokens: 2000
        )
        let body = OpenAICompatibleBackend.body(for: request, outputLimitField: .maxCompletionTokens)
        #expect(body["max_completion_tokens"] == .number(2000))
        #expect(body["max_tokens"] == nil)
        #expect(body["tools"]?.arrayValue?.first?["function"]?["name"] == .string("read_file"))
        let messages = body["messages"]?.arrayValue ?? []
        #expect(messages.map { $0["role"]?.stringValue } == ["system", "user", "assistant", "tool"])
        #expect(messages[2]["content"] == .null)
        #expect(messages[2]["tool_calls"]?.arrayValue?.first?["function"]?["arguments"] == .string(#"{"path":"a"}"#))
        #expect(messages[3] == .object(["role": .string("tool"), "tool_call_id": .string("call_1"), "content": .string("text")]))
    }

    @Test func localServersNeedNoKey() {
        let request = OpenAICompatibleBackend(server: .ollama).makeURLRequest(ModelRequest(model: "llama", system: "", messages: [], tools: [], maxTokens: 1))
        #expect(request.url?.absoluteString == "http://localhost:11434/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "authorization") == nil)
    }
}

@Suite struct UsageTests {
    @Test func openAIServersCountTokensInTheirLastChunk() throws {
        var decoder = OpenAIStreamDecoder()
        _ = try decoder.consume(ServerSentEvent(name: nil, data: #"{"choices":[{"delta":{"content":"Hi"},"finish_reason":"stop"}]}"#))
        _ = try decoder.consume(ServerSentEvent(name: nil, data: #"{"choices":[],"usage":{"prompt_tokens":120,"completion_tokens":7,"total_tokens":127}}"#))
        #expect(try decoder.finish() == [.finished(ModelTurn(parts: [.text("Hi")], stopReason: .endTurn, usage: TokenUsage(input: 120, output: 7)))])
        let body = OpenAICompatibleBackend.body(for: ModelRequest(model: "m", system: "", messages: [.user("x")], tools: [], maxTokens: 10), outputLimitField: .maxTokens, reportsUsage: true)
        #expect(body["stream_options"]?["include_usage"] == .bool(true))
        #expect(OpenAICompatibleBackend.Server.lmStudio.reportsUsage == false)
    }

    @Test func anthropicCountsInputAtTheStartAndOutputAtTheEnd() throws {
        var decoder = AnthropicStreamDecoder()
        _ = try decoder.consume(ServerSentEvent(name: "message_start", data: #"{"type":"message_start","message":{"usage":{"input_tokens":50,"cache_read_input_tokens":1000,"output_tokens":1}}}"#))
        _ = try decoder.consume(ServerSentEvent(name: "content_block_start", data: #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"Ok"}}"#))
        _ = try decoder.consume(ServerSentEvent(name: "message_delta", data: #"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":42}}"#))
        let events = try decoder.consume(ServerSentEvent(name: "message_stop", data: #"{"type":"message_stop"}"#))
        #expect(turn(events)?.usage == TokenUsage(input: 1050, output: 42, cached: 1000))
    }

    /// What the cache wrote is counted apart: writes on every step mean the start of the conversation keeps changing.
    @Test func anthropicCountsCacheWritesApart() throws {
        var decoder = AnthropicStreamDecoder()
        _ = try decoder.consume(ServerSentEvent(name: "message_start", data: #"{"type":"message_start","message":{"usage":{"input_tokens":5,"cache_read_input_tokens":800,"cache_creation_input_tokens":200,"output_tokens":1}}}"#))
        _ = try decoder.consume(ServerSentEvent(name: "content_block_start", data: #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"Ok"}}"#))
        let events = try decoder.consume(ServerSentEvent(name: "message_stop", data: #"{"type":"message_stop"}"#))
        #expect(turn(events)?.usage == TokenUsage(input: 1005, output: 1, cached: 800, cacheWrite: 200))
    }
}

@Suite struct ImagePartsTests {
    func item(_ value: JSONValue?, _ index: Int) -> JSONValue? {
        if case .array(let items)? = value, items.indices.contains(index) { items[index] } else { nil }
    }

    @Test func sendsPicturesAsEachAPIWantsThem() {
        let image = ImagePart(mediaType: "image/png", data: Data([0x89, 0x50]))
        let message = ModelMessage(role: .user, parts: [.text("What is it?"), .image(image)])
        let claude = AnthropicBackend.messages([message])
        #expect(item(claude.first?["content"], 1)?["type"]?.stringValue == "image")
        #expect(item(claude.first?["content"], 1)?["source"]?["media_type"]?.stringValue == "image/png")
        #expect(item(claude.first?["content"], 1)?["source"]?["data"]?.stringValue == "iVA=")
        let openAI = OpenAICompatibleBackend.messages(message)
        #expect(item(openAI.first?["content"], 0)?["text"]?.stringValue == "What is it?")
        #expect(item(openAI.first?["content"], 1)?["image_url"]?["url"]?.stringValue == "data:image/png;base64,iVA=")
        // Without pictures the content stays a string.
        #expect(OpenAICompatibleBackend.messages(.user("hi")).first?["content"]?.stringValue == "hi")
    }
}

/// A tool call the output limit cut off comes as a turn stopped by the limit — not as an error — so the runtime asks
/// again with room (`AgentRuntime.retryOutputLimit`) instead of failing the run; a broken call otherwise is an error.
@Suite struct AnthropicCutToolCallTests {
    private func turn(stop: String) throws -> ModelTurn? {
        var decoder = AnthropicStreamDecoder()
        let lines = [
            #"{"type":"message_start","message":{"usage":{"input_tokens":10,"output_tokens":1}}}"#,
            #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"write_file","input":{}}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"a.txt\",\"content\":\"hel"}}"#,
            #"{"type":"message_delta","delta":{"stop_reason":"\#(stop)"},"usage":{"output_tokens":4096}}"#,
            #"{"type":"message_stop"}"#,
        ]
        var turn: ModelTurn?
        for line in lines {
            for event in try decoder.consume(ServerSentEvent(name: nil, data: line)) {
                if case .finished(let finished) = event { turn = finished }
            }
        }
        return turn
    }

    @Test func aCallCutByTheOutputLimitIsATurnStoppedByIt() throws {
        let cut = try #require(try turn(stop: "max_tokens"))
        #expect(cut.stopReason == .maxTokens)
        #expect(cut.toolCalls.map(\.name) == ["write_file"])
    }

    @Test func aBrokenCallOtherwiseIsAnError() {
        #expect(throws: ProviderError.self) { try turn(stop: "tool_use") }
    }

    @Test func thinkingCutBeforeItsSignatureIsNotKept() throws {
        var decoder = AnthropicStreamDecoder()
        let lines = [
            #"{"type":"message_start","message":{"usage":{"input_tokens":10,"output_tokens":1}}}"#,
            #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Let me weigh"}}"#,
            #"{"type":"message_delta","delta":{"stop_reason":"max_tokens"},"usage":{"output_tokens":4096}}"#,
            #"{"type":"message_stop"}"#,
        ]
        var turn: ModelTurn?
        for line in lines {
            for event in try decoder.consume(ServerSentEvent(name: nil, data: line)) {
                if case .finished(let finished) = event { turn = finished }
            }
        }
        #expect(try #require(turn).parts.isEmpty)
    }

    @Test func withoutToolsEarlierCallsGoAsText() {
        let call = ToolCall(id: "t1", name: "read_file", arguments: .object(["path": .string("a.txt")]))
        let thinking = MessagePart.opaque(provider: AnthropicBackend.provider, block: .object(["type": .string("thinking"), "signature": .string("s")]))
        let conversation: [ModelMessage] = [
            .user("Read a.txt"),
            ModelMessage(role: .assistant, parts: [thinking, .toolCall(call)]),
            ModelMessage(role: .tool, parts: [.toolResult(callID: "t1", result: ToolResult("hello"))]),
            ModelMessage(role: .assistant, parts: [.text("It says hello.")]),
            .user("@writer, sum it up"),
        ]
        let body = AnthropicBackend.body(for: ModelRequest(model: "claude-opus-5-5", system: "", messages: conversation, tools: [], maxTokens: 100))
        let sent = String(decoding: (body["messages"] ?? .null).json(), as: UTF8.self)
        #expect(!sent.contains("tool_use") && !sent.contains("tool_result") && !sent.contains("thinking"))
        #expect(sent.contains("[Called read_file:") && sent.contains("[Result: hello]"))
        // With tools on offer the calls go as they are.
        let tool = ToolSpec(name: "read_file", description: "Read.", risk: .read)
        let withTools = AnthropicBackend.body(for: ModelRequest(model: "claude-opus-5-5", system: "", messages: conversation, tools: [tool], maxTokens: 100))
        #expect(String(decoding: withTools.json(), as: UTF8.self).contains("tool_use"))
    }
}

/// What a real tool loop meets from OpenAI-format servers: turns with nothing to say, calls without an index,
/// errors in the stream with only a code, and a stream closed in the middle of its answer.
@Suite struct OpenAICompatibleEdgeTests {
    private func consume(_ decoder: inout OpenAIStreamDecoder, _ lines: [String]) throws {
        for line in lines { _ = try decoder.consume(ServerSentEvent(name: nil, data: line)) }
    }

    @Test func aTurnWithNoTextNorCallsGoesAsEmptyText() {
        let thinking = ModelMessage(role: .assistant, parts: [.opaque(provider: "anthropic", block: .object(["type": .string("thinking")]))])
        let sent = OpenAICompatibleBackend.messages(thinking, host: "api.deepseek.com").first
        #expect(sent?["content"] == .string(""))
        let call = ToolCall(id: "c1", name: "read_file", arguments: .object([:]))
        #expect(OpenAICompatibleBackend.messages(ModelMessage(role: .assistant, parts: [.toolCall(call)])).first?["content"] == .null)
    }

    @Test func callsWithoutAnIndexStayApart() throws {
        var decoder = OpenAIStreamDecoder()
        try consume(&decoder, [
            #"{"choices":[{"delta":{"tool_calls":[{"id":"a","function":{"name":"read_file","arguments":"{\"path\":\"x\"}"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"id":"b","function":{"name":"read_file","arguments":"{\"path\":\"y\"}"}}]}}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
        ])
        guard case .finished(let turn) = try decoder.finish().last else { Issue.record("no turn"); return }
        #expect(turn.toolCalls.map(\.id) == ["a", "b"])
        #expect(turn.toolCalls.map(\.name) == ["read_file", "read_file"])
    }

    @Test func aNameSentAgainIsTakenOnce() throws {
        var decoder = OpenAIStreamDecoder()
        try consume(&decoder, [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"read_file","arguments":"{\"path\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"read_file","arguments":"\"x\"}"}}]}}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
        ])
        guard case .finished(let turn) = try decoder.finish().last else { Issue.record("no turn"); return }
        #expect(turn.toolCalls.map(\.name) == ["read_file"])
    }

    @Test func anErrorWithOnlyACodeIsAskedAgain() {
        var decoder = OpenAIStreamDecoder()
        do {
            _ = try decoder.consume(ServerSentEvent(name: nil, data: #"{"error":{"code":502,"message":"Upstream failed"}}"#))
            Issue.record("no error")
        } catch let error as ProviderError {
            #expect(error.isTransient)
        } catch {
            Issue.record("\(error)")
        }
        var plain = OpenAIStreamDecoder()
        #expect((try? plain.consume(ServerSentEvent(name: nil, data: #"{"error":null,"choices":[{"delta":{"content":"Hi"}}]}"#))) == [.text("Hi")])
    }

    @Test func aStreamClosedMidAnswerIsAskedAgain() throws {
        var decoder = OpenAIStreamDecoder()
        try consume(&decoder, [#"{"choices":[{"delta":{"content":"The answer is"}}]}"#])
        #expect(throws: AgentError.incompleteTurn) { try decoder.finish() }
        #expect(Retry.delay(for: AgentError.incompleteTurn, attempt: 0) != nil)
    }
}
