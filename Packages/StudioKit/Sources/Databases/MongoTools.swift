import Foundation

// What the MongoDB page does besides finding: a collection's validation rules, export to a file, the stages of a
// pipeline for the builder — ported from the mongo-compass extension (dataService.ts, validationRules.ts,
// importExport.ts, the aggregation builder).

extension MongoSession {
    /// A collection's validation: the validator in mongosh syntax (empty when there is none), its level and action.
    public struct Validation: Sendable, Equatable {
        public var validator: String
        /// off, moderate or strict.
        public var level: String
        /// error or warn.
        public var action: String

        public init(validator: String = "", level: String = "strict", action: String = "error") {
            self.validator = validator
            self.level = level
            self.action = action
        }
    }

    public func validation(_ database: String, _ collection: String) async throws -> Validation {
        let client = try connectedClient()
        let reply = try await client.run(["listCollections": .int32(1), "filter": .document(["name": .string(collection)])], database: database)
        let options = try await client.documents(reply, database: database, limit: 1).first?["options"]?.document
        let validator = options?["validator"]?.document
        return Validation(validator: validator.map { $0.isEmpty ? "" : BSON.document($0).shell() } ?? "",
                          level: options?["validationLevel"]?.stringValue ?? "strict",
                          action: options?["validationAction"]?.stringValue ?? "error")
    }

    /// Sets the rules with collMod; an empty validator removes them.
    public func setValidation(_ database: String, _ collection: String, _ validation: Validation) async throws {
        var command: BSON.Document = ["collMod": .string(collection)]
        let validator = try MongoShell.document(validation.validator)
        command["validator"] = validator
        if validator.document?.isEmpty == false {
            command["validationLevel"] = .string(validation.level)
            command["validationAction"] = .string(validation.action)
        }
        _ = try await connectedClient().run(command, database: database)
    }

    /// How many documents the validator turns away, counted by the server.
    public func failingValidation(_ database: String, _ collection: String, validator: String) async throws -> Int {
        let rules = try MongoShell.document(validator)
        guard rules.document?.isEmpty == false else { return 0 }
        let reply = try await connectedClient().run(["aggregate": .string(collection),
                                                     "pipeline": .array([.document(["$match": .document(["$nor": .array([rules])])]),
                                                                         .document(["$count": .string("n")])]),
                                                     "cursor": .document([:]), "maxTimeMS": .int64(60_000)], database: database)
        return reply["cursor"]?.document?["firstBatch"]?.array?.first?.document?["n"]?.int ?? 0
    }

    /// A `$jsonSchema` validator written from a sample's schema, as Compass writes it: nested documents with their
    /// properties, arrays of documents with their items, fields every sampled document has required.
    public nonisolated static func validator(from schema: Schema) -> String {
        BSON.document(["$jsonSchema": .document(MongoValidator.jsonSchema(schema.fields))]).shell()
    }

    /// One field's rule of a `$jsonSchema` validator, nested fields by their dotted path.
    public struct ValidationRule: Sendable, Equatable, Identifiable {
        public let path: String
        /// bsonType (or type), several joined with " | "; empty when the rule doesn't say.
        public let types: String
        public let required: Bool
        /// The rest of it in a few words: enum, pattern, ranges, lengths, description.
        public let details: [String]
        public var id: String { path }
    }

