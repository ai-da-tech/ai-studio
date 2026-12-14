import AgentKit
import CodeEditing
import Providers
import Foundation

/// AI suggestions in the code editor: the provider and model chosen in Settings → Editor asked to fill in the code
/// at the cursor. Off until turned on there; the model is the user's choice, as every model in AI Studio is.
enum InlineSuggestions {
    static let providerKey = "InlineAIProvider"
    static let modelKey = "InlineAIModel"

    static var provider: ProviderKind {
        UserDefaults.standard.string(forKey: providerKey).flatMap(ProviderKind.init) ?? ProviderSettings.provider
    }

    static var model: String {
        let stored = UserDefaults.standard.string(forKey: modelKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        return stored.isEmpty ? ProviderSettings.model(for: provider) : stored
    }

    static func install() {
        EditorLanguage.suggestInline = { request in await ask(request) }
    }

    static let instructions = """
    You complete code in an editor. The user's file is given with <CURSOR> where the cursor is. Answer with only the \
    text to insert at the cursor — no explanations, no Markdown fences, nothing already before or after the cursor. \
    Complete the current line, or the next few lines of the statement or block being written; at most 10 lines. \
    Keep the file's style and indentation. If nothing sensible follows, answer with nothing.
    """

    static func ask(_ request: InlineRequest) async -> String? {
        let (provider, model) = await MainActor.run { (self.provider, self.model) }
        let key = provider.needsKey ? ((try? provider.keychain.read()) ?? nil) : nil
        if provider.needsKey, key == nil { return nil }
        let backend = provider.backend(apiKey: key)
        let question = "File: \(request.fileName)\n\n\(request.prefix)<CURSOR>\(request.suffix)"
        let modelRequest = ModelRequest(model: model, system: instructions, messages: [.user(question)], tools: [], maxTokens: 200)
        var answer = ""
        do {
            for try await event in backend.stream(modelRequest) {
                if Task.isCancelled { return nil }
                switch event {
                case .text(let fragment): answer += fragment
                case .finished(let turn):
                    let text = turn.parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
                    if !text.isEmpty { answer = text }
                default: break
                }
            }
        } catch {
            return nil
        }
        return answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : answer
    }
}
