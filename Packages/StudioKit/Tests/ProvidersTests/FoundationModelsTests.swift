import AgentKit
import Foundation
@testable import Providers
import Testing

@Test func theConversationGoesInAsOnePrompt() {
    #expect(FoundationModelsBackend.prompt([.user("Hi")]) == "Hi")
    let prompt = FoundationModelsBackend.prompt([
        .user("Name a colour."), ModelMessage(role: .assistant, parts: [.text("Teal.")]), .user("Another?"),
    ])
    #expect(prompt == "The conversation so far:\nUser: Name a colour.\nYou: Teal.\n\nNow answer this:\nAnother?")
}

/// The real on-device model, where Apple Intelligence is on: it streams an answer and ends the turn.
@Test(.enabled(if: FoundationModelsBackend.isAvailable), .timeLimit(.minutes(2)))
func theOnDeviceModelAnswers() async throws {
    let request = ModelRequest(model: "", system: "Answer in one word.", messages: [.user("What colour is a clear daytime sky?")], tools: [], maxTokens: 50)
    var streamed = ""
    var turn: ModelTurn?
    for try await event in FoundationModelsBackend().stream(request) {
        switch event {
        case .text(let text): streamed += text
        case .thinking, .toolCall: break
        case .finished(let finished): turn = finished
        }
    }
    print("on-device answer: \(streamed)")
    #expect(!streamed.isEmpty)
    #expect(turn?.stopReason == .endTurn)
}
