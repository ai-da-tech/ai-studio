import Foundation
@testable import Kafka
import Testing

@Test func crc32cMatchesTheCheckValue() {
    #expect(CRC32C.checksum(Data("123456789".utf8)) == 0xE306_9283)
}

@Test func murmur2HashesAsTheJavaClient() {
    // Kafka's own UtilsTest cases.
    let cases: [(String, Int32)] = [
        ("21", -973_932_308), ("foobar", -790_332_482), ("a-little-bit-long-string", -985_981_536),
        ("a-little-bit-longer-string", -1_486_304_829), ("lkjh234lh9fiuh90y23oiuhsafujhadof229phr9h19h89h8", -58_897_971), ("abc", 479_470_107),
    ]
    for (text, hash) in cases { #expect(Murmur2.hash(Data(text.utf8)) == hash, "\(text)") }
}

@Test func varintsRoundTrip() throws {
    var writer = KafkaWriter()
    let values: [Int64] = [0, -1, 1, 63, -64, 64, 300, -300, Int64(Int32.max), Int64.min / 2]
    for value in values { writer.varint(value) }
    var reader = KafkaReader(writer.data)
    for value in values { #expect(try reader.varint() == value) }
}

@Test func scramFollowsRFC7677() throws {
    var scram = KafkaSCRAM(hash: .sha256, user: "user", password: "pencil", nonce: "rOprNGfwEbeRWgbNEkqO")
    #expect(scram.first == "n,,n=user,r=rOprNGfwEbeRWgbNEkqO")
    let final = try scram.final(for: "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096")
    #expect(final == "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=")
    #expect(scram.verify("v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="))
    #expect(!scram.verify("v=AAAA"))
}

@Test func aBatchRoundTrips() throws {
    let headers = [KafkaHeader(key: "trace", value: Data("t1".utf8)), KafkaHeader(key: "empty", value: nil)]
    let batch = KafkaRecordBatch.encode(key: Data("k".utf8), value: Data("{\"a\":1}".utf8), headers: headers, timestamp: Date(timeIntervalSince1970: 1_700_000_000))
    let set = try KafkaRecordBatch.decode(batch, partition: 2)
    let record = try #require(set.records.first)
    #expect(set.records.count == 1 && set.next == 1)
    #expect(record.partition == 2 && record.offset == 0)
    #expect(record.key == Data("k".utf8) && record.value == Data("{\"a\":1}".utf8))
    #expect(record.headers == headers)
    #expect(record.timestamp == Date(timeIntervalSince1970: 1_700_000_000))
    // The CRC covers attributes onwards.
    var reader = KafkaReader(batch)
    _ = try reader.take(17)
    let crc = try reader.uint32()
    #expect(crc == CRC32C.checksum(batch.subdata(in: 21..<batch.count)))
}

@Test func aCutBatchWaitsForTheNextFetch() throws {
    let batch = KafkaRecordBatch.encode(key: nil, value: Data("x".utf8), headers: [], timestamp: .now)
    let set = try KafkaRecordBatch.decode(batch + batch.prefix(30), partition: 0)
    #expect(set.records.count == 1)
}

@Test func snappyBlocksAndXerialFramesDecode() throws {
    let block: [UInt8] = [0x08, 0x0C, 0x61, 0x62, 0x63, 0x64, 0x01, 0x04]
    #expect(try KafkaCodecs.snappy(Data(block)) == Data("abcdabcd".utf8))
    var framed: [UInt8] = [0x82, 0x53, 0x4E, 0x41, 0x50, 0x50, 0x59, 0x00, 0, 0, 0, 1, 0, 0, 0, 1]
    framed += [0, 0, 0, UInt8(block.count)] + block + [0, 0, 0, UInt8(block.count)] + block
    #expect(try KafkaCodecs.snappy(Data(framed)) == Data("abcdabcdabcdabcd".utf8))
}

@Test func lz4FramesDecode() throws {
    let block: [UInt8] = [0x40, 0x61, 0x62, 0x63, 0x64, 0x04, 0x00, 0x20, 0x78, 0x79]
    var frame: [UInt8] = [0x04, 0x22, 0x4D, 0x18, 0x60, 0x40, 0x82]
    frame += [UInt8(block.count), 0, 0, 0] + block
    frame += [3, 0, 0, 0x80] + Array("end".utf8)
    frame += [0, 0, 0, 0]
    #expect(String(decoding: try KafkaCodecs.lz4Frame(Data(frame)), as: UTF8.self) == "abcdabcdxyend")
}

@Test func gzipDecodes() throws {
    let text = String(repeating: "Kafka gzip ", count: 200)
    let deflated = try (Data(text.utf8) as NSData).compressed(using: .zlib) as Data
    let gzip = Data([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF]) + deflated + Data(repeating: 0, count: 8)
    #expect(try KafkaCodecs.gunzip(gzip) == Data(text.utf8))
}

@Test func confluentsEnvironmentAndConfigAreRead() throws {
    let cloud = try #require(KafkaConnection.from(environment: ["BOOTSTRAP_SERVERS": "pkc-1.confluent.cloud:9092", "KAFKA_API_KEY": "K", "KAFKA_API_SECRET": "S"], arguments: []))
    #expect(cloud == KafkaConnection(brokers: ["pkc-1.confluent.cloud:9092"], security: .saslSSL, mechanism: .plain, user: "K", password: "S"))
    let local = try #require(KafkaConnection.from(environment: ["BOOTSTRAP_SERVERS": "a:9092, b:9092"], arguments: []))
    #expect(local.brokers == ["a:9092", "b:9092"] && local.security == .plaintext)

    let yaml = """
    connections:
      # the cluster
      prod-like:
        type: direct
        kafka:
          bootstrap_servers: "broker-1:9093,broker-2:9093"
          auth:
            type: api_key
            key: svc
            secret: ${KAFKA_SECRET}
          extra_properties:
            security.protocol: SASL_SSL
            sasl.mechanisms: SCRAM-SHA-512
      other:
        kafka:
          bootstrap_servers: other:9092
    """
    let found = try #require(KafkaConnection.from(environment: ["KAFKA_SECRET": "s3"], arguments: ["-y", "@confluentinc/mcp-confluent", "--config", "/c.yaml"], readFile: { $0 == "/c.yaml" ? yaml : nil }))
    #expect(found == KafkaConnection(brokers: ["broker-1:9093", "broker-2:9093"], security: .saslSSL, mechanism: .scramSHA512, user: "svc", password: "s3"))
    #expect(KafkaConnection.from(environment: [:], arguments: []) == nil)
}

@Test func consumerAssignmentsAreRead() {
    var writer = KafkaWriter()
    writer.int16(0)
    writer.array(["orders"]) { writer, topic in
        writer.string(topic)
        writer.array([Int32(0), 2]) { $0.int32($1) }
    }
    writer.bytes(nil)
    #expect(KafkaClient.assignment(writer.data) == ["orders": [0, 2]])
    #expect(KafkaClient.split("broker:9093") == ("broker", 9093))
    #expect(KafkaClient.split("broker") == ("broker", 9092))
}

/// Against a running Kafka: `STUDIO_KAFKA_LIVE=127.0.0.1:9092|topic|group`, the topic holding messages written
/// with gzip, snappy, lz4 and zstd, and the group having committed offsets on it.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KAFKA_LIVE"] != nil))
func aLiveClusterIsRead() async throws {
    let parts = try #require(ProcessInfo.processInfo.environment["STUDIO_KAFKA_LIVE"]).split(separator: "|").map(String.init)
    let client = KafkaClient(KafkaConnection(brokers: [parts[0]], security: .plaintext))
    let cluster = try await client.cluster()
    let topic = try #require(cluster.topics.first { $0.name == parts[1] })
    #expect(!cluster.brokers.isEmpty)

    let written = try await client.produce(topic, key: Data("key-1".utf8), value: Data("{\"from\":\"ai-studio\"}".utf8), headers: [KafkaHeader(key: "h", value: Data("v".utf8))])
    #expect(written.partition == Murmur2.partition(for: Data("key-1".utf8), count: topic.partitions.count))
    let newest = try await client.read(topic, from: .newest, limit: 50)
    let mine = try #require(newest.records.first { $0.partition == written.partition && $0.offset == written.offset })
    #expect(mine.value == Data("{\"from\":\"ai-studio\"}".utf8) && mine.headers.first?.key == "h")

    let oldest = try await client.read(topic, from: .oldest, limit: 1000)
    let codecs = Set(oldest.records.map(\.compression.name))
    #expect(codecs.isSuperset(of: ["gzip", "snappy", "lz4"]), "\(codecs)")
    if KafkaZstandard.executable != nil {
        #expect(codecs.contains("zstd") && oldest.unread == 0)
    } else {
        #expect(oldest.unread > 0 && oldest.unreadReasons == ["zstd"])
    }
    let held = try await client.offsets(of: [topic])[topic.name] ?? [:]
    #expect(held.values.reduce(0) { $0 + $1.count } == Int64(oldest.records.count + oldest.unread))

    let from = try await client.read(topic, partition: written.partition, from: .offset(written.offset), limit: 10)
    #expect(from.records.first?.offset == written.offset)

    let groups = try await client.groups()
    #expect(groups.contains { $0.name == parts[2] })
    let group = try await client.group(parts[2])
    #expect(!(group.committed[topic.name] ?? [:]).isEmpty)
    let configs = try await client.configuration(of: topic.name)
    #expect(configs.contains { $0.name == "retention.ms" })
    await client.close()
}

/// Against a Kafka with a SASL_PLAINTEXT listener: `STUDIO_KAFKA_SASL=127.0.0.1:9094`, PLAIN user alice
/// (alice-secret) and SCRAM-SHA-512 user bob (bob-secret).
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KAFKA_SASL"] != nil))
func aLiveClusterSignsIn() async throws {
    let address = try #require(ProcessInfo.processInfo.environment["STUDIO_KAFKA_SASL"])
    for (mechanism, user, password) in [(KafkaConnection.Mechanism.plain, "alice", "alice-secret"), (.scramSHA512, "bob", "bob-secret")] {
        let client = KafkaClient(KafkaConnection(brokers: [address], security: .saslPlaintext, mechanism: mechanism, user: user, password: password))
        let cluster = try await client.cluster()
        #expect(cluster.topics.contains { $0.name == "secured" }, "\(mechanism)")
        await client.close()
    }
    let wrong = KafkaClient(KafkaConnection(brokers: [address], security: .saslPlaintext, mechanism: .scramSHA512, user: "bob", password: "nope"))
    await #expect(throws: (any Error).self) { _ = try await wrong.cluster() }
}

/// Against a Kafka whose SSL listener wants a client certificate, signed by its own authority:
/// `STUDIO_KAFKA_MTLS=localhost:9093|folder`, the folder holding `ca.pem`, `client.pem` and `client.key`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KAFKA_MTLS"] != nil))
func aLiveClusterTakesTheClientsCertificate() async throws {
    let parts = try #require(ProcessInfo.processInfo.environment["STUDIO_KAFKA_MTLS"]).split(separator: "|").map(String.init)
    let (address, folder) = (parts[0], parts[1])
    let tls = KafkaConnection.TLS(authorities: folder + "/ca.pem", certificate: folder + "/client.pem", key: folder + "/client.key")
    let client = KafkaClient(KafkaConnection(brokers: [address], security: .ssl, tls: tls))
    let cluster = try await client.cluster()
    #expect(!cluster.brokers.isEmpty)
    await client.close()
    // Without the certificate the broker turns the connection away; without the authority its certificate isn't trusted.
    for refused in [KafkaConnection.TLS(authorities: folder + "/ca.pem"), KafkaConnection.TLS(certificate: folder + "/client.pem", key: folder + "/client.key")] {
        let other = KafkaClient(KafkaConnection(brokers: [address], security: .ssl, tls: refused))
        await #expect(throws: (any Error).self) { _ = try await other.cluster() }
        await other.close()
    }
    // The same settings as the MCP server and the Databases page read them.
    let read = try #require(KafkaConnection.from(environment: ["BOOTSTRAP_SERVERS": address, "KAFKA_SECURITY_PROTOCOL": "SSL",
                                                               "KAFKA_SSL_CA_LOCATION": folder + "/ca.pem",
                                                               "KAFKA_SSL_CERTIFICATE_LOCATION": folder + "/client.pem",
                                                               "KAFKA_SSL_KEY_LOCATION": folder + "/client.key"], arguments: []))
    #expect(read.tls == tls)
}

