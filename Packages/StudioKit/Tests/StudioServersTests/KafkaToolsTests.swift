import Foundation
import Kafka
import MCP
@testable import StudioServers
import Testing

private let local = KafkaConnection(brokers: ["127.0.0.1:1"], security: .plaintext)

@Test func producingIsOfferedOnlyWhenAllowed() {
    let reading = KafkaTools(connection: local, allowsWrites: false).tools
    #expect(!reading.contains { $0.name == "kafka_produce" })
    #expect(reading.allSatisfy { $0.annotations.readOnlyHint == true })
    let writing = KafkaTools(connection: local, allowsWrites: true).tools
    #expect(writing.first { $0.name == "kafka_produce" }?.annotations.readOnlyHint == false)
}

@Test func unknownToolsAndMissingArgumentsAreErrors() async {
    let tools = KafkaTools(connection: local, allowsWrites: false)
    #expect(await tools.call("kafka_nothing", [:]).isError == true)
    #expect(await tools.call("kafka_produce", ["topic": "t", "value": "v"]).isError == true)
}

@Test func payloadsAreTextOrMarkedBase64() {
    #expect(KafkaTools.payload(Data("héllo".utf8)) as? String == "héllo")
    let binary = KafkaTools.payload(Data([0, 1, 2])) as? [String: Any]
    #expect(binary?["base64"] as? String == "AAEC")
    #expect(KafkaTools.date("2026-12-07T10:00:00Z") != nil)
    #expect(KafkaTools.date("2026-12-07") != nil)
}

private func text(_ result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
}

/// Against the Kafka of `STUDIO_KAFKA_LIVE=127.0.0.1:9092|topic|group`, as in KafkaTests.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KAFKA_LIVE"] != nil))
func theToolsAnswerFromALiveCluster() async throws {
    let parts = try #require(ProcessInfo.processInfo.environment["STUDIO_KAFKA_LIVE"]).split(separator: "|").map(String.init)
    let tools = KafkaTools(connection: KafkaConnection(brokers: [parts[0]], security: .plaintext), allowsWrites: true)
    let topics = await tools.call("kafka_list_topics", [:])
    #expect(topics.isError != true && text(topics).contains("\"\(parts[1])\""))
    let described = await tools.call("kafka_describe_topic", ["topic": .string(parts[1])])
    #expect(text(described).contains("earliest_offset"))
    let produced = await tools.call("kafka_produce", ["topic": .string(parts[1]), "value": "{\"via\":\"mcp\"}", "key": "mcp-key", "headers": ["h": "1"]])
    #expect(produced.isError != true, "\(text(produced))")
    let read = await tools.call("kafka_read_messages", ["topic": .string(parts[1]), "limit": 5])
    #expect(text(read).contains("{\\\"via\\\":\\\"mcp\\\"}"), "\(text(read))")
    let oldest = await tools.call("kafka_read_messages", ["topic": .string(parts[1]), "from": "oldest", "limit": 500])
    #expect(text(oldest).contains("not_read"))
    let group = await tools.call("kafka_describe_group", ["group": .string(parts[2])])
    #expect(text(group).contains("total_lag"), "\(text(group))")
    #expect(await tools.call("kafka_read_messages", ["topic": "no-such-topic"]).isError == true)
    await tools.close()
}