    /// The field rules of a validator's `$jsonSchema`, and whether it checks anything besides (a query expression).
    public nonisolated static func rules(of validator: String) -> (rules: [ValidationRule], hasExpression: Bool)? {
        guard !validator.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let document = try? MongoShell.document(validator).document else { return nil }
        let schema = document["$jsonSchema"]?.document
        let hasExpression = document.keys.contains { $0 != "$jsonSchema" }
        guard let schema else { return ([], hasExpression) }
        var rules: [ValidationRule] = []
        func collect(_ schema: BSON.Document, _ prefix: String) {
            let required = Set((schema["required"]?.array ?? []).compactMap(\.stringValue))
            for (name, value) in schema["properties"]?.document?.fields ?? [] {
                guard let rule = value.document else { continue }
                let path = prefix.isEmpty ? name : prefix + "." + name
                let type = rule["bsonType"] ?? rule["type"]
                let types = type?.array?.compactMap(\.stringValue).joined(separator: " | ") ?? type?.stringValue ?? ""
                var details: [String] = []
                if let values = rule["enum"]?.array { details.append("enum " + values.map { $0.shell(width: 0) }.joined(separator: ", ")) }
                if let pattern = rule["pattern"]?.stringValue { details.append("pattern /\(pattern)/") }
                for (key, label) in [("minimum", "≥"), ("maximum", "≤"), ("minLength", "length ≥"), ("maxLength", "length ≤"),
                                     ("minItems", "items ≥"), ("maxItems", "items ≤")] {
                    if let value = rule[key] { details.append("\(label) \(value.shell(width: 0))") }
                }
                if let description = rule["description"]?.stringValue { details.append(description) }
                rules.append(ValidationRule(path: path, types: types, required: required.contains(name), details: details))
                if let nested = rule["properties"] != nil ? rule : nil { collect(nested, path) }
                if let items = rule["items"]?.document, items["properties"] != nil { collect(items, path + ".[]") }
            }
        }
        collect(schema, "")
        return (rules, hasExpression)
    }

    public enum ExportFormat: String, Sendable, CaseIterable {
        /// An array of relaxed Extended JSON documents, as mongoexport --jsonArray writes.
        case json
        /// One relaxed Extended JSON document per line.
        case jsonLines
        /// Nested fields flattened to `a.b` columns.
        case csv
    }

    /// Writes the documents a filter (with projection and sort) or a pipeline finds into `file`, batch by batch.
    /// Returns how many went; `progress` hears the count as it grows.
    public func export(_ database: String, _ collection: String, query: Query?, pipeline: String?, format: ExportFormat, to file: URL,
                       progress: @Sendable (Int) -> Void = { _ in }) async throws -> Int {
        let client = try connectedClient()
        let command: BSON.Document
        if let pipeline {
            command = ["aggregate": .string(collection), "pipeline": .array(try MongoShell.pipeline(pipeline)), "cursor": .document(["batchSize": .int32(1000)])]
        } else {
            let query = query ?? Query()
            var find: BSON.Document = ["find": .string(collection), "filter": try MongoShell.document(query.filter), "batchSize": .int32(1000)]
            let projection = try MongoShell.document(query.project)
            if projection.document?.isEmpty == false { find["projection"] = projection }
            let sort = try MongoShell.sort(query.sort)
            if sort.document?.isEmpty == false { find["sort"] = sort }
            if !query.collation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { find["collation"] = try MongoShell.document(query.collation) }
            command = find
        }
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var count = 0
        var rows: [[(String, BSON)]] = []
        var headers: [String] = []
        var seen: Set<String> = []
        if format == .json { try handle.write(contentsOf: Data("[".utf8)) }
        try await client.eachBatch(try await client.run(command, database: database), database: database) { batch in
            var chunk = ""
            for document in batch {
                switch format {
                case .json: chunk += (count == 0 ? "\n" : ",\n") + BSON.document(document).relaxedEJSON(indent: "  ", depth: 1)
                case .jsonLines: chunk += BSON.document(document).relaxedEJSON() + "\n"
                case .csv:
                    let row = MongoExport.flatten(document)
                    for (key, _) in row where seen.insert(key).inserted { headers.append(key) }
                    rows.append(row)
                }
                count += 1
            }
            if !chunk.isEmpty { try handle.write(contentsOf: Data(chunk.utf8)) }
            progress(count)
            return !Task.isCancelled
        }
        try Task.checkCancellation()
        switch format {
        case .json: try handle.write(contentsOf: Data((count == 0 ? "]\n" : "\n]\n").utf8))
        case .jsonLines: break
        case .csv:
            guard !rows.isEmpty else { break }
            var text = headers.map(MongoExport.csvEscape).joined(separator: ",") + "\n"
            for row in rows {
                let values = Dictionary(row, uniquingKeysWith: { first, _ in first })
                text += headers.map { MongoExport.csvEscape(values[$0].map(MongoExport.csvValue) ?? "") }.joined(separator: ",") + "\n"
                if text.utf8.count > 1 << 20 {
                    try handle.write(contentsOf: Data(text.utf8))
                    text = ""
                }
            }
            try handle.write(contentsOf: Data(text.utf8))
        }
        return count
    }

