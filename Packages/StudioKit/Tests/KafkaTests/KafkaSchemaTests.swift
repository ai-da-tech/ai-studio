import Foundation
@testable import Kafka
import Testing

/// Messages written with a schema registry's schemas, read back as JSON in the schema's field order.
struct KafkaSchemaTests {
    @Test func avroRecordWithEveryKindOfField() throws {
        let schema = """
        {"type":"record","name":"User","namespace":"shop","fields":[
          {"name":"name","type":"string"},
          {"name":"age","type":"int"},
          {"name":"email","type":["null","string"]},
          {"name":"tags","type":{"type":"array","items":"string"}},
          {"name":"attrs","type":{"type":"map","values":"long"}},
          {"name":"kind","type":{"type":"enum","name":"Kind","symbols":["A","B"]}},
          {"name":"price","type":{"type":"bytes","logicalType":"decimal","precision":6,"scale":2}},
          {"name":"at","type":{"type":"long","logicalType":"timestamp-millis"}},
          {"name":"again","type":"Kind"}
        ]}
        """
        guard case .avro(let type, let names) = try KafkaSchema.parse(schema, kind: "AVRO") else { Issue.record("not Avro"); return }
        let bytes: [UInt8] = [0x06] + Array("Ann".utf8) + [0x3C, 0x02, 0x06] + Array("a@b".utf8)
            + [0x04, 0x02, UInt8(ascii: "x"), 0x02, UInt8(ascii: "y"), 0x00]
            + [0x02, 0x02, UInt8(ascii: "k"), 0x0A, 0x00]
            + [0x02, 0x04, 0xFF, 0x6A, 0xD0, 0x0F, 0x00]
        var reader = KafkaAvroReader(data: Data(bytes), names: names)
        let value = try reader.read(type)
        #expect(value.text() == #"{"name":"Ann","age":30,"email":"a@b","tags":["x","y"],"attrs":{"k":5},"kind":"B","price":"-1.50","at":"1970-01-01T00:00:01.000Z","again":"A"}"#)
        #expect(reader.index == bytes.count)
        #expect(KafkaAvroReader.decimal(Data([0x30, 0x39]), scale: 3) == "12.345")
        #expect(KafkaAvroReader.decimal(Data([0x05]), scale: 3) == "0.005")
    }

    @Test func protobufMessageWithNestedEnumsMapsAndUnknownFields() throws {
        let schema = """
        syntax = "proto3";
        package shop;
        import "google/protobuf/timestamp.proto";
        // An order.
        message Order {
          string id = 1;
          repeated int32 qty = 2 [packed = true];
          Status status = 3;
          Item item = 4;
          map<string, int64> meta = 5;
          oneof payment { string card = 6; string cash = 7; }
          enum Status { NEW = 0; PAID = 1; }
          message Item { string sku = 1; double price = 2; }
          reserved 8;
        }
        message Other { int32 x = 1; }
        """
        guard case .protobuf(let file) = try KafkaSchema.parse(schema, kind: "PROTOBUF") else { Issue.record("not Protobuf"); return }
        #expect(file.message(at: [0])?.fullName == "shop.Order")
        #expect(file.message(at: [0, 0])?.fullName == "shop.Order.Item")
        #expect(file.message(at: [1])?.fullName == "shop.Other")
        let bytes: [UInt8] = [0x00]
            + [0x0A, 0x02, UInt8(ascii: "o"), UInt8(ascii: "1")]
            + [0x12, 0x02, 0x01, 0x02]
            + [0x18, 0x01]
            + [0x22, 0x0C, 0x0A, 0x01, UInt8(ascii: "s"), 0x11, 0, 0, 0, 0, 0, 0, 0x04, 0x40]
            + [0x2A, 0x05, 0x0A, 0x01, UInt8(ascii: "a"), 0x10, 0x07]
            + [0x3A, 0x02, UInt8(ascii: "1"), UInt8(ascii: "0")]
            + [0x48, 0x2A]
        var reader = KafkaProtoReader(data: Data(bytes))
        #expect(try reader.messageIndexes() == [0])
        let value = try reader.read(try #require(file.message(at: [0])), in: file)
        #expect(value.text() == #"{"id":"o1","qty":[1,2],"status":"PAID","item":{"sku":"s","price":2.5},"meta":{"a":7},"cash":"10","9":42}"#)
    }

    @Test func confluentFramingAndJSONKeepTheirOrder() throws {
        #expect(KafkaSchemaRegistry.isFramed(Data([0, 0, 0, 0, 7, 1])))
        #expect(!KafkaSchemaRegistry.isFramed(Data("{\"a\":1}".utf8)))
        let json = try #require(KafkaJSON.parse(Data(#"{"z":1,"a":[true,null,"x\"y"],"m":{"b":2.50}}"#.utf8)))
        #expect(json.text() == #"{"z":1,"a":[true,null,"x\"y"],"m":{"b":2.50}}"#)
        #expect(json.text(pretty: true).hasPrefix("{\n  \"z\": 1,\n  \"a\": [\n    true,"))
        #expect(KafkaSchemaRegistrySettings.from(environment: ["SCHEMA_REGISTRY_ENDPOINT": "http://localhost:8081", "SCHEMA_REGISTRY_API_KEY": "k"])
                == KafkaSchemaRegistrySettings(url: URL(string: "http://localhost:8081")!, user: "k"))
    }
}

