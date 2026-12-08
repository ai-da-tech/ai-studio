import AgentKit
import Foundation
import FoundationModels

/// Apple's on-device model (Foundation Models): free, private and offline, for light work such as titles and
/// summaries. It answers in text only: the framework would run tools itself, past AI Studio's permission
/// gate, so none are offered — an agent on it talks, it doesn't act.
public struct FoundationModelsBackend: ModelBackend {
    public init() {}

    /// Whether the model can run here now: Apple Intelligence on, the model downloaded.
    public static var isAvailable: Bool { SystemLanguageModel.default.isAvailable }

    /// Why it can't, for Settings; nil when it can.
    public static var unavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available: nil
        case .unavailable(.deviceNotEligible): String(localized: "This Mac can’t run Apple’s on-device model.")
        case .unavailable(.appleIntelligenceNotEnabled): String(localized: "Turn on Apple Intelligence in System Settings to use the on-device model.")
        case .unavailable(.modelNotReady): String(localized: "Apple’s on-device model is still downloading.")
        case .unavailable: String(localized: "Apple’s on-device model isn’t available.")
        }
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard Self.isAvailable else { throw FoundationModelsError(Self.unavailableReason ?? String(localized: "The on-device model isn’t available.")) }
                    let session = LanguageModelSession(instructions: request.system.isEmpty ? nil : request.system)
                    var said = ""
                    let options = GenerationOptions(maximumResponseTokens: request.maxTokens)
                    for try await snapshot in session.streamResponse(to: Self.prompt(request.messages), options: options) {
                        let text = snapshot.content
                        if text.hasPrefix(said), text.count > said.count {
                            continuation.yield(.text(String(text.dropFirst(said.count))))
                        }
                        said = text
                    }
                    continuation.yield(.finished(ModelTurn(parts: [.text(said)], stopReason: .endTurn)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The conversation as one prompt: the session is made afresh for every turn, so earlier turns go in as text.
    static func prompt(_ messages: [ModelMessage]) -> String {
        guard messages.count > 1 else { return messages.last?.text ?? "" }
        var lines = ["The conversation so far:"]
        for message in messages.dropLast() {
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            lines.append((message.role == .user ? "User: " : "You: ") + text)
        }
        lines.append("\nNow answer this:\n" + (messages.last?.text ?? ""))
        return lines.joined(separator: "\n")
    }
}

public struct FoundationModelsError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Light work for the on-device model, done in the background when it is there.
public enum OnDeviceText {
    /// A few words naming a conversation from its first question; nil when the model isn't available.
    public static func title(for question: String) async -> String? {
        guard FoundationModelsBackend.isAvailable else { return nil }
        let session = LanguageModelSession(instructions: "You name conversations. Reply with a title of at most six words in the question's language, without quotes or a final period.")
        guard let answer = try? await session.respond(to: String(question.prefix(2_000)), options: GenerationOptions(maximumResponseTokens: 30)) else { return nil }
        let title = answer.content.trimmingCharacters(in: CharacterSet(charactersIn: " \n\"'«»“”."))
        return title.isEmpty || title.count > 80 ? nil : title
    }
}
