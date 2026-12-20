import AgentKit
import CryptoKit
import Foundation
import Providers
import Store

/// A blind paired comparison. Reference answers never enter a model request.
public struct AdapterEvaluation: Sendable, Identifiable {
    public enum Vote: String, Codable, Sendable { case first, second, tie, neither }
    public enum Outcome: String, Codable, Sendable { case base, adapted, tie, neither }

    public struct Answer: Sendable {
        public let text: String
        public let tokens: Int?
        public let seconds: Double
        public let truncated: Bool

        func matches(_ reference: String) -> Bool {
            let expected = reference.trimmingCharacters(in: .whitespacesAndNewlines)
            return !truncated && !expected.isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines) == expected
        }
    }

    public struct Pair: Sendable, Identifiable {
        public let id: Int
        public let prompt: String
        public let reference: String
        public let first: Answer
        public let second: Answer
        public let adaptedFirst: Bool

        public func resolve(_ vote: Vote) -> Outcome {
            switch vote {
            case .first: adaptedFirst ? .adapted : .base
            case .second: adaptedFirst ? .base : .adapted
            case .tie: .tie
            case .neither: .neither
            }
        }
    }

    public let id = UUID()
    public let pairs: [Pair]
    let testDigest: String
    let adapterDigest: String
    let baseDigests: [String]
    let build: String
    let directAnswers: Bool
    static let context = 8192
    static let budget = 1024

    public struct Summary: Encodable, Sendable {
        public struct Review: Encodable, Sendable {
            public private(set) var hits = 0, falseAlarms = 0, misses = 0, invalid = 0, correctClean = 0

            init?(_ pairs: [Pair], answers: [Answer]) {
                guard !pairs.isEmpty else { return nil }
                for (pair, answer) in zip(pairs, answers) {
                    let expected = pair.reference.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard expected == "BUG" || expected == "OK" else { return nil }
                    if answer.matches("BUG") {
                        if expected == "BUG" { hits += 1 } else { falseAlarms += 1 }
                    } else if answer.matches("OK") {
                        if expected == "BUG" { misses += 1 } else { correctClean += 1 }
                    } else {
                        invalid += 1
                    }
                }
            }
        }

        public struct Performance: Encodable, Sendable {
            public let review: Review?
            public let mismatchLines: [Int]
            public let meanSeconds: Double
            public let truncated, empty, exactMatches: Int

            init(_ pairs: [Pair], adapted: Bool) {
                let answers = pairs.map { $0.adaptedFirst == adapted ? $0.first : $0.second }
                review = Review(pairs, answers: answers)
                mismatchLines = zip(answers, pairs).compactMap { answer, pair in
                    answer.matches(pair.reference) ? nil : pair.id + 1
                }
                exactMatches = pairs.count - mismatchLines.count
                meanSeconds = answers.reduce(0) { $0 + $1.seconds } / Double(max(1, answers.count))
                truncated = answers.filter(\.truncated).count
                empty = answers.filter { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
            }
        }

        public let base, adapted: Performance
        public let baseWins, adapterWins, ties, neither, unrated: Int
    }

    public func summary(votes: [Int: Vote]) -> Summary {
        let outcomes = pairs.compactMap { pair in votes[pair.id].map(pair.resolve) }
        return Summary(base: .init(pairs, adapted: false),
                       adapted: .init(pairs, adapted: true),
                       baseWins: outcomes.filter { $0 == .base }.count,
                       adapterWins: outcomes.filter { $0 == .adapted }.count,
                       ties: outcomes.filter { $0 == .tie }.count,
                       neither: outcomes.filter { $0 == .neither }.count,
                       unrated: pairs.count - outcomes.count)
    }

    @concurrent public func calculateSummary(votes: [Int: Vote]) async -> Summary {
        summary(votes: votes)
    }

    @concurrent public func saveReport(votes: [Int: Vote], to url: URL) async throws {
        let data = try report(votes: votes)
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
    }

    /// Save outcomes and timings without storing questions, reference answers or generated text.
    public func report(votes: [Int: Vote]) throws -> Data {
        struct Metrics: Encodable {
            let tokens: Int?
            let seconds: Double
            let truncated: Bool
            let exactMatch: Bool
            init(_ answer: Answer, reference: String) {
                exactMatch = answer.matches(reference)
                tokens = answer.tokens
                seconds = answer.seconds
                truncated = answer.truncated
            }
        }
        struct Row: Encodable {
            let line: Int
            let outcome: Outcome?
            let base, adapted: Metrics
        }
        struct Report: Encodable {
            let engine, adapterSHA256, testSHA256: String
            let baseSHA256: [String]
            let context, maxTokens: Int
            let directAnswers: Bool
            let summary: Summary
            let rows: [Row]
        }
        let rows = pairs.map { pair in
            Row(line: pair.id + 1, outcome: votes[pair.id].map(pair.resolve),
                base: Metrics(pair.adaptedFirst ? pair.second : pair.first, reference: pair.reference),
                adapted: Metrics(pair.adaptedFirst ? pair.first : pair.second, reference: pair.reference))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Report(engine: build, adapterSHA256: adapterDigest, testSHA256: testDigest,
                                         baseSHA256: baseDigests, context: Self.context, maxTokens: Self.budget,
                                         directAnswers: directAnswers, summary: summary(votes: votes), rows: rows))
    }

    struct Example: Decodable, Sendable {
        struct Message: Decodable, Sendable { let content: String }
        let messages: [Message]
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func run(model: URL, adapter: URL, dataset: ProjectDataset, directAnswers: Bool = false,
                           progress: @escaping @Sendable (Int, Int) async -> Void) async throws -> Self {
        let receiptURL = URL(filePath: adapter.path + ".training.json")
        guard FileManager.default.fileExists(atPath: receiptURL.path) else {
            throw EngineError(String(localized: "Choose an adapter with its training record."))
        }
        let handle = try FileHandle(forReadingFrom: receiptURL)
        defer { try? handle.close() }
        let receipt = try JSONDecoder().decode(AdapterTraining.Receipt.self, from: handle.read(upToCount: 1_048_576) ?? Data())
        guard dataset.files.count == 3, digest(dataset.files[0]) == receipt.train, digest(dataset.files[1]) == receipt.validation else {
            throw EngineError(String(localized: "The training and validation files do not match this adapter."))
        }
        let test = dataset.files[2]
        let examples = try test.split(separator: "\n").map { line in
            try JSONDecoder().decode(Example.self, from: Data(line.utf8))
        }
        guard !examples.isEmpty, examples.allSatisfy({ $0.messages.count == 2 }) else { throw CocoaError(.fileReadCorruptFile) }
        guard let build = LlamaInstaller.installed()?.tag else {
            throw EngineError(String(localized: "Install llama.cpp in Local Models first."))
        }
        var settings = EngineSettings(model: model.path, contextLength: context)
        settings.adapter = adapter.path
        let engine = await LocalEngine.llama
        try await engine.acquire()
        let previous = await MainActor.run { engine.state == .running ? engine.settings : nil }
        let outcome: Result<Self, any Error>
        do {
            try Task.checkCancellation()
            var answers = [[Answer]]()
            for pass in 0..<2 {
                try Task.checkCancellation()
                settings.adapter = pass == 0 ? adapter.path : nil
                let endpoint = try await engine.load(settings, reload: true)
                let backend = OpenAICompatibleBackend(server: .init(baseURL: endpoint.baseURL), extra: Sampling(temperature: 0, thinking: directAnswers ? false : nil).body())
                var batch = [Answer]()
                for (i, example) in examples.enumerated() {
                    try Task.checkCancellation()
                    let reply = try await answer(example.messages[0].content, backend: backend, model: endpoint.model)
                    batch.append(reply)
                    await progress(pass * examples.count + i + 1, examples.count * 2)
                }
                answers.append(batch)
            }
            guard LlamaInstaller.installed()?.tag == build else { throw EngineError(String(localized: "Settings changed during the check. Try again.")) }
            let pairs = examples.enumerated().map { i, example in
                let first = Bool.random()
                return Pair(id: i, prompt: example.messages[0].content, reference: example.messages[1].content,
                            first: answers[first ? 0 : 1][i], second: answers[first ? 1 : 0][i], adaptedFirst: first)
            }
            try Task.checkCancellation()
            outcome = .success(Self(pairs: pairs, testDigest: digest(test), adapterDigest: receipt.adapter,
                                    baseDigests: receipt.weights, build: build, directAnswers: directAnswers))
        } catch { outcome = .failure(error) }

        // Cancellation must still restore the engine and release its queue, exactly once.
        try await Task { @MainActor in
            defer { engine.release() }
            do {
                if let previous { _ = try await engine.load(previous) }
                else { engine.stop() }
            } catch {
                if case .failure(let original) = outcome {
                    throw EngineError(original.localizedDescription + "\n" + error.localizedDescription)
                }
                throw error
            }
        }.value
        try Task.checkCancellation()
        return try outcome.get()
    }

    static func answer(_ prompt: String, backend: any ModelBackend, model: String) async throws -> Answer {
        let request = ModelRequest(model: model, system: "", messages: [.user(prompt)], tools: [], maxTokens: budget)
        let start = ContinuousClock.now
        var text = ""
        for try await event in backend.stream(request) {
            try Task.checkCancellation()
            switch event {
            case .text(let chunk): text += chunk
            case .thinking, .toolCall: break
            case .finished(let turn):
                if text.isEmpty { text = ModelMessage(role: .assistant, parts: turn.parts).text }
                return Answer(text: text, tokens: turn.usage?.output, seconds: ModelCheck.seconds(ContinuousClock.now - start),
                              truncated: turn.stopReason == .maxTokens)
            }
        }
        try Task.checkCancellation()
        throw URLError(.networkConnectionLost)
    }
}