    /// The pipeline's output after its first `stages` stages: the first `limit` documents, for a stage's preview.
    public func preview(_ database: String, _ collection: String, stages: [String], limit: Int = 10) async throws -> Found {
        try await aggregate(database, collection, pipeline: "[" + stages.joined(separator: ",\n") + "]", limit: limit, maxTimeMS: 60_000)
    }

    /// Field paths of a sample of the collection with the types seen at each, for completion.
    public func fieldPaths(_ database: String, _ collection: String, sampleSize: Int = 200) async throws -> [MongoCompletion.Field] {
        let client = try connectedClient()
        let reply = try await client.run(["aggregate": .string(collection), "pipeline": .array([.document(["$sample": .document(["size": .int32(Int32(sampleSize))])])]),
                                          "cursor": .document([:]), "maxTimeMS": .int64(20_000)], database: database)
        return MongoCompletion.fields(of: try await client.documents(reply, database: database, limit: sampleSize))
    }
}

// MARK: - Validator from a schema

enum MongoValidator {
    static let bsonTypes: [String: String] = [
        "String": "string", "Double": "double", "Int32": "int", "Int64": "long", "Decimal128": "decimal", "Boolean": "bool", "Date": "date",
        "ObjectId": "objectId", "Binary": "binData", "UUID": "binData", "Timestamp": "timestamp", "DBRef": "dbPointer", "JavaScript": "javascript",
        "MinKey": "minKey", "MaxKey": "maxKey", "RegularExpression": "regex", "Array": "array", "Document": "object", "Null": "null",
    ]

    final class Node {
        let name: String
        var field: MongoSession.Schema.Field?
        var children: [Node] = []
        init(_ name: String) { self.name = name }
        func child(_ name: String) -> Node {
            if let found = children.first(where: { $0.name == name }) { return found }
            let made = Node(name)
            children.append(made)
            return made
        }
    }

    static func jsonSchema(_ fields: [MongoSession.Schema.Field]) -> BSON.Document {
        let root = Node("")
        for field in flattened(fields) {
            var node = root
            for part in field.path.split(separator: ".") { node = node.child(String(part)) }
            node.field = field
        }
        var schema: BSON.Document = ["bsonType": .string("object")]
        let (properties, required) = object(root.children)
        schema["properties"] = .document(properties)
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        return schema
    }

    /// Fields with those nested in their types, every path once.
    static func flattened(_ fields: [MongoSession.Schema.Field]) -> [MongoSession.Schema.Field] {
        var seen: Set<String> = []
        var out: [MongoSession.Schema.Field] = []
        func visit(_ field: MongoSession.Schema.Field) {
            if seen.insert(field.path).inserted { out.append(field) }
            for type in field.types { for inner in type.fields ?? [] { visit(inner) } }
        }
        fields.forEach(visit)
        return out
    }

    static func object(_ children: [Node]) -> (BSON.Document, [String]) {
        var properties = BSON.Document()
        var required: [String] = []
        for child in children {
            properties[child.name] = .document(schema(child))
            if (child.field?.probability ?? 0) >= 1 { required.append(child.name) }
        }
        return (properties, required)
    }