/// Against a Kafka whose SASL_PLAINTEXT listener takes OAUTHBEARER and checks tokens as unsecured JWTs, and a
/// client-credentials token endpoint that answers studio-client/studio-secret:
/// `STUDIO_KAFKA_OAUTH=localhost:9095|http://127.0.0.1:8180/token`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KAFKA_OAUTH"] != nil))
func aLiveClusterTakesAnOAuthToken() async throws {
    let parts = try #require(ProcessInfo.processInfo.environment["STUDIO_KAFKA_OAUTH"]).split(separator: "|").map(String.init)
    let (address, endpoint) = (parts[0], try #require(URL(string: parts[1])))
    // An unsecured token, as for a development cluster.
    let unsecured = KafkaClient(KafkaConnection(brokers: [address], security: .saslPlaintext, mechanism: .oauthBearer, oauth: .init(principal: "admin")))
    #expect(try await !unsecured.cluster().brokers.isEmpty)
    await unsecured.close()
    // From the OAuth server, the client's id and secret given as the user and password, as the catalog's fields do.
    let granted = try #require(KafkaConnection.from(environment: ["BOOTSTRAP_SERVERS": address, "KAFKA_SECURITY_PROTOCOL": "SASL_PLAINTEXT",
                                                                  "KAFKA_SASL_MECHANISM": "OAUTHBEARER", "KAFKA_API_KEY": "studio-client",
                                                                  "KAFKA_API_SECRET": "studio-secret",
                                                                  "KAFKA_SASL_OAUTHBEARER_TOKEN_ENDPOINT_URL": endpoint.absoluteString], arguments: []))
    let client = KafkaClient(granted)
    #expect(try await !client.cluster().brokers.isEmpty)
    await client.close()
    // A wrong secret: the OAuth server says why; a token that isn't one: the broker refuses it.
    let wrongSecret = KafkaClient(KafkaConnection(brokers: [address], security: .saslPlaintext, mechanism: .oauthBearer, user: "studio-client",
                                                  password: "nope", oauth: .init(tokenEndpoint: endpoint)))
    await #expect(throws: (any Error).self) { _ = try await wrongSecret.cluster() }
    let garbage = KafkaClient(KafkaConnection(brokers: [address], security: .saslPlaintext, mechanism: .oauthBearer, password: "not-a-token"))
    await #expect(throws: (any Error).self) { _ = try await garbage.cluster() }
}

