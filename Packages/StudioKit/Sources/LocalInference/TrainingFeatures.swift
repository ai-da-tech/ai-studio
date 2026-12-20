import Foundation

struct TrainingFeatures {
    let base: URL
    let width: Int

    private struct Prompt: Decodable { let prompt: String }
    private struct Tokens: Decodable { let tokens: [Int] }
    private struct Features: Decodable { let embedding: [[Float]] }
    private struct Row: Decodable {
        struct Message: Decodable { let content: String }
        let messages: [Message]
    }

    private func post<T: Decodable>(_ path: String, _ body: [String: Any]) async throws -> T {
        try Task.checkCancellation()
        var request = URLRequest(url: base.appending(path: path), timeoutInterval: 180)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (bytes, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw EngineError(String(localized: "The local model could not prepare training examples."))
        }
        return try JSONDecoder().decode(T.self, from: bytes)
    }

    func setScales(_ scales: [Float]) async throws {
        try Task.checkCancellation()
        var request = URLRequest(url: base.appending(path: "lora-adapters"), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [[String: Any]] = scales.enumerated().map { ["id": $0.offset, "scale": $0.element] }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw EngineError(String(localized: "The installed engine cannot switch attention adapters."))
        }
    }

    private func tokenize(_ text: String) async throws -> [Int] {
        let response: Tokens = try await post("tokenize", ["content": text, "add_special": true, "parse_special": true])
        return response.tokens
    }

    func collect(_ text: String, limit: Int, progress: @Sendable (String) async -> Void) async throws -> TrainingBatch {
        var batch = TrainingBatch()
        let lines = text.split(separator: "\n")
        for (index, line) in lines.enumerated() {
            let row = try JSONDecoder().decode(Row.self, from: Data(line.utf8))
            guard row.messages.count == 2 else { throw CocoaError(.fileReadCorruptFile) }
            let answer = row.messages[1].content
            let rendered: Prompt = try await post("apply-template", [
                "messages": [["role": "user", "content": row.messages[0].content], ["role": "assistant", "content": answer]],
                "add_generation_prompt": false
            ])
            let prompt = rendered.prompt
            guard let span = prompt.range(of: answer.trimmingCharacters(in: .whitespacesAndNewlines), options: .backwards) else {
                throw EngineError(String(localized: "The chat template changed the reference answer."))
            }
            let prefix = try await tokenize(String(prompt[..<span.lowerBound]))
            let tokens = try await tokenize(String(prompt[..<span.upperBound]))
            let start = zip(prefix, tokens).prefix(while: { $0 == $1 }).count
            guard start > 0, tokens.count > start, tokens.count <= 1024, batch.labels.count + tokens.count - start <= limit else {
                throw EngineError(String(localized: "Use shorter examples. Each chat can contain up to 1,024 tokens, with 4,096 training and 1,024 validation answer tokens in total."))
            }
            let result: [Features] = try await post("embedding", ["content": Array(tokens.dropLast())])
            guard let vectors = result.first?.embedding, vectors.count == tokens.count - 1 else { throw TrainingWeights.unsupported }
            for i in start..<tokens.count {
                guard vectors[i - 1].count == width else { throw TrainingWeights.unsupported }
                batch.features.append(contentsOf: vectors[i - 1])
                batch.labels.append(tokens[i])
            }
            await progress("\(index + 1)/\(lines.count)\n")
        }
        return batch
    }
}
