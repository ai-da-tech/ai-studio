import Foundation
@testable import RabbitMQ
import Testing

@Test func theManagementEndpointIsReadWithItsCredentials() throws {
    let found = try #require(RabbitConnection.from(environment: ["RABBITMQ_MANAGEMENT_ENDPOINT": "https://ops:p%40ss%2Fword@mq.example.com:443/"], arguments: ["amq-mcp-server-rabbitmq@latest", "--v4"]))
    #expect(found.connection.url.absoluteString == "https://mq.example.com:443")
    #expect(found.connection.user == "ops")
    #expect(found.connection.password == "p@ss/word")
    #expect(found.readOnly)
    #expect(found.connection.place == "mq.example.com:443")
}

@Test func theManagementEndpointIsDerivedFromAMQPAsTheServerDoes() throws {
    let tls = try #require(RabbitConnection.from(environment: ["RABBITMQ_AMQP_ENDPOINT": "amqps://u:p@mq.example.com:5671"], arguments: ["--allow-mutative-tools"]))
    #expect(tls.connection.url.absoluteString == "https://mq.example.com:443")
    #expect(!tls.readOnly)
    let plain = try #require(RabbitConnection.from(environment: ["RABBITMQ_AMQP_ENDPOINT": "amqp://localhost"], arguments: []))
    #expect(plain.connection.url.absoluteString == "http://localhost:15672")
    #expect(plain.connection.user == "guest")
    let port = try #require(RabbitConnection.from(environment: ["RABBITMQ_AMQP_ENDPOINT": "amqps://u:p@h"], arguments: ["--management-port", "15671"]))
    #expect(port.connection.url.absoluteString == "https://h:15671")
    #expect(RabbitConnection.from(environment: ["RABBITMQ_AMQP_ENDPOINT": "redis://h"], arguments: []) == nil)
    #expect(RabbitConnection.from(environment: [:], arguments: []) == nil)
}

@Test func pathSegmentsEscapeTheSlashOfTheDefaultVhost() {
    #expect(RabbitClient.segment("/") == "%2F")
    #expect(RabbitClient.segment("orders.v1 new") == "orders.v1%20new")
    #expect(RabbitClient.exchangeSegment("") == "amq.default")
}

@Test func aQueueIsReadFromItsJSON() throws {
    let json = try #require(try JSONSerialization.jsonObject(with: Data("""
    {"name":"orders","vhost":"/","type":"quorum","state":"running","messages_ready":3,"messages_unacknowledged":1,"messages":4,
     "consumers":2,"durable":true,"auto_delete":false,"exclusive":false,"arguments":{"x-queue-type":"quorum","x-max-length":1000},
     "message_stats":{"publish_details":{"rate":1.5},"deliver_get_details":{"rate":0.5}},"node":"rabbit@a"}
    """.utf8)) as? [String: Any])
    let queue = RabbitClient.queue(json)
    #expect(queue.name == "orders" && queue.type == "quorum" && queue.ready == 3 && queue.unacked == 1 && queue.messages == 4)
    #expect(queue.publishRate == 1.5 && queue.deliverRate == 0.5)
    #expect(queue.arguments == ["x-queue-type": "quorum", "x-max-length": "1000"])
}

/// Against a running RabbitMQ: `STUDIO_RABBIT_LIVE=http://guest:guest@127.0.0.1:15672`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_RABBIT_LIVE"] != nil))
func aLiveBrokerTakesAMessageAndGivesItBack() async throws {
    let live = try #require(ProcessInfo.processInfo.environment["STUDIO_RABBIT_LIVE"])
    let connection = try #require(RabbitConnection.from(environment: ["RABBITMQ_MANAGEMENT_ENDPOINT": live], arguments: ["--allow-mutative-tools"])).connection
    let queueName = "studio-test-\(UUID().uuidString.prefix(8))"
    let base = connection.url.absoluteString + "/api/queues/%2F/" + queueName
    var declare = URLRequest(url: try #require(URL(string: base)))
    declare.httpMethod = "PUT"
    declare.httpBody = Data(#"{"durable":true,"auto_delete":false}"#.utf8)
    declare.setValue("application/json", forHTTPHeaderField: "Content-Type")
    declare.setValue("Basic " + Data("\(connection.user):\(connection.password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
    _ = try await URLSession.shared.data(for: declare)
    defer {
        var remove = declare
        remove.httpMethod = "DELETE"
        remove.httpBody = nil
        let request = remove
        Task { _ = try? await URLSession.shared.data(for: request) }
    }

    let client = RabbitClient(connection)
    let overview = try await client.overview()
    #expect(!overview.version.isEmpty)
    #expect(try await client.publish(exchange: "", vhost: "/", routingKey: queueName, payload: "{\"id\":1}", contentType: "application/json", headers: ["source": "test"]))
    #expect(try await client.exchanges().contains { $0.name == "" && $0.vhost == "/" })
    let peeked = try await client.peek(queue: queueName, vhost: "/", count: 5)
    #expect(peeked.count == 1)
    #expect(String(decoding: peeked.first?.payload ?? Data(), as: UTF8.self) == "{\"id\":1}")
    #expect(peeked.first?.properties["content_type"] == "application/json")
    #expect(peeked.first?.properties["header: source"] == "test")
    // Peeked messages stay.
    let again = try await client.peek(queue: queueName, vhost: "/", count: 5)
    #expect(again.first?.redelivered == true)
    #expect(try await client.bindings(ofQueue: queueName, vhost: "/").contains { $0.source == "" && $0.routingKey == queueName })
    try await client.purge(queue: queueName, vhost: "/")
    #expect(try await client.peek(queue: queueName, vhost: "/", count: 5).isEmpty)
}