    static func schema(_ node: Node) -> BSON.Document {
        let types = node.field?.types ?? []
        guard !node.children.isEmpty else { return leaf(types) }
        let (properties, required) = object(node.children)
        var inner: BSON.Document = ["properties": .document(properties)]
        if !required.isEmpty { inner["required"] = .array(required.map { .string($0) }) }
        if types.contains(where: { $0.name == "Array" }) { return ["bsonType": .string("array"), "items": .document(inner)] }
        var object: BSON.Document = ["bsonType": .string("object")]
        for (key, value) in inner.fields { object[key] = value }
        return object
    }

    static func leaf(_ types: [MongoSession.Schema.FieldType]) -> BSON.Document {
        let meaningful = types.filter { $0.name != "Undefined" }
        let defined = meaningful.filter { $0.name != "Null" }
        let source = defined.isEmpty ? meaningful : defined
        let names = source.map { bsonTypes[$0.name] ?? "string" }
        switch names.count {
        case 0: return ["bsonType": .string("object")]
        case 1: return ["bsonType": .string(names[0])]
        default: return ["bsonType": .array(names.map { .string($0) })]
        }
    }
}

// MARK: - Export

enum MongoExport {
    /// Nested documents as `a.b` columns; arrays and other values stay whole.
    static func flatten(_ document: BSON.Document, prefix: String = "") -> [(String, BSON)] {
        document.fields.flatMap { key, value -> [(String, BSON)] in
            let path = prefix.isEmpty ? key : "\(prefix).\(key)"
            if case .document(let inner) = value, !inner.keys.starts(with: ["$ref", "$id"]) { return flatten(inner, prefix: path) }
            return [(path, value)]
        }
    }

    static func csvValue(_ value: BSON) -> String {
        switch value {
        case .null, .undefined: ""
        case .string(let text), .symbol(let text): text
        case .bool(let flag): flag ? "true" : "false"
        case .int32(let number): String(number)
        case .int64(let number): String(number)
        case .double(let number): JSNumber.format(number)
        case .decimal128: Decimal128.string(value) ?? ""
        case .objectId(let bytes): BSON.hex(bytes)
        case .date(let ms): BSON.isoDate(ms)
        default: value.relaxedEJSON()
        }
    }

    static func csvEscape(_ text: String) -> String {
        text.contains(where: { $0 == "\"" || $0 == "," || $0 == "\n" || $0 == "\r" }) ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text
    }
}

extension BSON {
    /// Relaxed Extended JSON, as mongoexport writes it: numbers as numbers, dates as ISO text where they can be, the
    /// rest as in canonical. Laid out with `indent` when given.
    public func relaxedEJSON(indent: String? = nil, depth: Int = 0) -> String {
        func container(_ open: String, _ close: String, _ items: [String]) -> String {
            guard let indent, !items.isEmpty else { return open + items.joined(separator: ",") + close }
            let pad = String(repeating: indent, count: depth + 1)
            return open + "\n" + items.map { pad + $0 }.joined(separator: ",\n") + "\n" + String(repeating: indent, count: depth) + close
        }
        switch self {
        case .int32(let value): return String(value)
        case .int64(let value): return String(value)
        case .double(let value) where value.isFinite: return value == value.rounded() && abs(value) < 1e21 ? JSNumber.format(value) + ".0" : JSNumber.format(value)
        case .date(let ms) where ms >= 0 && ms < 253_402_300_800_000: return #"{"$date":"\#(Self.isoDate(ms))"}"#
        case .array(let items): return container("[", "]", items.map { $0.relaxedEJSON(indent: indent, depth: depth + 1) })
        case .document(let document):
            return container("{", "}", document.fields.map { Self.quote($0.key) + (indent == nil ? ":" : ": ") + $0.value.relaxedEJSON(indent: indent, depth: depth + 1) })
        default: return canonicalEJSON
        }
    }
}

// MARK: - Pipeline stages

