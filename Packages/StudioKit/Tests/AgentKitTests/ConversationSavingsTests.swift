import Foundation
import Testing
@testable import AgentKit

@Suite struct ConversationSavingsTests {
    @Test func onlyStandaloneRecapsStayLocal() {
        #expect(TaskRecap("дай суммари что сделали") == .summary)
        #expect(TaskRecap("Что  сделали?") == .summary)
        #expect(TaskRecap("Статус задачи") == .status)
        #expect(TaskRecap("что сделали? запусти тесты") == nil)
        #expect(TaskRecap("проверь еще разок ничего не развалится?") == nil)
        #expect(TaskRecap("пушни ветку и пришли мне МР") == nil)
        let text = TaskRecap.excerpts(["old", "first", "second", String(repeating: "я", count: 1600) + "result"])
        #expect(text.hasPrefix("first") && text.hasSuffix("result") && text.count < 620)
    }

    @Test func skillDeliveryExpiresAndAllowsReload() {
        var cache = SkillDelivery()
        let input = ToolResult(String(repeating: "a", count: 500))
        let args = JSONValue.object(["name": .string("check")])
        #expect(cache.deliver(input, arguments: args) == input)
        cache.beginTurn()
        #expect(cache.deliver(input, arguments: args).content.contains("reload=true"))
        let changed = ToolResult(input.content + "new")
        #expect(cache.deliver(changed, arguments: args) == changed)
        let reload = JSONValue.object(["name": .string("check"), "reload": .bool(true)])
        #expect(cache.deliver(changed, arguments: reload) == changed)
        for _ in 0..<4 { cache.beginTurn() }
        #expect(cache.deliver(changed, arguments: args) == changed)
        let error = ToolResult(changed.content, isError: true)
        #expect(cache.deliver(error, arguments: args) == error)
    }

    @Test func repeatedReadRequiresSameToolArgumentsAndBytes() {
        let text = String(repeating: "result", count: 300)
        let prior = ToolCall(id: "old", name: "code_outline")
        let history: [ModelMessage] = [
            .init(role: .assistant, parts: [.toolCall(prior)]),
            .init(role: .tool, parts: [.toolResult(callID: "old", result: ToolResult(text))])
        ]
        func sent(_ name: String, _ content: String, args: JSONValue = .object([:])) -> String {
            let call = ToolCall(id: "new", name: name, arguments: args)
            let result = MessagePart.toolResult(callID: "new", result: ToolResult(content))
            let parts = ContextBudget.referencingReads([call], results: [result], in: history)
            guard case .toolResult(_, let output) = parts[0] else { return "" }
            return output.content
        }
        #expect(sent(prior.name, text).contains("unchanged"))
        #expect(sent("read_file", text) == text)
        #expect(sent(prior.name, text + "x") == text + "x")
        #expect(sent(prior.name, text, args: .object(["path": .string("other")])) == text)
        #expect(ContextBudget.historyWindow(200_000) == 64_000)
        #expect(ContextBudget.historyWindow(8_000) == 8_000)
    }

    struct Server: Tool {
        let spec: ToolSpec
        var deferrable: Bool { true }
        func call(_ arguments: JSONValue) async throws -> ToolResult { ToolResult("unused") }
    }

    @Test func staticToolsKeepValidationPermissionsAndFullDocumentation() throws {
        let long = JSONValue.string(String(repeating: "document ", count: 1800))
        let required = JSONValue.array([.string("description")])
        let schema = JSONValue.object([
            "required": required, "type": .string("object"),
            "properties": .object(["description": .object(["description": long, "type": .string("string")])]),
            "const": .object(["description": long])
        ])
        let spec = ToolSpec(name: "update", description: "Change a record", inputSchema: schema,
                            risk: .external, alwaysAsks: true, grantable: false)
        let server = Server(spec: spec)
        let listed = ToolLoading.staticBridge([server])
        #expect(listed.map(\.name) == ["update", ToolLoading.documentationName])
        let compact = try #require(listed.first)
        #expect(compact.risk == .external && compact.alwaysAsks && !compact.grantable)
        #expect(compact.inputSchema["required"] == required)
        #expect(compact.inputSchema["const"] == schema["const"])
        #expect(compact.inputSchema["properties"]?["description"]?["type"] == .string("string"))
        #expect(compact.inputSchema.json().count < schema.json().count)
        let args = JSONValue.object(["name": .string("update")])
        let full = ToolLoading.documentation(args, among: [server])
        #expect(try JSONValue(json: Data(full.content.utf8)) == schema)
        #expect(ToolLoading.documentation(args, among: []).isError)
        let collision = Server(spec: ToolSpec(name: ToolLoading.documentationName, description: "", risk: .write))
        #expect(ToolLoading.staticBridge([server, collision]) == [spec, collision.spec])
    }
}
