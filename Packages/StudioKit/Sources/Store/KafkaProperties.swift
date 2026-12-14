import Foundation

/// A Kafka client's settings as clients keep them — `client.properties` of the Java client, librdkafka's
/// properties, or what an admin sends: the brokers (as `bootstrap.servers=` or a bare line of `host:port`s), the
/// security protocol, the SASL mechanism, the user and password inside `sasl.jaas.config` or as `sasl.username` and
/// `sasl.password`, certificates, OAuth and the schema registry — turned into the Kafka server's fields.
public enum KafkaProperties {
    public struct Parsed: Equatable, Sendable {
        /// The Kafka preset's fields, by their ids.
        public var values: [String: String] = [:]
        /// Properties read but not used, by name: the client has no field for them.
        public var ignored: [String] = []
    }

    /// Nil when the text has no brokers and no Kafka property at all.
    public static func parse(_ text: String) -> Parsed? {
        var parsed = Parsed()
        var properties: [(String, String)] = []
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix("!") else { continue }
            // `host:9092,…` looks like `key:value` too: a list of brokers is taken first.
            if isBrokerList(line) {
                parsed.values["BOOTSTRAP_SERVERS"] = brokers(line)
            } else if let equals = line.firstIndex(where: { $0 == "=" || $0 == ":" }), line[..<equals].contains("."),
                      !line[..<equals].trimmingCharacters(in: .whitespaces).contains(" ") {
                let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                properties.append((key, value))
            }
        }
        let fields: [String: String] = [
            "bootstrap.servers": "BOOTSTRAP_SERVERS", "metadata.broker.list": "BOOTSTRAP_SERVERS",
            "security.protocol": "KAFKA_SECURITY_PROTOCOL", "sasl.mechanism": "KAFKA_SASL_MECHANISM", "sasl.mechanisms": "KAFKA_SASL_MECHANISM",
            "sasl.username": "KAFKA_API_KEY", "sasl.password": "KAFKA_API_SECRET",
            "sasl.oauthbearer.token.endpoint.url": "KAFKA_SASL_OAUTHBEARER_TOKEN_ENDPOINT_URL",
            "sasl.oauthbearer.client.id": "KAFKA_API_KEY", "sasl.oauthbearer.client.secret": "KAFKA_API_SECRET",
            "sasl.oauthbearer.scope": "KAFKA_SASL_OAUTHBEARER_SCOPE", "sasl.oauthbearer.extensions": "KAFKA_SASL_OAUTHBEARER_EXTENSIONS",
            "ssl.ca.location": "KAFKA_SSL_CA_LOCATION", "ssl.certificate.location": "KAFKA_SSL_CERTIFICATE_LOCATION",
            "ssl.key.location": "KAFKA_SSL_KEY_LOCATION", "ssl.key.password": "KAFKA_SSL_KEY_PASSWORD",
            "ssl.keystore.location": "KAFKA_SSL_KEYSTORE_LOCATION", "ssl.keystore.password": "KAFKA_SSL_KEYSTORE_PASSWORD",
            "schema.registry.url": "SCHEMA_REGISTRY_ENDPOINT",
        ]
        for (key, value) in properties {
            if let field = fields[key] {
                parsed.values[field] = field == "BOOTSTRAP_SERVERS" ? brokers(value)
                    : ["KAFKA_SECURITY_PROTOCOL", "KAFKA_SASL_MECHANISM"].contains(field) ? value.uppercased() : value
            } else if key == "sasl.jaas.config" {
                if let user = jaas("username", in: value) { parsed.values["KAFKA_API_KEY"] = user }
                if let password = jaas("password", in: value) { parsed.values["KAFKA_API_SECRET"] = password }
                // A JAAS module names the mechanism when the file doesn't.
                if parsed.values["KAFKA_SASL_MECHANISM"] == nil {
                    if value.contains("ScramLoginModule") { parsed.values["KAFKA_SASL_MECHANISM"] = "SCRAM-SHA-512" }
                    else if value.contains("PlainLoginModule") { parsed.values["KAFKA_SASL_MECHANISM"] = "PLAIN" }
                    else if value.contains("OAuthBearerLoginModule") { parsed.values["KAFKA_SASL_MECHANISM"] = "OAUTHBEARER" }
                }
            } else if key == "basic.auth.user.info" || key == "schema.registry.basic.auth.user.info" {
                let parts = value.split(separator: ":", maxSplits: 1).map(String.init)
                parsed.values["SCHEMA_REGISTRY_API_KEY"] = parts.first
                if parts.count > 1 { parsed.values["SCHEMA_REGISTRY_API_SECRET"] = parts[1] }
            } else {
                parsed.ignored.append(key)
            }
        }
        // An explicit mechanism wins over the JAAS module's guess, whatever the order of the lines.
        if let mechanism = properties.last(where: { $0.0 == "sasl.mechanism" || $0.0 == "sasl.mechanisms" })?.1 {
            parsed.values["KAFKA_SASL_MECHANISM"] = mechanism.uppercased()
        }
        guard !parsed.values.isEmpty else { return nil }
        return parsed
    }

    /// `host:port` items, comma or space separated, nothing else.
    static func isBrokerList(_ line: String) -> Bool {
        let items = line.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" })
        return !items.isEmpty && items.allSatisfy { item in
            guard let colon = item.lastIndex(of: ":"), let port = Int(item[item.index(after: colon)...]), (1...65535).contains(port) else { return false }
            let host = item[..<colon].replacingOccurrences(of: "SASL_PLAINTEXT://", with: "").replacingOccurrences(of: "PLAINTEXT://", with: "")
                .replacingOccurrences(of: "SASL_SSL://", with: "").replacingOccurrences(of: "SSL://", with: "")
            return !host.isEmpty && host.allSatisfy { $0.isLetter || $0.isNumber || "-._[]:".contains($0) }
        }
    }

    /// Brokers as the field takes them: comma separated, without the listener's scheme.
    static func brokers(_ value: String) -> String {
        value.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" }).map { item in
            var item = String(item)
            if let scheme = item.range(of: "://") { item = String(item[scheme.upperBound...]) }
            return item
        }.joined(separator: ",")
    }

    /// `username='x'`, `username="x"` or `username=x` inside a JAAS line.
    static func jaas(_ name: String, in config: String) -> String? {
        let pattern = "\\b" + NSRegularExpression.escapedPattern(for: name) + "\\s*=\\s*(?:'([^']*)'|\"([^\"]*)\"|([^\\s;]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: config, range: NSRange(config.startIndex..., in: config)) else { return nil }
        for group in 1...3 {
            if let range = Range(match.range(at: group), in: config) { return String(config[range]) }
        }
        return nil
    }
}