@Test func oauthSettingsReadAsLibrdkafkaNamesThem() throws {
    let yaml = """
    connections:
      cloud:
        kafka:
          bootstrap_servers: pkc-1.example.com:9092
          extra_properties:
            security.protocol: SASL_SSL
            sasl.mechanisms: OAUTHBEARER
            sasl.oauthbearer.token.endpoint.url: https://login.example.com/oauth2/token
            sasl.oauthbearer.client.id: app
            sasl.oauthbearer.client.secret: s3cret
            sasl.oauthbearer.scope: kafka
            sasl.oauthbearer.extensions: logicalCluster=lkc-1,identityPoolId=pool-2
    """
    let connection = try #require(KafkaConnection.fromConfig(yaml, environment: [:]))
    #expect(connection.mechanism == .oauthBearer && connection.security == .saslSSL)
    #expect(connection.oauth == .init(tokenEndpoint: URL(string: "https://login.example.com/oauth2/token"), clientID: "app", clientSecret: "s3cret",
                                      scope: "kafka", extensions: ["logicalCluster": "lkc-1", "identityPoolId": "pool-2"]))
    let dev = try #require(KafkaConnection.from(environment: ["BOOTSTRAP_SERVERS": "b:9092", "KAFKA_SASL_MECHANISM": "oauthbearer",
                                                              "KAFKA_SECURITY_PROTOCOL": "SASL_PLAINTEXT",
                                                              "KAFKA_SASL_OAUTHBEARER_CONFIG": "principal=admin scope=read"], arguments: []))
    #expect(dev.oauth.principal == "admin" && dev.oauth.scope == "read")
    let token = KafkaBroker.unsecuredToken(principal: "admin", scope: nil, now: Date(timeIntervalSince1970: 1000))
    #expect(token == "eyJhbGciOiJub25lIn0.eyJleHAiOjQ2MDAsImlhdCI6MTAwMCwic3ViIjoiYWRtaW4ifQ.")
}

@Test(.enabled(if: KafkaZstandard.executable != nil))
func localZstandardDecoderChecksDataAndOutputSize() throws {
    let frame = try #require(Data(base64Encoded: "KLUv/QRYaQAAc3R1ZGlvIGthZmthChstqH4="))
    let text = Data("studio kafka\n".utf8)
    #expect(try KafkaCodecs.decompress(frame, .zstd) == text)
    #expect(try KafkaZstandard.decode(frame + frame) == text + text)
    #expect(throws: KafkaCodecError.self) { try KafkaZstandard.decode(frame.dropLast()) }
    let repeated = try #require(Data(base64Encoded: "KLUv/QRYTQAAEAAAAQD7K4AFzayF8A=="))
    #expect(throws: KafkaCodecError.self) { try KafkaZstandard.decode(repeated, limit: 128) }
}
