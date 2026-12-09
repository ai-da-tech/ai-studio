import Foundation

/// A find or a pipeline written as a program for a MongoDB driver, as mongo-compass's Export to Language writes it
/// (ported from the extension's exportToLanguage.ts). Values keep their BSON types — ObjectId, dates, Int64,
/// Decimal128, regular expressions, binary, UUID — in each driver's own spelling, and a collation becomes the
/// driver's collation object. The connection string goes in without its password.
public enum MongoCodeExport {
    public enum Language: String, CaseIterable, Identifiable, Sendable {
        case shell, javascript, typescript, python, java, csharp, go, php, ruby, rust

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .shell: "mongosh"
            case .javascript: "JavaScript (Node.js)"
            case .typescript: "TypeScript (Node.js)"
            case .python: "Python (PyMongo)"
            case .java: "Java (Sync Driver)"
            case .csharp: "C# (.NET Driver)"
            case .go: "Go (Driver v2)"
            case .php: "PHP (mongodb/mongodb)"
            case .ruby: "Ruby (mongo gem)"
            case .rust: "Rust (mongodb crate)"
            }
        }

        /// The file name a program in it would have.
        public var fileName: String {
            switch self {
            case .shell: "query.mongodb.js"
            case .javascript: "query.js"
            case .typescript: "query.ts"
            case .python: "query.py"
            case .java: "Query.java"
            case .csharp: "Program.cs"
            case .go: "main.go"
            case .php: "query.php"
            case .ruby: "query.rb"
            case .rust: "main.rs"
            }
        }
    }

    public enum Source: Sendable {
        case find(MongoSession.Query)
        case pipeline(String)
    }

    /// The default Max Time of the query bar, left out of the code.
    static let defaultMaxTime = MongoSession.Query().maxTimeMS

    public static func code(_ language: Language, _ source: Source, database: String, collection: String, uri: String?) throws -> String {
        let target = Target(database: database, collection: collection, uri: withoutPassword(uri ?? "mongodb://localhost:27017"))
        let query: Query
        switch source {
        case .find(let bar):
            var find = Find(filter: try MongoShell.document(bar.filter).document ?? [:])
            find.projection = try MongoShell.document(bar.project).document.flatMap { $0.isEmpty ? nil : $0 }
            find.sort = try MongoShell.sort(bar.sort).document.flatMap { $0.isEmpty ? nil : $0 }
            find.collation = try MongoShell.document(bar.collation).document.flatMap { $0.isEmpty ? nil : Collation($0) }
            find.skip = max(0, bar.skip)
            find.limit = max(0, bar.limit)
            find.maxTimeMS = bar.maxTimeMS > 0 && bar.maxTimeMS != defaultMaxTime ? bar.maxTimeMS : nil
            query = .find(find)
        case .pipeline(let text):
            query = .pipeline(try MongoShell.pipeline(text))
        }
        switch language {
        case .shell: return Shell().code(query, target)
        case .javascript: return Node(typescript: false).code(query, target)
        case .typescript: return Node(typescript: true).code(query, target)
        case .python: return Python().code(query, target)
        case .java: return Java().code(query, target)
        case .csharp: return CSharp().code(query, target)
        case .go: return Go().code(query, target)
        case .php: return PHP().code(query, target)
        case .ruby: return Ruby().code(query, target)
        case .rust: return Rust().code(query, target)
        }
    }

    /// `mongodb://user:secret@host` → `mongodb://user:<password>@host`.
    public static func withoutPassword(_ uri: String) -> String {
        guard let scheme = uri.range(of: "://") else { return uri }
        let rest = uri[scheme.upperBound...]
        let authorityEnd = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
        guard let at = rest[..<authorityEnd].lastIndex(of: "@"), let colon = rest[..<at].firstIndex(of: ":") else { return uri }
        return String(uri[..<rest.index(after: colon)]) + "<password>" + String(rest[at...])
    }

    // MARK: - What is written

    struct Target {
        let database: String
        let collection: String
        let uri: String
    }

    enum Query {
        case find(Find)
        case pipeline([BSON])
    }

    struct Find {
        var filter: BSON.Document
        var projection: BSON.Document?
        var sort: BSON.Document?
        var collation: Collation?
        var skip = 0
        var limit = 0
        var maxTimeMS: Int?
    }

    /// A collation's fields, as the drivers that build one want them.
    struct Collation {
        var document: BSON.Document
        var locale: String
        var caseLevel: Bool?
        var caseFirst: String?
        var strength: Int?
        var numericOrdering: Bool?
        var alternate: String?
        var maxVariable: String?
        var normalization: Bool?
        var backwards: Bool?

        init(_ document: BSON.Document) {
            self.document = document
            locale = document["locale"]?.stringValue ?? "simple"
            caseLevel = document["caseLevel"]?.boolValue
            caseFirst = document["caseFirst"]?.stringValue
            strength = document["strength"]?.int
            numericOrdering = document["numericOrdering"]?.boolValue
            alternate = document["alternate"]?.stringValue
            maxVariable = document["maxVariable"]?.stringValue
            normalization = document["normalization"]?.boolValue
            backwards = document["backwards"]?.boolValue
        }

        static let strengths = [1: "Primary", 2: "Secondary", 3: "Tertiary", 4: "Quaternary", 5: "Identical"]
    }

    // MARK: - Helpers

    /// Short containers on one line, longer ones an item a line.
    static func layout(_ open: String, _ close: String, _ items: [String], unit: String, depth: Int,
                       spaced: Bool, trailingComma: Bool = false) -> String {
        if items.isEmpty { return open + close }
        let space = spaced ? " " : ""
        let inline = open + space + items.joined(separator: ", ") + space + close
        if inline.count + depth * unit.count <= 72, !inline.contains("\n") { return inline }
        let pad = String(repeating: unit, count: depth + 1)
        return open + "\n" + items.map { pad + $0 }.joined(separator: ",\n") + (trailingComma ? "," : "") + "\n"
            + String(repeating: unit, count: depth) + close
    }

    /// A Double as source code: always with a point or an exponent, so it isn't read as an integer.
    static func double(_ value: Double) -> String {
        let text = JSNumber.format(value)
        return text.contains(".") || text.contains("e") ? text : text + ".0"
    }

    /// Single-quoted, as PHP and Ruby read it: only `\` and `'` escaped.
    static func singleQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    static func dateParts(_ ms: Int64) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, millisecond: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let seconds = ms >= 0 ? ms / 1000 : (ms - 999) / 1000
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: Double(seconds)))
        return (parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1, parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0, Int(ms - seconds * 1000))
    }

    static func isIdentifier(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first, first == "_" || first == "$" || (first.isASCII && CharacterSet.letters.contains(first)) else { return false }
        return key.unicodeScalars.allSatisfy { $0 == "_" || $0 == "$" || ($0.isASCII && CharacterSet.alphanumerics.contains($0)) }
    }

    static func decimal(_ value: BSON) -> String { Decimal128.string(value) ?? "NaN" }

    // MARK: - mongosh

    struct Shell {
        func code(_ query: Query, _ target: Target) -> String {
            var lines = ["// mongosh", "db.getSiblingDB(\(BSON.quote(target.database))).getCollection(\(BSON.quote(target.collection)))"]
            switch query {
            case .find(let find):
                var arguments = BSON.document(find.filter).shell(indent: 1)
                if let projection = find.projection { arguments += ", " + BSON.document(projection).shell(indent: 1) }
                lines.append("  .find(\(arguments))")
                if let sort = find.sort { lines.append("  .sort(\(BSON.document(sort).shell(indent: 1)))") }
                if let collation = find.collation { lines.append("  .collation(\(BSON.document(collation.document).shell(indent: 1)))") }
                if find.skip > 0 { lines.append("  .skip(\(find.skip))") }
                if find.limit > 0 { lines.append("  .limit(\(find.limit))") }
                if let maxTime = find.maxTimeMS { lines.append("  .maxTimeMS(\(maxTime))") }
            case .pipeline(let stages):
                lines.append("  .aggregate(\(BSON.array(stages).shell(indent: 1)))")
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    // MARK: - Node.js

    final class Node {
        let typescript: Bool
        var imports: Set<String> = ["MongoClient"]

        init(typescript: Bool) { self.typescript = typescript }

        func code(_ query: Query, _ target: Target) -> String {
            var body: [String] = []
            switch query {
            case .find(let find):
                body.append("const filter = \(value(.document(find.filter), 2));")
                var options: [String] = []
                if let projection = find.projection { options.append("projection: \(value(.document(projection), 3))") }
                if let sort = find.sort { options.append("sort: \(value(.document(sort), 3))") }
                if let collation = find.collation { options.append("collation: \(value(.document(collation.document), 3))") }
                if find.skip > 0 { options.append("skip: \(find.skip)") }
                if find.limit > 0 { options.append("limit: \(find.limit)") }
                if let maxTime = find.maxTimeMS { options.append("maxTimeMS: \(maxTime)") }
                if options.isEmpty {
                    body.append("const documents = await collection.find(filter).toArray();")
                } else {
                    if typescript { imports.insert("type FindOptions") }
                    body.append("const options\(typescript ? ": FindOptions" : "") = \(MongoCodeExport.layout("{", "}", options, unit: "  ", depth: 2, spaced: true));")
                    body.append("const documents = await collection.find(filter, options).toArray();")
                }
            case .pipeline(let stages):
                if typescript { imports.insert("type Document") }
                body.append("const pipeline\(typescript ? ": Document[]" : "") = \(value(.array(stages), 2));")
                body.append("const documents = await collection.aggregate(pipeline).toArray();")
            }
            body.append("console.log(documents);")
            let names = imports.sorted { ($0 == "MongoClient" ? 0 : 1, $0) < ($1 == "MongoClient" ? 0 : 1, $1) }.joined(separator: ", ")
            let header = typescript ? "import { \(names) } from \"mongodb\";" : "const { \(names) } = require(\"mongodb\");"
            return """
            // npm install mongodb
            \(header)

            const client = new MongoClient(\(BSON.quote(target.uri)));

            async function run()\(typescript ? ": Promise<void>" : "") {
              try {
                const collection = client.db(\(BSON.quote(target.database))).collection(\(BSON.quote(target.collection)));
            \(body.map { "    " + $0 }.joined(separator: "\n"))
              } finally {
                await client.close();
              }
            }

            run().catch(console.error);

            """
        }

        func value(_ value: BSON, _ depth: Int) -> String {
            switch value {
            case .null: return "null"
            case .undefined: return "undefined"
            case .string(let text), .symbol(let text): return BSON.quote(text)
            case .bool(let flag): return flag ? "true" : "false"
            case .int32(let number): return String(number)
            case .double(let number):
                if number.isFinite, number != number.rounded() { return JSNumber.format(number) }
                imports.insert("Double")
                return "new Double(\(JSNumber.format(number)))"
            case .int64(let number):
                imports.insert("Long")
                return "Long.fromString(\"\(number)\")"
            case .decimal128:
                imports.insert("Decimal128")
                return "Decimal128.fromString(\"\(MongoCodeExport.decimal(value))\")"
            case .objectId(let bytes):
                imports.insert("ObjectId")
                return "new ObjectId(\"\(BSON.hex(bytes))\")"
            case .date(let ms): return "new Date(\"\(BSON.isoDate(ms))\")"
            case .timestamp(let t, let i):
                imports.insert("Timestamp")
                return "new Timestamp({ t: \(t), i: \(i) })"
            case .binary(let subtype, let data):
                if subtype == 4, data.count == 16 {
                    imports.insert("UUID")
                    return "new UUID(\"\(BSON.uuid(data))\")"
                }
                imports.insert("Binary")
                return "Binary.createFromBase64(\"\(data.base64EncodedString())\", \(subtype))"
            case .regex(let pattern, let options):
                imports.insert("BSONRegExp")
                return "new BSONRegExp(\(BSON.quote(pattern)), \(BSON.quote(options)))"
            case .minKey:
                imports.insert("MinKey")
                return "new MinKey()"
            case .maxKey:
                imports.insert("MaxKey")
                return "new MaxKey()"
            case .javascript(let code), .javascriptWithScope(let code, _):
                imports.insert("Code")
                return "new Code(\(BSON.quote(code)))"
            case .dbPointer(let namespace, let id):
                return self.value(.document(["$ref": .string(namespace), "$id": .objectId(id)]), depth)
            case .array(let items):
                return MongoCodeExport.layout("[", "]", items.map { self.value($0, depth + 1) }, unit: "  ", depth: depth, spaced: false)
            case .document(let document):
                let entries = document.fields.map { (MongoCodeExport.isIdentifier($0.key) ? $0.key : BSON.quote($0.key)) + ": " + self.value($0.value, depth + 1) }
                return MongoCodeExport.layout("{", "}", entries, unit: "  ", depth: depth, spaced: true)
            }
        }
    }

    // MARK: - Python

    final class Python {
        var imports: Set<String> = []

        func code(_ query: Query, _ target: Target) -> String {
            var body: [String] = []
            switch query {
            case .find(let find):
                body.append("filter = \(value(.document(find.filter), 0))")
                var arguments = ["filter"]
                if let projection = find.projection {
                    body.append("projection = \(value(.document(projection), 0))")
                    arguments.append("projection")
                }
                if let sort = find.sort {
                    let pairs = sort.fields.map { "(\(BSON.quote($0.key)), \(value($0.value, 1)))" }
                    body.append("sort = \(MongoCodeExport.layout("[", "]", pairs, unit: "    ", depth: 0, spaced: false))")
                    arguments.append("sort=sort")
                }
                if let collation = find.collation { arguments.append("collation=\(value(.document(collation.document), 0))") }
                if find.skip > 0 { arguments.append("skip=\(find.skip)") }
                if find.limit > 0 { arguments.append("limit=\(find.limit)") }
                if let maxTime = find.maxTimeMS { arguments.append("max_time_ms=\(maxTime)") }
                body.append("")
                body.append("for document in collection.find(\(arguments.joined(separator: ", "))):")
            case .pipeline(let stages):
                body.append("pipeline = \(value(.array(stages), 0))")
                body.append("")
                body.append("for document in collection.aggregate(pipeline):")
            }
            body.append("    print(document)")
            let extra = imports.sorted().joined(separator: "\n")
            return """
            # pip install pymongo
            from pymongo import MongoClient
            \(extra.isEmpty ? "" : extra + "\n")
            client = MongoClient(\(BSON.quote(target.uri)))
            collection = client[\(BSON.quote(target.database))][\(BSON.quote(target.collection))]

            \(body.joined(separator: "\n"))

            client.close()

            """
        }

        func value(_ value: BSON, _ depth: Int) -> String {
            switch value {
            case .null, .undefined: return "None"
            case .string(let text), .symbol(let text): return BSON.quote(text)
            case .bool(let flag): return flag ? "True" : "False"
            case .int32(let number): return String(number)
            case .double(let number):
                if number.isNaN { return "float(\"nan\")" }
                if number.isInfinite { return number < 0 ? "float(\"-inf\")" : "float(\"inf\")" }
                return MongoCodeExport.double(number)
            case .int64(let number):
                imports.insert("from bson.int64 import Int64")
                return "Int64(\(number))"
            case .decimal128:
                imports.insert("from bson.decimal128 import Decimal128")
                return "Decimal128(\"\(MongoCodeExport.decimal(value))\")"
            case .objectId(let bytes):
                imports.insert("from bson.objectid import ObjectId")
                return "ObjectId(\"\(BSON.hex(bytes))\")"
            case .date(let ms):
                imports.insert("from datetime import datetime, timezone")
                let d = MongoCodeExport.dateParts(ms)
                return "datetime(\(d.year), \(d.month), \(d.day), \(d.hour), \(d.minute), \(d.second), \(d.millisecond * 1000), tzinfo=timezone.utc)"
            case .timestamp(let t, let i):
                imports.insert("from bson.timestamp import Timestamp")
                return "Timestamp(\(t), \(i))"
            case .binary(let subtype, let data):
                imports.insert("from bson.binary import Binary")
                if subtype == 4, data.count == 16 {
                    imports.insert("import uuid")
                    return "Binary.from_uuid(uuid.UUID(\"\(BSON.uuid(data))\"))"
                }
                imports.insert("import base64")
                return "Binary(base64.b64decode(\"\(data.base64EncodedString())\"), \(subtype))"
            case .regex(let pattern, let options):
                imports.insert("from bson.regex import Regex")
                return "Regex(\(BSON.quote(pattern)), \(BSON.quote(options)))"
            case .minKey:
                imports.insert("from bson.min_key import MinKey")
                return "MinKey()"
            case .maxKey:
                imports.insert("from bson.max_key import MaxKey")
                return "MaxKey()"
            case .javascript(let code), .javascriptWithScope(let code, _):
                imports.insert("from bson.code import Code")
                return "Code(\(BSON.quote(code)))"
            case .dbPointer(let namespace, let id):
                return self.value(.document(["$ref": .string(namespace), "$id": .objectId(id)]), depth)
            case .array(let items):
                return MongoCodeExport.layout("[", "]", items.map { self.value($0, depth + 1) }, unit: "    ", depth: depth, spaced: false)
            case .document(let document):
                let entries = document.fields.map { BSON.quote($0.key) + ": " + self.value($0.value, depth + 1) }
                return MongoCodeExport.layout("{", "}", entries, unit: "    ", depth: depth, spaced: false)
            }
        }
    }

    // MARK: - Java

    final class Java {
        var imports: Set<String> = ["com.mongodb.client.MongoClient", "com.mongodb.client.MongoClients",
                                    "com.mongodb.client.MongoCollection", "org.bson.Document"]

        func code(_ query: Query, _ target: Target) -> String {
            var body: [String] = []
            switch query {
            case .find(let find):
                imports.insert("com.mongodb.client.FindIterable")
                body.append("Document filter = \(value(.document(find.filter), 0));")
                var calls: [String] = []
                if let projection = find.projection { calls.append(".projection(\(value(.document(projection), 1)))") }
                if let sort = find.sort { calls.append(".sort(\(value(.document(sort), 1)))") }
                if let collation = find.collation { calls.append(".collation(\(self.collation(collation)))") }
                if find.skip > 0 { calls.append(".skip(\(find.skip))") }
                if find.limit > 0 { calls.append(".limit(\(find.limit))") }
                if let maxTime = find.maxTimeMS {
                    imports.insert("java.util.concurrent.TimeUnit")
                    calls.append(".maxTime(\(maxTime), TimeUnit.MILLISECONDS)")
                }
                body.append("FindIterable<Document> documents = collection.find(filter)" + calls.map { "\n        " + $0 }.joined() + ";")
            case .pipeline(let stages):
                imports.insert("com.mongodb.client.AggregateIterable")
                imports.insert("java.util.List")
                imports.insert("java.util.Arrays")
                let items = stages.map { value($0, 1) }
                body.append("List<Document> pipeline = \(MongoCodeExport.layout("Arrays.asList(", ")", items, unit: "    ", depth: 0, spaced: false));")
                body.append("AggregateIterable<Document> documents = collection.aggregate(pipeline);")
            }
            body.append("for (Document document : documents) {")
            body.append("    System.out.println(document.toJson());")
            body.append("}")
            return """
            // Maven: org.mongodb:mongodb-driver-sync
            \(imports.sorted().map { "import \($0);" }.joined(separator: "\n"))

            public class Query {
                public static void main(String[] args) {
                    try (MongoClient client = MongoClients.create(\(BSON.quote(target.uri)))) {
                        MongoCollection<Document> collection = client.getDatabase(\(BSON.quote(target.database))).getCollection(\(BSON.quote(target.collection)));
            \(body.flatMap { $0.components(separatedBy: "\n") }.map { "            " + $0 }.joined(separator: "\n"))
                    }
                }
            }

            """
        }

        func collation(_ collation: Collation) -> String {
            imports.insert("com.mongodb.client.model.Collation")
            var calls = ["Collation.builder()", ".locale(\(BSON.quote(collation.locale)))"]
            if let caseLevel = collation.caseLevel { calls.append(".caseLevel(\(caseLevel))") }
            if let caseFirst = collation.caseFirst {
                imports.insert("com.mongodb.client.model.CollationCaseFirst")
                calls.append(".collationCaseFirst(CollationCaseFirst.fromString(\(BSON.quote(caseFirst))))")
            }
            if let strength = collation.strength {
                imports.insert("com.mongodb.client.model.CollationStrength")
                calls.append(".collationStrength(CollationStrength.fromInt(\(strength)))")
            }
            if let numeric = collation.numericOrdering { calls.append(".numericOrdering(\(numeric))") }
            if let alternate = collation.alternate {
                imports.insert("com.mongodb.client.model.CollationAlternate")
                calls.append(".collationAlternate(CollationAlternate.fromString(\(BSON.quote(alternate))))")
            }
            if let maxVariable = collation.maxVariable {
                imports.insert("com.mongodb.client.model.CollationMaxVariable")
                calls.append(".collationMaxVariable(CollationMaxVariable.fromString(\(BSON.quote(maxVariable))))")
            }
            if let normalization = collation.normalization { calls.append(".normalization(\(normalization))") }
            if let backwards = collation.backwards { calls.append(".backwards(\(backwards))") }
            return calls.joined() + ".build()"
        }

        func value(_ value: BSON, _ depth: Int) -> String {
            switch value {
            case .null, .undefined: return "null"
            case .string(let text), .symbol(let text): return BSON.quote(text)
            case .bool(let flag): return flag ? "true" : "false"
            case .int32(let number): return String(number)
            case .double(let number):
                if number.isNaN { return "Double.NaN" }
                if number.isInfinite { return number < 0 ? "Double.NEGATIVE_INFINITY" : "Double.POSITIVE_INFINITY" }
                return MongoCodeExport.double(number)
            case .int64(let number): return "\(number)L"
            case .decimal128:
                imports.insert("org.bson.types.Decimal128")
                return "Decimal128.parse(\"\(MongoCodeExport.decimal(value))\")"
            case .objectId(let bytes):
                imports.insert("org.bson.types.ObjectId")
                return "new ObjectId(\"\(BSON.hex(bytes))\")"
            case .date(let ms):
                imports.insert("java.util.Date")
                return "new Date(\(ms)L)"
            case .timestamp(let t, let i):
                imports.insert("org.bson.BsonTimestamp")
                return "new BsonTimestamp(\(t), \(i))"
            case .binary(let subtype, let data):
                if subtype == 4, data.count == 16 {
                    imports.insert("org.bson.BsonBinary")
                    imports.insert("java.util.UUID")
                    return "new BsonBinary(UUID.fromString(\"\(BSON.uuid(data))\"))"
                }
                imports.insert("org.bson.types.Binary")
                imports.insert("java.util.Base64")
                return "new Binary((byte) \(subtype), Base64.getDecoder().decode(\"\(data.base64EncodedString())\"))"
            case .regex(let pattern, let options):
                imports.insert("org.bson.BsonRegularExpression")
                return "new BsonRegularExpression(\(BSON.quote(pattern)), \(BSON.quote(options)))"
            case .minKey:
                imports.insert("org.bson.types.MinKey")
                return "new MinKey()"
            case .maxKey:
                imports.insert("org.bson.types.MaxKey")
                return "new MaxKey()"
            case .javascript(let code), .javascriptWithScope(let code, _):
                imports.insert("org.bson.types.Code")
                return "new Code(\(BSON.quote(code)))"
            case .dbPointer(let namespace, let id):
                return self.value(.document(["$ref": .string(namespace), "$id": .objectId(id)]), depth)
            case .array(let items):
                imports.insert("java.util.Arrays")
                return MongoCodeExport.layout("Arrays.asList(", ")", items.map { self.value($0, depth + 1) }, unit: "    ", depth: depth, spaced: false)
            case .document(let document):
                guard let first = document.fields.first else { return "new Document()" }
                let rest = document.fields.dropFirst().map { ".append(\(BSON.quote($0.key)), \(self.value($0.value, depth + 2)))" }
                let head = "new Document(\(BSON.quote(first.key)), \(self.value(first.value, depth + 2)))"
                let inline = ([head] + rest).joined()
                if inline.count + depth * 4 <= 72, !inline.contains("\n") { return inline }
                let pad = String(repeating: "    ", count: depth + 2)
                return ([head] + rest).joined(separator: "\n" + pad)
            }
        }
    }

    // MARK: - C#

    final class CSharp {
        var usings: Set<String> = ["MongoDB.Bson", "MongoDB.Driver"]

        func code(_ query: Query, _ target: Target) -> String {
            var body: [String] = []
            switch query {
            case .find(let find):
                body.append("var filter = \(value(.document(find.filter), 0));")
                var options: [String] = []
                if let collation = find.collation { options.append("Collation = \(self.collation(collation))") }
                if let maxTime = find.maxTimeMS { options.append("MaxTime = TimeSpan.FromMilliseconds(\(maxTime))") }
                let find0 = options.isEmpty ? "collection.Find(filter)"
                    : "collection.Find(filter, \(MongoCodeExport.layout("new FindOptions {", "}", options, unit: "    ", depth: 0, spaced: true)))"
                var calls: [String] = []
                if let projection = find.projection { calls.append(".Project(\(value(.document(projection), 1)))") }
                if let sort = find.sort { calls.append(".Sort(\(value(.document(sort), 1)))") }
                if find.skip > 0 { calls.append(".Skip(\(find.skip))") }
                if find.limit > 0 { calls.append(".Limit(\(find.limit))") }
                calls.append(".ToListAsync()")
                body.append("var documents = await " + find0 + calls.map { "\n    " + $0 }.joined() + ";")
            case .pipeline(let stages):
                body.append("var pipeline = \(MongoCodeExport.layout("new BsonDocument[] {", "}", stages.map { value($0, 1) }, unit: "    ", depth: 0, spaced: true));")
                body.append("var documents = await collection.Aggregate<BsonDocument>(pipeline).ToListAsync();")
            }
            return """
            // dotnet add package MongoDB.Driver
            \(usings.sorted().map { "using \($0);" }.joined(separator: "\n"))

            var client = new MongoClient(\(BSON.quote(target.uri)));
            var collection = client.GetDatabase(\(BSON.quote(target.database))).GetCollection<BsonDocument>(\(BSON.quote(target.collection)));

            \(body.joined(separator: "\n"))

            foreach (var document in documents)
            {
                Console.WriteLine(document);
            }

            """
        }

        func collation(_ collation: Collation) -> String {
            var arguments = [BSON.quote(collation.locale)]
            if let caseLevel = collation.caseLevel { arguments.append("caseLevel: \(caseLevel)") }
            if let caseFirst = collation.caseFirst { arguments.append("caseFirst: CollationCaseFirst.\(caseFirst.prefix(1).uppercased() + caseFirst.dropFirst())") }
            if let strength = collation.strength, let name = Collation.strengths[strength] { arguments.append("strength: CollationStrength.\(name)") }
            if let numeric = collation.numericOrdering { arguments.append("numericOrdering: \(numeric)") }
            if let alternate = collation.alternate { arguments.append("alternate: CollationAlternate.\(alternate == "shifted" ? "Shifted" : "NonIgnorable")") }
            if let maxVariable = collation.maxVariable { arguments.append("maxVariable: CollationMaxVariable.\(maxVariable == "space" ? "Space" : "Punctuation")") }
            if let normalization = collation.normalization { arguments.append("normalization: \(normalization)") }
            if let backwards = collation.backwards { arguments.append("backwards: \(backwards)") }
            return "new Collation(\(arguments.joined(separator: ", ")))"
        }

        func value(_ value: BSON, _ depth: Int) -> String {
            switch value {
            case .null: return "BsonNull.Value"
            case .undefined: return "BsonUndefined.Value"
            case .string(let text), .symbol(let text): return BSON.quote(text)
            case .bool(let flag): return flag ? "true" : "false"
            case .int32(let number): return String(number)
            case .double(let number):
                if number.isNaN { return "double.NaN" }
                if number.isInfinite { return number < 0 ? "double.NegativeInfinity" : "double.PositiveInfinity" }
                return MongoCodeExport.double(number)
            case .int64(let number): return "\(number)L"
            case .decimal128: return "new BsonDecimal128(Decimal128.Parse(\"\(MongoCodeExport.decimal(value))\"))"
            case .objectId(let bytes): return "new ObjectId(\"\(BSON.hex(bytes))\")"
            case .date(let ms): return "new BsonDateTime(\(ms))"
            case .timestamp(let t, let i): return "new BsonTimestamp(\(t), \(i))"
            case .binary(let subtype, let data):
                if subtype == 4, data.count == 16 { return "new BsonBinaryData(Guid.Parse(\"\(BSON.uuid(data))\"), GuidRepresentation.Standard)" }
                return "new BsonBinaryData(Convert.FromBase64String(\"\(data.base64EncodedString())\"), (BsonBinarySubType)\(subtype))"
            case .regex(let pattern, let options): return "new BsonRegularExpression(\(BSON.quote(pattern)), \(BSON.quote(options)))"
            case .minKey: return "BsonMinKey.Value"
            case .maxKey: return "BsonMaxKey.Value"
            case .javascript(let code), .javascriptWithScope(let code, _): return "new BsonJavaScript(\(BSON.quote(code)))"
            case .dbPointer(let namespace, let id):
                return self.value(.document(["$ref": .string(namespace), "$id": .objectId(id)]), depth)
            case .array(let items):
                if items.isEmpty { return "new BsonArray()" }
                return MongoCodeExport.layout("new BsonArray {", "}", items.map { self.value($0, depth + 1) }, unit: "    ", depth: depth, spaced: true)
            case .document(let document):
                if document.isEmpty { return "new BsonDocument()" }
                let entries = document.fields.map { "{ \(BSON.quote($0.key)), \(self.value($0.value, depth + 1)) }" }
                return MongoCodeExport.layout("new BsonDocument {", "}", entries, unit: "    ", depth: depth, spaced: true)
            }
        }
    }

    // MARK: - Go

    final class Go {
        var imports: Set<String> = ["context", "fmt", "log", "time", "go.mongodb.org/mongo-driver/v2/bson",
                                    "go.mongodb.org/mongo-driver/v2/mongo", "go.mongodb.org/mongo-driver/v2/mongo/options"]
        var helpers: Set<String> = []

        func code(_ query: Query, _ target: Target) -> String {
            var body: [String] = []
            var timeout = "30*time.Second"
            switch query {
            case .find(let find):
                body.append("filter := \(value(.document(find.filter), 1))")
                var setters: [String] = []
                if let projection = find.projection { setters.append("SetProjection(\(value(.document(projection), 2)))") }
                if let sort = find.sort { setters.append("SetSort(\(value(.document(sort), 2)))") }
                if let collation = find.collation { setters.append("SetCollation(\(self.collation(collation)))") }
                if find.skip > 0 { setters.append("SetSkip(\(find.skip))") }
                if find.limit > 0 { setters.append("SetLimit(\(find.limit))") }
                if let maxTime = find.maxTimeMS { timeout = "\(maxTime)*time.Millisecond" }
                if setters.isEmpty {
                    body.append("cursor, err := collection.Find(ctx, filter)")
                } else {
                    body.append("findOptions := options.Find().\n\t\t" + setters.joined(separator: ".\n\t\t"))
                    body.append("cursor, err := collection.Find(ctx, filter, findOptions)")
                }
            case .pipeline(let stages):
                body.append("pipeline := \(MongoCodeExport.layout("mongo.Pipeline{", "}", stages.map { value($0, 2) }, unit: "\t", depth: 1, spaced: false, trailingComma: true))")
                body.append("cursor, err := collection.Aggregate(ctx, pipeline)")
            }
            let standard = imports.filter { !$0.contains(".") }.sorted()
            let driver = imports.filter { $0.contains(".") }.sorted()
            let helperCode = helpers.sorted().map { "\n" + Go.helperCode[$0, default: ""] }.joined()
            return """
            // go get go.mongodb.org/mongo-driver/v2/mongo
            package main

            import (
            \(standard.map { "\t\"\($0)\"" }.joined(separator: "\n"))

            \(driver.map { "\t\"\($0)\"" }.joined(separator: "\n"))
            )

            func main() {
            \tclient, err := mongo.Connect(options.Client().ApplyURI(\(BSON.quote(target.uri))))
            \tif err != nil {
            \t\tlog.Fatal(err)
            \t}
            \tctx, cancel := context.WithTimeout(context.Background(), \(timeout))
            \tdefer cancel()
            \tdefer client.Disconnect(ctx)

            \tcollection := client.Database(\(BSON.quote(target.database))).Collection(\(BSON.quote(target.collection)))
            \(body.map { "\t" + $0 }.joined(separator: "\n"))
            \tif err != nil {
            \t\tlog.Fatal(err)
            \t}
            \tvar documents []bson.M
            \tif err := cursor.All(ctx, &documents); err != nil {
            \t\tlog.Fatal(err)
            \t}
            \tfor _, document := range documents {
            \t\tfmt.Println(document)
            \t}
            }
            \(helperCode)
            """
        }

        static let helperCode = [
            "objectID": """
            func objectID(hex string) bson.ObjectID {
            \tid, err := bson.ObjectIDFromHex(hex)
            \tif err != nil {
            \t\tlog.Fatal(err)
            \t}
            \treturn id
            }

            """,
            "decimal": """
            func decimal(text string) bson.Decimal128 {
            \tvalue, err := bson.ParseDecimal128(text)
            \tif err != nil {
            \t\tlog.Fatal(err)
            \t}
            \treturn value
            }

            """,
            "bytes": """
            func bytesOf(text string) []byte {
            \tdata, err := base64.StdEncoding.DecodeString(text)
            \tif err != nil {
            \t\tlog.Fatal(err)
            \t}
            \treturn data
            }

            """,
        ]

        func collation(_ collation: Collation) -> String {
            var fields = ["Locale: \(BSON.quote(collation.locale))"]
            if let caseLevel = collation.caseLevel { fields.append("CaseLevel: \(caseLevel)") }
            if let caseFirst = collation.caseFirst { fields.append("CaseFirst: \(BSON.quote(caseFirst))") }
            if let strength = collation.strength { fields.append("Strength: \(strength)") }
            if let numeric = collation.numericOrdering { fields.append("NumericOrdering: \(numeric)") }
            if let alternate = collation.alternate { fields.append("Alternate: \(BSON.quote(alternate))") }
            if let maxVariable = collation.maxVariable { fields.append("MaxVariable: \(BSON.quote(maxVariable))") }
            if let normalization = collation.normalization { fields.append("Normalization: \(normalization)") }
            if let backwards = collation.backwards { fields.append("Backwards: \(backwards)") }
            return "&options.Collation{\(fields.joined(separator: ", "))}"
        }

        func value(_ value: BSON, _ depth: Int) -> String {
            switch value {
            case .null: return "nil"
            case .undefined: return "bson.Undefined{}"
            case .string(let text): return BSON.quote(text)
            case .symbol(let text): return "bson.Symbol(\(BSON.quote(text)))"
            case .bool(let flag): return flag ? "true" : "false"
            case .int32(let number): return "int32(\(number))"
            case .double(let number):
                if number.isNaN { imports.insert("math"); return "math.NaN()" }
                if number.isInfinite { imports.insert("math"); return "math.Inf(\(number < 0 ? -1 : 1))" }
                return MongoCodeExport.double(number)
            case .int64(let number): return "int64(\(number))"
            case .decimal128:
                helpers.insert("decimal")
                return "decimal(\"\(MongoCodeExport.decimal(value))\")"
            case .objectId(let bytes):
                helpers.insert("objectID")
                return "objectID(\"\(BSON.hex(bytes))\")"
            case .date(let ms): return "bson.DateTime(\(ms)) /* \(BSON.isoDate(ms)) */"
            case .timestamp(let t, let i): return "bson.Timestamp{T: \(t), I: \(i)}"
            case .binary(let subtype, let data):
                imports.insert("encoding/base64")
                helpers.insert("bytes")
                return "bson.Binary{Subtype: \(subtype), Data: bytesOf(\"\(data.base64EncodedString())\")}"
            case .regex(let pattern, let options): return "bson.Regex{Pattern: \(BSON.quote(pattern)), Options: \(BSON.quote(options))}"
            case .minKey: return "bson.MinKey{}"
            case .maxKey: return "bson.MaxKey{}"
            case .javascript(let code), .javascriptWithScope(let code, _): return "bson.JavaScript(\(BSON.quote(code)))"
            case .dbPointer(let namespace, let id):
                return self.value(.document(["$ref": .string(namespace), "$id": .objectId(id)]), depth)
            case .array(let items):
                return MongoCodeExport.layout("bson.A{", "}", items.map { self.value($0, depth + 1) }, unit: "\t", depth: depth, spaced: false, trailingComma: true)
            case .document(let document):
                let entries = document.fields.map { "{Key: \(BSON.quote($0.key)), Value: \(self.value($0.value, depth + 1))}" }
                return MongoCodeExport.layout("bson.D{", "}", entries, unit: "\t", depth: depth, spaced: false, trailingComma: true)
            }
        }
    }

    // MARK: - PHP

    struct PHP {
        func code(_ query: Query, _ target: Target) -> String {
            var body: [String] = []
            switch query {
            case .find(let find):
                body.append("$filter = \(value(.document(find.filter), 0, top: true));")
                var options: [String] = []
                if let projection = find.projection { options.append("'projection' => \(value(.document(projection), 1))") }
                if let sort = find.sort { options.append("'sort' => \(value(.document(sort), 1))") }
                if let collation = find.collation { options.append("'collation' => \(value(.document(collation.document), 1))") }
                if find.skip > 0 { options.append("'skip' => \(find.skip)") }
                if find.limit > 0 { options.append("'limit' => \(find.limit)") }
                if let maxTime = find.maxTimeMS { options.append("'maxTimeMS' => \(maxTime)") }
                if options.isEmpty {
                    body.append("")
                    body.append("foreach ($collection->find($filter) as $document) {")
                } else {
                    body.append("$options = \(MongoCodeExport.layout("[", "]", options, unit: "    ", depth: 0, spaced: false));")
                    body.append("")
                    body.append("foreach ($collection->find($filter, $options) as $document) {")
                }
            case .pipeline(let stages):
                body.append("$pipeline = \(value(.array(stages), 0));")
                body.append("")
                body.append("foreach ($collection->aggregate($pipeline) as $document) {")
            }
            body.append("    echo json_encode($document), PHP_EOL;")
            body.append("}")
            return """
            <?php
            // composer require mongodb/mongodb
            require 'vendor/autoload.php';

            $client = new MongoDB\\Client(\(MongoCodeExport.singleQuoted(target.uri)));
            $collection = $client->selectCollection(\(MongoCodeExport.singleQuoted(target.database)), \(MongoCodeExport.singleQuoted(target.collection)));

            \(body.joined(separator: "\n"))

            """
        }

        func value(_ value: BSON, _ depth: Int, top: Bool = false) -> String {
            switch value {
            case .null, .undefined: return "null"
            case .string(let text), .symbol(let text): return MongoCodeExport.singleQuoted(text)
            case .bool(let flag): return flag ? "true" : "false"
            case .int32(let number): return String(number)
            case .double(let number):
                if number.isNaN { return "NAN" }
                if number.isInfinite { return number < 0 ? "-INF" : "INF" }
                return MongoCodeExport.double(number)
            case .int64(let number): return String(number)
            case .decimal128: return "new MongoDB\\BSON\\Decimal128('\(MongoCodeExport.decimal(value))')"
            case .objectId(let bytes): return "new MongoDB\\BSON\\ObjectId('\(BSON.hex(bytes))')"
            case .date(let ms): return "new MongoDB\\BSON\\UTCDateTime(\(ms))"
            // PHP's Timestamp takes the increment first.
            case .timestamp(let t, let i): return "new MongoDB\\BSON\\Timestamp(\(i), \(t))"
            case .binary(let subtype, let data): return "new MongoDB\\BSON\\Binary(base64_decode('\(data.base64EncodedString())'), \(subtype))"
            case .regex(let pattern, let options): return "new MongoDB\\BSON\\Regex(\(MongoCodeExport.singleQuoted(pattern)), '\(options)')"
            case .minKey: return "new MongoDB\\BSON\\MinKey()"
            case .maxKey: return "new MongoDB\\BSON\\MaxKey()"
            case .javascript(let code), .javascriptWithScope(let code, _): return "new MongoDB\\BSON\\Javascript(\(MongoCodeExport.singleQuoted(code)))"
            case .dbPointer(let namespace, let id):
                return self.value(.document(["$ref": .string(namespace), "$id": .objectId(id)]), depth)
            case .array(let items):
                return MongoCodeExport.layout("[", "]", items.map { self.value($0, depth + 1) }, unit: "    ", depth: depth, spaced: false)
            case .document(let document):
                // An empty array inside would be written as a BSON array.
                if document.isEmpty { return top ? "[]" : "(object) []" }
                let entries = document.fields.map { MongoCodeExport.singleQuoted($0.key) + " => " + self.value($0.value, depth + 1) }
                return MongoCodeExport.layout("[", "]", entries, unit: "    ", depth: depth, spaced: false)
            }
        }
    }

    // MARK: - Ruby

    final class Ruby {
        var requires: Set<String> = ["mongo"]

        func code(_ query: Query, _ target: Target) -> String {
            var body: [String] = []
            switch query {
            case .find(let find):
                body.append("filter = \(value(.document(find.filter), 0))")
                var options: [String] = []
                if let projection = find.projection { options.append("projection: \(value(.document(projection), 1))") }
                if let sort = find.sort { options.append("sort: \(value(.document(sort), 1))") }
                if let collation = find.collation { options.append("collation: \(value(.document(collation.document), 1))") }
                if find.skip > 0 { options.append("skip: \(find.skip)") }
                if find.limit > 0 { options.append("limit: \(find.limit)") }
                if let maxTime = find.maxTimeMS { options.append("max_time_ms: \(maxTime)") }
                body.append("")
                body.append("collection.find(\((["filter"] + options).joined(separator: ", "))).each do |document|")
            case .pipeline(let stages):
                body.append("pipeline = \(value(.array(stages), 0))")
                body.append("")
                body.append("collection.aggregate(pipeline).each do |document|")
            }
            body.append("  p document")
            body.append("end")
            return """
            # gem install mongo
            \(requires.sorted { ($0 == "mongo" ? 0 : 1, $0) < ($1 == "mongo" ? 0 : 1, $1) }.map { "require '\($0)'" }.joined(separator: "\n"))

            client = Mongo::Client.new(\(MongoCodeExport.singleQuoted(target.uri)))
            collection = client.use(\(MongoCodeExport.singleQuoted(target.database)))[\(MongoCodeExport.singleQuoted(target.collection))]

            \(body.joined(separator: "\n"))

            client.close

            """
        }

        static let subtypes: [UInt8: String] = [0: "generic", 1: "function", 2: "old", 3: "uuid_old", 4: "uuid", 5: "md5",
                                                6: "ciphertext", 7: "column", 8: "sensitive", 0x80: "user"]

        func value(_ value: BSON, _ depth: Int) -> String {
            switch value {
            case .null, .undefined: return "nil"
            case .string(let text): return MongoCodeExport.singleQuoted(text)
            case .symbol(let text): return ":\(MongoCodeExport.singleQuoted(text))"
            case .bool(let flag): return flag ? "true" : "false"
            case .int32(let number): return String(number)
            case .double(let number):
                if number.isNaN { return "Float::NAN" }
                if number.isInfinite { return number < 0 ? "-Float::INFINITY" : "Float::INFINITY" }
                return MongoCodeExport.double(number)
            case .int64(let number): return "BSON::Int64.new(\(number))"
            case .decimal128: return "BSON::Decimal128.new('\(MongoCodeExport.decimal(value))')"
            case .objectId(let bytes): return "BSON::ObjectId.from_string('\(BSON.hex(bytes))')"
            case .date(let ms):
                let d = MongoCodeExport.dateParts(ms)
                let seconds = d.millisecond == 0 ? "\(d.second)" : "\(d.second)r + \(d.millisecond)/1000r"
                return "Time.utc(\(d.year), \(d.month), \(d.day), \(d.hour), \(d.minute), \(seconds))"
            case .timestamp(let t, let i): return "BSON::Timestamp.new(\(t), \(i))"
            case .binary(let subtype, let data):
                if subtype == 4, data.count == 16 { return "BSON::Binary.from_uuid('\(BSON.uuid(data))')" }
                requires.insert("base64")
                let type = Ruby.subtypes[subtype] ?? "user"
                return "BSON::Binary.new(Base64.decode64('\(data.base64EncodedString())'), :\(type))"
            case .regex(let pattern, let options): return "BSON::Regexp::Raw.new(\(MongoCodeExport.singleQuoted(pattern)), '\(options)')"
            case .minKey: return "BSON::MinKey.new"
            case .maxKey: return "BSON::MaxKey.new"
            case .javascript(let code), .javascriptWithScope(let code, _): return "BSON::Code.new(\(MongoCodeExport.singleQuoted(code)))"
            case .dbPointer(let namespace, let id):
                return self.value(.document(["$ref": .string(namespace), "$id": .objectId(id)]), depth)
            case .array(let items):
                return MongoCodeExport.layout("[", "]", items.map { self.value($0, depth + 1) }, unit: "  ", depth: depth, spaced: false)
            case .document(let document):
                let entries = document.fields.map { MongoCodeExport.singleQuoted($0.key) + " => " + self.value($0.value, depth + 1) }
                return MongoCodeExport.layout("{", "}", entries, unit: "  ", depth: depth, spaced: true)
            }
        }
    }

    // MARK: - Rust

    final class Rust {
        var bson: Set<String> = ["doc", "Document"]
        var options: Set<String> = []
        var usesDuration = false

        func code(_ query: Query, _ target: Target) -> String {
            var body: [String] = []
            switch query {
            case .find(let find):
                body.append("let filter = \(document(find.filter, 1));")
                var calls: [String] = []
                if let projection = find.projection { calls.append(".projection(\(document(projection, 2)))") }
                if let sort = find.sort { calls.append(".sort(\(document(sort, 2)))") }
                if let collation = find.collation { calls.append(".collation(\(self.collation(collation)))") }
                if find.skip > 0 { calls.append(".skip(\(find.skip))") }
                if find.limit > 0 { calls.append(".limit(\(find.limit))") }
                if let maxTime = find.maxTimeMS {
                    usesDuration = true
                    calls.append(".max_time(Duration::from_millis(\(maxTime)))")
                }
                body.append("let mut cursor = collection\n        .find(filter)" + calls.map { "\n        " + $0 }.joined() + "\n        .await?;")
            case .pipeline(let stages):
                let items = stages.map { stage in stage.document.map { document($0, 2) } ?? "doc! {}" }
                body.append("let pipeline = \(MongoCodeExport.layout("vec![", "]", items, unit: "    ", depth: 1, spaced: false, trailingComma: true));")
                body.append("let mut cursor = collection.aggregate(pipeline).await?;")
            }
            var uses = ["use futures::stream::TryStreamExt;"]
            uses.append("use mongodb::{bson::{\(bson.sorted().joined(separator: ", "))}, Client};")
            if !options.isEmpty { uses.append("use mongodb::options::{\(options.sorted().joined(separator: ", "))};") }
            if usesDuration { uses.append("use std::time::Duration;") }
            return """
            // Cargo.toml: mongodb = "3", tokio = { version = "1", features = ["full"] }, futures = "0.3"
            \(uses.joined(separator: "\n"))

            #[tokio::main]
            async fn main() -> mongodb::error::Result<()> {
                let client = Client::with_uri_str(\(Rust.quote(target.uri))).await?;
                let collection = client.database(\(Rust.quote(target.database))).collection::<Document>(\(Rust.quote(target.collection)));

            \(body.map { "    " + $0 }.joined(separator: "\n"))
                while let Some(document) = cursor.try_next().await? {
                    println!("{document}");
                }
                Ok(())
            }

            """
        }

        static func quote(_ text: String) -> String {
            var out = "\""
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                case _ where scalar.value < 0x20: out += String(format: "\\u{%x}", scalar.value)
                default: out.unicodeScalars.append(scalar)
                }
            }
            return out + "\""
        }

        func collation(_ collation: Collation) -> String {
            options.insert("Collation")
            var calls = ["Collation::builder()", ".locale(\(Rust.quote(collation.locale)))"]
            if let caseLevel = collation.caseLevel { calls.append(".case_level(\(caseLevel))") }
            if let caseFirst = collation.caseFirst {
                options.insert("CollationCaseFirst")
                calls.append(".case_first(CollationCaseFirst::\(caseFirst.prefix(1).uppercased() + caseFirst.dropFirst()))")
            }
            if let strength = collation.strength, let name = Collation.strengths[strength] {
                options.insert("CollationStrength")
                calls.append(".strength(CollationStrength::\(name))")
            }
            if let numeric = collation.numericOrdering { calls.append(".numeric_ordering(\(numeric))") }
            if let alternate = collation.alternate {
                options.insert("CollationAlternate")
                calls.append(".alternate(CollationAlternate::\(alternate == "shifted" ? "Shifted" : "NonIgnorable"))")
            }
            if let maxVariable = collation.maxVariable {
                options.insert("CollationMaxVariable")
                calls.append(".max_variable(CollationMaxVariable::\(maxVariable == "space" ? "Space" : "Punct"))")
            }
            if let normalization = collation.normalization { calls.append(".normalization(\(normalization))") }
            if let backwards = collation.backwards { calls.append(".backwards(\(backwards))") }
            return calls.joined() + ".build()"
        }

        /// `doc! { … }`: inside the macro documents and arrays are bare, other values in parentheses.
        func document(_ document: BSON.Document, _ depth: Int) -> String {
            "doc! " + value(.document(document), depth)
        }

        func value(_ value: BSON, _ depth: Int) -> String {
            switch value {
            case .null, .undefined: return "null"
            case .string(let text): return Rust.quote(text)
            case .symbol(let text):
                bson.insert("Bson")
                return "(Bson::Symbol(\(Rust.quote(text)).to_string()))"
            case .bool(let flag): return flag ? "true" : "false"
            case .int32(let number): return "\(number)_i32"
            case .double(let number):
                if number.isNaN { return "f64::NAN" }
                if number.isInfinite { return number < 0 ? "f64::NEG_INFINITY" : "f64::INFINITY" }
                return MongoCodeExport.double(number) + "_f64"
            case .int64(let number): return "\(number)_i64"
            case .decimal128(let bytes):
                bson.insert("Decimal128")
                return "(Decimal128::from_bytes([\(bytes.map { String($0) }.joined(separator: ", "))])) /* \(MongoCodeExport.decimal(value)) */"
            case .objectId(let bytes):
                bson.insert("oid::ObjectId")
                return "(ObjectId::parse_str(\"\(BSON.hex(bytes))\").unwrap())"
            case .date(let ms):
                bson.insert("DateTime")
                return "(DateTime::from_millis(\(ms))) /* \(BSON.isoDate(ms)) */"
            case .timestamp(let t, let i):
                bson.insert("Timestamp")
                return "(Timestamp { time: \(t), increment: \(i) })"
            case .binary(let subtype, let data):
                if subtype == 4, data.count == 16 {
                    bson.insert("Uuid")
                    return "(Uuid::parse_str(\"\(BSON.uuid(data))\").unwrap())"
                }
                bson.insert("Binary")
                bson.insert("spec::BinarySubtype")
                return "(Binary { subtype: BinarySubtype::from(\(subtype)_u8), bytes: vec![\(data.map { String($0) }.joined(separator: ", "))] })"
            case .regex(let pattern, let options):
                bson.insert("Regex")
                return "(Regex { pattern: \(Rust.quote(pattern)).to_string(), options: \(Rust.quote(options)).to_string() })"
            case .minKey:
                bson.insert("Bson")
                return "(Bson::MinKey)"
            case .maxKey:
                bson.insert("Bson")
                return "(Bson::MaxKey)"
            case .javascript(let code), .javascriptWithScope(let code, _):
                bson.insert("Bson")
                return "(Bson::JavaScriptCode(\(Rust.quote(code)).to_string()))"
            case .dbPointer(let namespace, let id):
                return self.value(.document(["$ref": .string(namespace), "$id": .objectId(id)]), depth)
            case .array(let items):
                return MongoCodeExport.layout("[", "]", items.map { self.value($0, depth + 1) }, unit: "    ", depth: depth, spaced: false)
            case .document(let document):
                let entries = document.fields.map { Rust.quote($0.key) + ": " + self.value($0.value, depth + 1) }
                return MongoCodeExport.layout("{", "}", entries, unit: "    ", depth: depth, spaced: true)
            }
        }
    }
}