/// Against a Kafka and a Confluent Schema Registry with messages written by Confluent's console producers:
/// `STUDIO_KAFKA_REGISTRY=localhost:9092|http://localhost:8081`, topics avro-users (two users), proto-orders
/// (one order) and json-things (one thing) — the producers' own encodings, read back.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KAFKA_REGISTRY"] != nil))
func aLiveRegistrysMessagesReadAsJSON() async throws {
    let parts = try #require(ProcessInfo.processInfo.environment["STUDIO_KAFKA_REGISTRY"]).split(separator: "|").map(String.init)
    let connection = try #require(KafkaConnection.from(environment: ["BOOTSTRAP_SERVERS": parts[0], "SCHEMA_REGISTRY_ENDPOINT": parts[1]], arguments: []))
    let client = KafkaClient(connection)
    defer { Task { await client.close() } }
    func values(_ name: String) async throws -> [KafkaDecoded] {
        let topic = try #require(try await client.cluster().topics.first { $0.name == name })
        var found: [KafkaDecoded] = []
        for record in try await client.read(topic, partition: nil, from: .oldest, limit: 10).records.sorted(by: { $0.offset < $1.offset }) {
            guard case .success(let decoded)? = await client.schemaDecoded(record.value) else { Issue.record("\(name) \(record.offset) not decoded"); continue }
            found.append(decoded)
        }
        return found
    }
    let users = try await values("avro-users")
    #expect(users.map(\.kind) == ["AVRO", "AVRO"])
    #expect(users.first?.value.text() == #"{"name":"Ann","age":30,"email":"ann@example.com","tags":["x","y"],"attrs":{"k":5},"kind":"B","score":2.5,"at":"1970-01-01T00:00:01.000Z"}"#)
    #expect(users.last?.value.text() == #"{"name":"Борис","age":41,"email":null,"tags":[],"attrs":{},"kind":"A","score":-0.25,"at":"2025-12-07T09:33:20.000Z"}"#)
    let orders = try await values("proto-orders")
    #expect(orders.first?.kind == "PROTOBUF")
    #expect(orders.first?.value.text() == #"{"id":"o1","qty":[1,2,3],"status":"PAID","item":{"sku":"s-9","price":2.5},"meta":{"a":7}}"#)
    let things = try await values("json-things")
    #expect(things.first?.kind == "JSON" && things.first?.value.text() == #"{"id":7,"name":"Ann"}"#)
}
