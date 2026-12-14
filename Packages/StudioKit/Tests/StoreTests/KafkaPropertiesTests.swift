import Testing
@testable import Store

@Suite struct KafkaPropertiesTests {
    @Test func anAdminsClientPropertiesFillTheFields() throws {
        let parsed = try #require(KafkaProperties.parse("""
        kafka-0.example.test:9092,kafka-1.example.test:9092
        sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required username='reader' password='s3cr=t;x';
        sasl.mechanism=SCRAM-SHA-512
        security.protocol=SASL_PLAINTEXT
        """))
        #expect(parsed.values == [
            "BOOTSTRAP_SERVERS": "kafka-0.example.test:9092,kafka-1.example.test:9092",
            "KAFKA_API_KEY": "reader", "KAFKA_API_SECRET": "s3cr=t;x",
            "KAFKA_SASL_MECHANISM": "SCRAM-SHA-512", "KAFKA_SECURITY_PROTOCOL": "SASL_PLAINTEXT",
        ])
        #expect(parsed.ignored.isEmpty)
    }

    @Test func librdkafkaNamesCommentsAndTheRegistry() throws {
        let parsed = try #require(KafkaProperties.parse("""
        # Confluent Cloud
        bootstrap.servers=SASL_SSL://pkc-1.example.test:9092
        security.protocol = sasl_ssl
        sasl.mechanisms=PLAIN
        sasl.username=KEY
        sasl.password=SECRET
        schema.registry.url=https://psrc.example.test
        basic.auth.user.info=SRKEY:SR:SECRET
        session.timeout.ms=45000
        ssl.ca.location=/etc/kafka/ca.pem
        """))
        #expect(parsed.values["BOOTSTRAP_SERVERS"] == "pkc-1.example.test:9092")
        #expect(parsed.values["KAFKA_SECURITY_PROTOCOL"] == "SASL_SSL" && parsed.values["KAFKA_SASL_MECHANISM"] == "PLAIN")
        #expect(parsed.values["KAFKA_API_KEY"] == "KEY" && parsed.values["KAFKA_API_SECRET"] == "SECRET")
        #expect(parsed.values["SCHEMA_REGISTRY_ENDPOINT"] == "https://psrc.example.test")
        #expect(parsed.values["SCHEMA_REGISTRY_API_KEY"] == "SRKEY" && parsed.values["SCHEMA_REGISTRY_API_SECRET"] == "SR:SECRET")
        #expect(parsed.values["KAFKA_SSL_CA_LOCATION"] == "/etc/kafka/ca.pem")
        #expect(parsed.ignored == ["session.timeout.ms"])
    }

    @Test func theJaasModuleNamesTheMechanismWhenTheFileDoesnt() throws {
        let parsed = try #require(KafkaProperties.parse(#"sasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required username="u" password="p";"#))
        #expect(parsed.values == ["KAFKA_API_KEY": "u", "KAFKA_API_SECRET": "p", "KAFKA_SASL_MECHANISM": "PLAIN"])
    }

    @Test func textThatIsntKafkaGivesNothing() {
        #expect(KafkaProperties.parse("hello world\njust words") == nil)
        #expect(KafkaProperties.parse("") == nil)
    }
}
