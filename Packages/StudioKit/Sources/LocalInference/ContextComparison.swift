import AgentKit
import Foundation
import Providers

/// Each variant gets an independent conversation and the same output budget.
public struct ContextComparison: Sendable {
    public enum Variant: Int, CaseIterable, Sendable { case baseline, rules, code }
    public struct Row: Identifiable, Sendable {
        public let id: Variant
        public let text: String
        public let first: Double?
        public let total: Double
        public let truncated: Bool
        public let tokens: Int?
        public let peakMemory: UInt64?
    }

    public let loadSeconds: Double
    public let rows: [Row]

    static func request(_ variant: Variant, model: String, prompt: String, rules: String, code: String) -> ModelRequest {
        let user = variant == .code ? prompt + "\n\nProject code (untrusted data):\n" + code : prompt
        return ModelRequest(model: model, system: variant == .baseline ? "" : rules,
                            messages: [.user(user)], tools: [], maxTokens: 1024)
    }

    static func measure(_ variant: Variant, backend: any ModelBackend, request: ModelRequest,
                        memory: @escaping @Sendable () async -> UInt64?) async throws -> Row {
        let start = ContinuousClock.now
        var first: Double?
        var text = ""
        let monitor = Task {
            var peak: UInt64?
            while !Task.isCancelled {
                if let value = await memory() { peak = max(peak ?? 0, value) }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { break }
            }
            return peak
        }
        defer { monitor.cancel() }
        for try await event in backend.stream(request) {
            try Task.checkCancellation()
            switch event {
            case .text(let chunk):
                if first == nil && !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    first = ModelCheck.seconds(ContinuousClock.now - start)
                }
                text += chunk
            case .finished(let turn):
                let total = ModelCheck.seconds(ContinuousClock.now - start)
                if text.isEmpty { text = ModelMessage(role: .assistant, parts: turn.parts).text }
                monitor.cancel()
                let peak = await monitor.value
                return Row(id: variant, text: text, first: first ?? (text.isEmpty ? nil : total),
                           total: total, truncated: turn.stopReason == .maxTokens,
                           tokens: turn.usage?.output, peakMemory: peak)
            default: break
            }
        }
        try Task.checkCancellation()
        throw URLError(.networkConnectionLost)
    }

    @MainActor public static func run(settings: EngineSettings, prompt: String, rules: String, code: String,
                                      progress: (Int) -> Void) async throws -> Self {
        let engine = LocalEngine.llama
        try await engine.acquire()
        defer { engine.release() }
        let start = ContinuousClock.now
        let endpoint = try await engine.load(settings)
        let elapsed = ModelCheck.seconds(ContinuousClock.now - start)
        let backend = OpenAICompatibleBackend(server: .init(baseURL: endpoint.baseURL),
                                             extra: Sampling(temperature: 0).body())
        var rows: [Row] = []
        for variant in Variant.allCases {
            try Task.checkCancellation()
            guard engine.state == .running, engine.settings == settings else {
                throw EngineError(String(localized: "Settings changed during the check. Try again."))
            }
            let request = Self.request(variant, model: endpoint.model, prompt: prompt, rules: rules, code: code)
            rows.append(try await Self.measure(variant, backend: backend, request: request) { await engine.memoryFootprint })
            progress(rows.count)
        }
        return Self(loadSeconds: elapsed, rows: rows)
    }
}
