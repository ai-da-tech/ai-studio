import AgentKit
import Foundation
@testable import LocalInference
import Testing

@Suite struct AdapterEvaluationTests {
    struct Scripted: ModelBackend {
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
            #expect(request.tools.isEmpty)
            #expect(request.messages.map(\.text) == ["private prompt"])
            #expect(request.system.isEmpty)
            return AsyncThrowingStream { stream in
                stream.yield(.thinking("private reasoning"))
                stream.yield(.finished(ModelTurn(parts: [.text("private answer")], stopReason: .maxTokens,
                                                 usage: TokenUsage(input: 6, output: 20))))
                stream.finish()
            }
        }
    }

    @Test func reviewScoresKeepMalformedAndTruncatedAnswersSeparate() throws {
        let expected = ["BUG", "OK", "BUG", "OK", "BUG", "OK"]
        let output = ["BUG", "BUG", "OK", " OK ", "unknown", "OK"]
        let pairs = expected.indices.map { index in
            let answer = AdapterEvaluation.Answer(text: output[index], tokens: nil, seconds: 1, truncated: index == 5)
            return AdapterEvaluation.Pair(id: index, prompt: "", reference: expected[index],
                                          first: answer, second: answer, adaptedFirst: false)
        }
        let result = AdapterEvaluation.Summary.Performance(pairs, adapted: false)
        let counts = try #require(result.review)
        #expect(result.mismatchLines == [2, 3, 5, 6])
        #expect(counts.hits == 1 && counts.falseAlarms == 1 && counts.misses == 1)
        #expect(counts.correctClean == 1 && counts.invalid == 2)
    }

    @Test func performanceIncludesUnratedPairsInEitherOrder() {
        let empty = AdapterEvaluation.Answer(text: " ", tokens: nil, seconds: 2, truncated: true)
        let full = AdapterEvaluation.Answer(text: "ok", tokens: 1, seconds: 1, truncated: false)
        let pairs = [true, false].enumerated().map { id, adaptedFirst in
            AdapterEvaluation.Pair(id: id, prompt: "", reference: " ok\n", first: adaptedFirst ? full : empty,
                                   second: adaptedFirst ? empty : full, adaptedFirst: adaptedFirst)
        }
        let run = AdapterEvaluation(pairs: pairs, testDigest: "", adapterDigest: "", baseDigests: [], build: "", directAnswers: false)
        let stats = run.summary(votes: [1: .neither])
        #expect(stats.unrated == 1 && stats.neither == 1)
        #expect(stats.base.review == nil)
        #expect(stats.base.exactMatches == 0 && stats.adapted.exactMatches == 2)
        #expect(!full.matches("OK"))
        #expect(!full.matches("o k"))
        #expect(!empty.matches(" "))
        #expect(!AdapterEvaluation.Answer(text: "ok", tokens: 1, seconds: 1, truncated: true).matches("ok"))
        #expect(stats.base.empty == 2 && stats.base.truncated == 2 && stats.base.meanSeconds == 2)
        #expect(stats.adapted.empty == 0 && stats.adapted.truncated == 0 && stats.adapted.meanSeconds == 1)
    }

    @Test func blindVotesMapBackToModelsAndReportOmitsContent() async throws {
        let reply = try await AdapterEvaluation.answer("private prompt", backend: Scripted(), model: "test")
        #expect(reply.truncated)
        #expect(reply.text == "private answer")
        let other = AdapterEvaluation.Answer(text: "private other", tokens: 10, seconds: 1, truncated: false)
        let pairs = [true, false].enumerated().map { id, adaptedFirst in
            AdapterEvaluation.Pair(id: id, prompt: "private prompt", reference: "private reference",
                                   first: reply, second: other, adaptedFirst: adaptedFirst)
        }
        let evaluation = AdapterEvaluation(pairs: pairs, testDigest: "test", adapterDigest: "digest", baseDigests: ["base"], build: "build", directAnswers: true)
        #expect(pairs[0].resolve(.first) == .adapted)
        #expect(pairs[1].resolve(.first) == .base)
        #expect(pairs[1].resolve(.second) == .adapted)
        #expect(pairs[0].resolve(.neither) == .neither)
        #expect(pairs[1].resolve(.tie) == .tie)
        let report = try evaluation.report(votes: [0: .first])
        #expect(!String(decoding: report, as: UTF8.self).contains("private"))
        let data = try JSONSerialization.jsonObject(with: report) as? [String: Any]
        let stats = await evaluation.calculateSummary(votes: [0: .first])
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try await evaluation.saveReport(votes: [0: .first], to: url)
        #expect(try Data(contentsOf: url) == report)
        #expect(stats.adapterWins == 1 && stats.baseWins == 0 && stats.unrated == 1)
        #expect(stats.adapted.truncated == 1 && stats.base.truncated == 1)
        #expect(stats.adapted.meanSeconds == (reply.seconds + 1) / 2)
        #expect((data?["summary"] as? [String: Any])?["unrated"] as? Int == 1)
        #expect(data?["directAnswers"] as? Bool == true)
        let rows = try #require(data?["rows"] as? [[String: Any]])
        #expect(rows[0]["outcome"] as? String == "adapted")
        #expect(rows[1]["outcome"] == nil)
        #expect((rows[0]["adapted"] as? [String: Any])?["tokens"] as? Int == 20)
        #expect((rows[1]["adapted"] as? [String: Any])?["tokens"] as? Int == 10)
    }
}