/// One stage of a pipeline as the builder shows it: its operator and its value in mongosh syntax.
public struct MongoStage: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var body: String
    /// Left out of the pipeline the builder writes, but kept in the builder.
    public var isEnabled: Bool

    public init(id: UUID = UUID(), name: String, body: String, isEnabled: Bool = true) {
        self.id = id
        self.name = name
        self.body = body
        self.isEnabled = isEnabled
    }

    /// `{ $name: body }`.
    public var text: String { "{ \(name): \(body) }" }

    /// The stages of a pipeline written as in mongosh.
    public static func parse(_ pipeline: String) throws -> [MongoStage] {
        try MongoShell.pipeline(pipeline).map { stage in
            guard let document = stage.document, document.fields.count == 1, let (name, value) = document.fields.first else {
                throw MongoShell.ParseError(message: "Each stage is a document with one operator, such as { $match: { … } }")
            }
            return MongoStage(name: name, body: value.shell(width: 60))
        }
    }

    /// The pipeline the enabled stages make.
    public static func pipeline(_ stages: [MongoStage]) -> String {
        let enabled = stages.filter(\.isEnabled)
        guard !enabled.isEmpty else { return "[]" }
        return "[\n" + enabled.map { "  { \($0.name): " + $0.body.replacingOccurrences(of: "\n", with: "\n  ") + " }" }.joined(separator: ",\n") + "\n]"
    }

    /// The stages the builder offers, each with a body to start from.
    public static let catalog: [(name: String, detail: String, body: String)] = [
        ("$match", "Filter documents", "{}"),
        ("$project", "Select or compute fields", "{}"),
        ("$addFields", "Add computed fields", "{}"),
        ("$set", "Add computed fields (alias of $addFields)", "{}"),
        ("$unset", "Remove fields", "[\"\"]"),
        ("$group", "Group documents by a key", "{ _id: \"$\", count: { $sum: 1 } }"),
        ("$sort", "Sort documents", "{}"),
        ("$limit", "Limit result count", "10"),
        ("$skip", "Skip documents", "0"),
        ("$unwind", "One document per array element", "\"$\""),
        ("$lookup", "Join another collection", "{ from: \"\", localField: \"\", foreignField: \"\", as: \"\" }"),
        ("$graphLookup", "Recursive lookup", "{ from: \"\", startWith: \"$\", connectFromField: \"\", connectToField: \"\", as: \"\" }"),
        ("$facet", "Run multiple sub-pipelines", "{ results: [] }"),
        ("$bucket", "Group into explicit buckets", "{ groupBy: \"$\", boundaries: [], default: \"Other\" }"),
        ("$bucketAuto", "Group into evenly sized buckets", "{ groupBy: \"$\", buckets: 5 }"),
        ("$count", "Count documents", "\"count\""),
        ("$sortByCount", "Group and count by value", "\"$\""),
        ("$replaceRoot", "Replace the root document", "{ newRoot: \"$\" }"),
        ("$replaceWith", "Replace the root document", "\"$\""),
        ("$sample", "Random sample", "{ size: 10 }"),
        ("$unionWith", "Append another collection", "{ coll: \"\", pipeline: [] }"),
        ("$setWindowFields", "Window functions", "{ partitionBy: \"$\", sortBy: {}, output: {} }"),
        ("$densify", "Fill gaps in a sequence", "{ field: \"\", range: { step: 1, bounds: \"full\" } }"),
        ("$fill", "Fill missing values", "{ output: { field: { method: \"linear\" } } }"),
        ("$redact", "Restrict content by expression", "{}"),
        ("$geoNear", "Sort by distance (first stage)", "{ near: { type: \"Point\", coordinates: [] }, distanceField: \"distance\" }"),
        ("$indexStats", "Index usage statistics", "{}"),
        ("$collStats", "Collection statistics", "{ storageStats: {} }"),
        ("$out", "Write results to a collection", "\"\""),
        ("$merge", "Merge results into a collection", "{ into: \"\" }"),
    ]
}
