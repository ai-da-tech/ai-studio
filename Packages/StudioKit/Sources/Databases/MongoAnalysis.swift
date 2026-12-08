import Foundation

/// A sample's schema: every field path with its types, how often each comes, uniqueness, lengths and number ranges,
/// and advice — ported from the mongo-compass extension's schemaAnalyzer.ts.
enum MongoSchema {
    private static let maxUniqueValues = 100

    static func analyze(_ documents: [BSON.Document], indexedPaths: Set<String>) -> (fields: [MongoSession.Schema.Field], suggestions: [String]) {
        var order: [String] = []
        var fields: [String: FieldAccumulator] = [:]
        // A field inside an array's documents comes once per element: its presence counts documents, not elements.
        func collect(_ document: BSON.Document, _ path: String, in sampled: Int) {
            for (key, child) in document.fields {
                let childPath = path.isEmpty ? key : "\(path).\(key)"
                if fields[childPath] == nil {
                    order.append(childPath)
                    fields[childPath] = FieldAccumulator()
                }
                fields[childPath]!.add(child, in: sampled)
                switch typeName(child) {
                case "Document": if let inner = child.document { collect(inner, childPath, in: sampled) }
                case "Array":
                    for item in child.array ?? [] where typeName(item) == "Document" {
                        if let inner = item.document { collect(inner, childPath, in: sampled) }
                    }
                default: break
                }
            }
        }
        for (index, document) in documents.enumerated() { collect(document, "", in: index) }
        let total = documents.count
        let flat = order.map { path in fields[path]!.field(path: path, total: total) }
            .sorted { $0.path.localizedCompare($1.path) == .orderedAscending }
        return (flat, suggestions(flat, indexedPaths: indexedPaths))
    }

    static func typeName(_ value: BSON) -> String {
        switch value {
        case .double: "Double"
        case .string, .symbol: "String"
        case .document(let document): document.keys.starts(with: ["$ref", "$id"]) ? "DBRef" : "Document"
        case .array: "Array"
        case .binary(let subtype, let data): subtype == 4 && data.count == 16 ? "UUID" : "Binary"
        case .undefined: "Undefined"
        case .objectId: "ObjectId"
        case .bool: "Boolean"
        case .date: "Date"
        case .null: "Null"
        case .regex: "RegularExpression"
        case .dbPointer: "DBRef"
        case .javascript, .javascriptWithScope: "JavaScript"
        case .int32: "Int32"
        case .timestamp: "Timestamp"
        case .int64: "Int64"
        case .decimal128: "Decimal128"
        case .minKey: "MinKey"
        case .maxKey: "MaxKey"
        }
    }

    private static func isNumeric(_ name: String) -> Bool {
        ["Int32", "Int64", "Double", "Decimal128"].contains(name)
    }

    static func round(_ value: Double, _ digits: Int = 2) -> Double {
        let factor = pow(10, Double(digits))
        return (value * factor).rounded() / factor
    }

    static func ratio(_ part: Int, _ total: Int) -> Double {
        total <= 0 ? 0 : round(Double(part) / Double(total), 4)
    }

    private struct TypeAccumulator {
        let name: String
        var count = 0
        var unique: Set<String> = []
        var truncated = false
        var minLength = Int.max
        var maxLength = 0
        var min = Double.infinity
        var max = -Double.infinity
        var sum = 0.0

        mutating func add(_ value: BSON) {
            count += 1
            switch value {
            case .string(let text), .symbol(let text):
                minLength = Swift.min(minLength, text.utf16.count)
                maxLength = Swift.max(maxLength, text.utf16.count)
            default: break
            }
            if MongoSchema.isNumeric(name), let number = value.number, number.isFinite {
                min = Swift.min(min, number)
                max = Swift.max(max, number)
                sum += number
            }
            if !truncated {
                if unique.count < MongoSchema.maxUniqueValues { unique.insert(value.canonicalEJSON) } else { truncated = true }
            }
        }

        func type(total: Int) -> MongoSession.Schema.FieldType {
            let numeric = MongoSchema.isNumeric(name) && count > 0 && min != .infinity
            let string = name == "String" && count > 0
            return MongoSession.Schema.FieldType(
                name: name, count: count, probability: MongoSchema.ratio(count, total),
                unique: truncated ? nil : unique.count,
                min: numeric ? .number(min) : nil, max: numeric ? .number(max) : nil,
                average: numeric ? MongoSchema.round(sum / Double(count)) : nil,
                minLength: string ? (minLength == .max ? 0 : minLength) : nil, maxLength: string ? maxLength : nil, fields: nil)
        }
    }

    private struct FieldAccumulator {
        var count = 0
        /// The sampled documents that have the field, and the last one counted.
        var documents = 0
        var lastDocument = -1
        var order: [String] = []
        var types: [String: TypeAccumulator] = [:]

        mutating func add(_ value: BSON, in document: Int) {
            count += 1
            if document != lastDocument {
                documents += 1
                lastDocument = document
            }
            let name = MongoSchema.typeName(value)
            if types[name] == nil {
                order.append(name)
                types[name] = TypeAccumulator(name: name)
            }
            types[name]!.add(value)
        }

        func field(path: String, total: Int) -> MongoSession.Schema.Field {
            let list = order.compactMap { types[$0]?.type(total: count) }
            // By count, most first; equal counts keep the order they were met in.
            let sorted = list.enumerated().sorted { $0.element.count != $1.element.count ? $0.element.count > $1.element.count : $0.offset < $1.offset }.map(\.element)
            return MongoSession.Schema.Field(path: path, name: path, count: count, probability: MongoSchema.ratio(documents, total), types: sorted)
        }
    }

    private static func suggestions(_ fields: [MongoSession.Schema.Field], indexedPaths: Set<String>) -> [String] {
        var suggestions: [String] = []
        let highCardinality = fields.filter { field in
            field.probability > 0.9 && field.types.contains { ($0.unique ?? 0) > 20 } && !indexedPaths.contains(field.path) && field.path != "_id"
        }
        for field in highCardinality.prefix(5) {
            suggestions.append("Field \"\(field.path)\" is present in \(Int((field.probability * 100).rounded()))% of documents and looks high-cardinality but is not indexed. Consider creating an index if you query on it.")
        }
        for field in fields.filter({ $0.types.count > 1 }).prefix(5) {
            suggestions.append("Field \"\(field.path)\" has \(field.types.count) different types (\(field.types.map(\.name).joined(separator: ", "))). Mixed types make queries and indexes less predictable.")
        }
        let arrays = fields.filter { $0.types.contains { $0.name == "Array" && $0.count > 0 } }
        if arrays.count > 3 {
            suggestions.append("\(arrays.count) array fields detected. Watch out for unbounded array growth (16 MB document limit).")
        }
        return suggestions
    }
}

/// An explain's plan as a tree with plain-language stages and insights — ported from the extension's explainHelper.ts.
enum MongoExplain {
    static func summarize(_ raw: BSON.Document, elapsedMS: Int) -> MongoSession.Explain {
        let planner = raw["queryPlanner"]?.document ?? [:]
        let winning = normalise(planner["winningPlan"]?.document)
        let stats = raw["executionStats"]?.document ?? cursorStats(raw) ?? shardStats(raw)
        let tree = nodes(raw, stats: raw["executionStats"]?.document?["executionStages"]?.document)
        let executionStats = stats.map {
            MongoSession.Explain.Stats(nReturned: $0["nReturned"]?.int, executionTimeMillis: ($0["executionTimeMillis"] ?? $0["executionTimeMillisEstimate"])?.int,
                                       totalKeysExamined: $0["totalKeysExamined"]?.int, totalDocsExamined: $0["totalDocsExamined"]?.int)
        }
        return MongoSession.Explain(tree: tree, insights: insights(raw, winning ?? firstShardPlan(raw), stats), executionStats: executionStats,
                                    elapsedMS: elapsedMS, rawText: BSON.document(raw).shell())
    }

    /// The plan of one explain reply as nodes: a find's winning plan, an aggregation's stages, and on a sharded
    /// cluster what each shard does — under the merge for a find, one node per shard for an aggregation.
    static func nodes(_ raw: BSON.Document, stats: BSON.Document?) -> [MongoSession.Explain.Node] {
        var tree: [MongoSession.Explain.Node] = []
        if let winning = normalise(raw["queryPlanner"]?.document?["winningPlan"]?.document) { tree.append(node(winning, stats)) }
        for stage in raw["stages"]?.array ?? [] {
            if let document = stage.document { tree.append(node(document, nil)) }
        }
        // An aggregation through mongos: the part each shard runs, then the merge.
        if let shards = raw["shards"]?.document {
            if let merge = raw["splitPipeline"]?.document?["mergerPart"]?.array, !merge.isEmpty {
                let stages = merge.compactMap(\.document).map { node($0, nil) }
                tree.append(MongoSession.Explain.Node(stage: "MERGE", description: "The shards' results merged: " + (raw["mergeType"]?.stringValue ?? "on mongos") + ".",
                                                      details: [:], children: stages))
            }
            for (name, value) in shards.fields {
                guard let shard = value.document else { continue }
                tree.append(MongoSession.Explain.Node(stage: "SHARD", description: name, details: shard["host"]?.stringValue.map { ["Host": $0] } ?? [:],
                                                      children: nodes(shard, stats: shard["executionStats"]?.document?["executionStages"]?.document)))
            }
        }
        return tree
    }

    /// An aggregation's own stats sit in its `$cursor` stage.
    static func cursorStats(_ raw: BSON.Document) -> BSON.Document? {
        (raw["stages"]?.array ?? []).lazy.compactMap { $0.document?["$cursor"]?.document?["executionStats"]?.document }.first
    }

    /// An aggregation through mongos: the shards' stats added up, the slowest shard's time.
    static func shardStats(_ raw: BSON.Document) -> BSON.Document? {
        guard let shards = raw["shards"]?.document, !shards.isEmpty else { return nil }
        let all = shards.fields.compactMap { $0.value.document.flatMap { $0["executionStats"]?.document ?? cursorStats($0) } }
        guard !all.isEmpty else { return nil }
        func sum(_ key: String) -> BSON { .int64(Int64(all.reduce(0) { $0 + ($1[key]?.int ?? 0) })) }
        return ["nReturned": sum("nReturned"), "totalKeysExamined": sum("totalKeysExamined"), "totalDocsExamined": sum("totalDocsExamined"),
                "executionTimeMillis": .int64(Int64(all.map { $0["executionTimeMillis"]?.int ?? 0 }.max() ?? 0))]
    }

    /// For the insights of a sharded aggregation: the first shard's plan.
    static func firstShardPlan(_ raw: BSON.Document) -> BSON.Document? {
        guard let shard = raw["shards"]?.document?.fields.first?.value.document else { return nil }
        return normalise(shard["queryPlanner"]?.document?["winningPlan"]?.document
            ?? (shard["stages"]?.array?.first?.document?["$cursor"]?.document?["queryPlanner"]?.document?["winningPlan"]?.document))
    }

    /// SBE plans wrap the classic one in `queryPlan`.
    static func normalise(_ plan: BSON.Document?) -> BSON.Document? {
        guard var plan else { return nil }
        if let inner = plan["queryPlan"]?.document {
            for field in inner.fields { plan[field.key] = field.value }
        }
        return plan
    }

    private static let interesting: [(String, String)] = [
        ("namespace", "Namespace"), ("indexName", "Index"), ("indexBounds", "Index bounds"), ("direction", "Direction"), ("filter", "Filter"),
        ("keyPattern", "Key pattern"), ("multikey", "Multikey"), ("isPartial", "Partial"), ("sparse", "Sparse"), ("unique", "Unique"),
        ("nReturned", "Returned"), ("executionTimeMillis", "Time (ms)"), ("totalKeysExamined", "Keys examined"),
        ("totalDocsExamined", "Docs examined"), ("sortPattern", "Sort pattern")
    ]

    static func node(_ plan: BSON.Document, _ stats: BSON.Document?) -> MongoSession.Explain.Node {
        let cursor = plan["$cursor"]?.document
        let cursorPlan = normalise(cursor?["queryPlanner"]?.document?["winningPlan"]?.document)
        // An aggregation stage other than $cursor: { $group: { … } }, shown by its name and body.
        if cursor == nil, plan["stage"] == nil, let first = plan.fields.first, first.key.hasPrefix("$") {
            var details = ["Stage": first.value.shell(width: 0)]
            if let returned = plan["nReturned"] { details["Returned"] = plain(returned) }
            if let time = plan["executionTimeMillisEstimate"] { details["Time (ms)"] = plain(time) }
            return MongoSession.Explain.Node(stage: first.key, description: describe(first.key), details: details, children: [])
        }
        let shown = cursorPlan ?? plan
        let stage = shown["stage"]?.stringValue ?? "UNKNOWN"
        var details: [String: String] = [:]
        for (key, label) in interesting {
            if let value = shown[key] { details[label] = key == "indexBounds" ? bounds(value) : plain(value) }
        }
        let ownStats = stats ?? cursor?["executionStats"]?.document?["executionStages"]?.document
        if let ownStats {
            for (key, label) in [("nReturned", "Returned"), ("executionTimeMillisEstimate", "Time (ms)"), ("totalKeysExamined", "Keys examined"),
                                 ("totalDocsExamined", "Docs examined"), ("keysExamined", "Keys examined"), ("docsExamined", "Docs examined")]
            where details[label] == nil {
                if let value = ownStats[key] { details[label] = plain(value) }
            }
        }
        var children: [MongoSession.Explain.Node] = []
        let inputStats = ownStats?["inputStage"]?.document
        if let input = shown["inputStage"]?.document { children.append(node(normalise(input) ?? input, inputStats)) }
        for (index, child) in (shown["inputStages"]?.array ?? []).enumerated() {
            if let document = child.document { children.append(node(document, ownStats?["inputStages"]?.array?[safe: index]?.document)) }
        }
        // A find through mongos: SHARD_MERGE / SINGLE_SHARD with each shard's own plan.
        for (index, shard) in (shown["shards"]?.array ?? []).enumerated() {
            guard let shard = shard.document else { continue }
            let shardStats = ownStats?["shards"]?.array?[safe: index]?.document?["executionStages"]?.document
            let plan = normalise(shard["winningPlan"]?.document)
            children.append(MongoSession.Explain.Node(stage: "SHARD", description: shard["shardName"]?.stringValue ?? "",
                                                      details: shard["connectionString"]?.stringValue.map { ["Host": $0] } ?? [:],
                                                      children: plan.map { [node($0, shardStats)] } ?? []))
        }
        return MongoSession.Explain.Node(stage: stage, description: describe(stage), details: details, children: children)
    }

    /// As JSON.stringify writes what the driver returns.
    static func plain(_ value: BSON) -> String {
        switch value {
        case .string(let text), .symbol(let text): return text
        default: return json(value)
        }
    }

    static func json(_ value: BSON) -> String {
        switch value {
        case .string(let text), .symbol(let text): return BSON.quote(text)
        case .int32(let number): return String(number)
        case .int64(let number): return String(number)
        case .double(let number): return number.isFinite ? JSNumber.format(number) : "null"
        case .bool(let flag): return flag ? "true" : "false"
        case .null, .undefined: return "null"
        case .objectId(let bytes): return BSON.quote(BSON.hex(bytes))
        case .date(let ms): return BSON.quote(BSON.isoDate(ms))
        case .array(let items): return "[" + items.map(json).joined(separator: ",") + "]"
        case .document(let document): return "{" + document.fields.map { BSON.quote($0.key) + ":" + json($0.value) }.joined(separator: ",") + "}"
        default: return value.canonicalEJSON
        }
    }

    /// `{ field: ["[\"RUS\", \"RUS\"]"] }` as `field: ["RUS","RUS"]`, a field a line.
    static func bounds(_ value: BSON) -> String {
        guard let document = value.document else { return plain(value) }
        return document.fields.map { field, bounds in
            let rendered = bounds.array.map { items in
                items.map { item in
                    let text = item.stringValue ?? plain(item)
                    return JSONNode.parse(text)?.json ?? text
                }.joined(separator: ", ")
            } ?? plain(bounds)
            return "\(field): \(rendered)"
        }.joined(separator: "\n")
    }

    private static func stages(_ plan: BSON.Document?) -> [String] {
        guard let plan else { return [] }
        var list = plan["stage"]?.stringValue.map { [$0] } ?? []
        list += stages(plan["inputStage"]?.document)
        for child in plan["inputStages"]?.array ?? [] { list += stages(child.document) }
        return list
    }

    private static func indexName(_ plan: BSON.Document?) -> String? {
        guard let plan else { return nil }
        return plan["indexName"]?.stringValue ?? indexName(plan["inputStage"]?.document)
    }

    static func insights(_ raw: BSON.Document, _ winning: BSON.Document?, _ stats: BSON.Document?) -> [String] {
        var insights: [String] = []
        let list = stages(winning)
        if list.contains("COLLSCAN") {
            insights.append("⚠️ This query performed a **collection scan**. If it runs frequently, create an index covering the filter fields.")
        }
        if list.contains("IXSCAN") {
            insights.append("✅ An index was used\(indexName(winning).map { ": `\($0)`" } ?? "").")
        }
        if list.contains("SORT") {
            insights.append("⚠️ An in-memory **SORT** stage was required. An index matching the sort order can remove it.")
        }
        if list.contains("EOFSORT") {
            insights.append("🔴 The sort **spilled to disk** (EOFSORT). This is expensive — add a supporting index.")
        }
        if list.contains("SHARDING_FILTER") {
            insights.append("ℹ️ Results were filtered by shard key — the query targets multiple shards.")
        }
        if let stats {
            let returned = stats["nReturned"]?.number ?? 0
            let examined = stats["totalDocsExamined"]?.number ?? 0
            let keys = stats["totalKeysExamined"]?.number ?? 0
            let millis = stats["executionTimeMillis"]?.number ?? 0
            if examined > 0, returned > 0, examined / returned > 10 {
                insights.append("⚠️ Examined \(JSNumber.format(examined)) documents to return \(JSNumber.format(returned)) (ratio \(String(format: "%.1f", examined / returned)):1). A more selective index would reduce this.")
            }
            if keys > 0, examined == 0 {
                insights.append("✅ The query was **covered** by the index — no documents were fetched.")
            }
            if millis > 100 {
                insights.append("⏱️ Execution took \(JSNumber.format(millis)) ms.")
            }
        }
        if let hint = raw["command"]?.document?["hint"] {
            insights.append("ℹ️ A hint was used: `\(json(hint))`.")
        }
        if insights.isEmpty { insights.append("No notable performance signals detected for this plan.") }
        return insights
    }

    static func describe(_ stage: String) -> String {
        let descriptions: [String: String] = [
            "COLLSCAN": "Collection scan — every document in the collection was examined. Add an index to avoid this.",
            "IXSCAN": "Index scan — documents were located using an index.",
            "FETCH": "Documents were fetched from storage by record id.",
            "IDHACK": "Fast path lookup by _id.",
            "SHARDING_FILTER": "Documents were filtered by shard key.",
            "SHARD_MERGE": "mongos merged the results of several shards.",
            "SINGLE_SHARD": "The query went to one shard only.",
            "SHARD": "What this shard ran.",
            "MERGE": "Where the shards' results come together.",
            "SORT": "An in-memory sort was performed. Consider an index that matches the sort.",
            "SORT_MERGE": "Sorted results from multiple indexes were merged.",
            "LIMIT": "Result set was truncated by $limit.",
            "SKIP": "Documents were skipped.",
            "PROJECTION_COVERED": "Projection was satisfied entirely from the index (no fetch needed).",
            "PROJECTION_SIMPLE": "A simple projection was applied.",
            "COUNT": "Count operation.",
            "COUNT_SCAN": "Count satisfied from an index.",
            "SUBPLAN": "A sub-plan was used (e.g. for $or).",
            "AND_SORTED": "Intersection of sorted input stages.",
            "OR": "Union of input stages.",
            "EOFSORT": "External (disk) sort — the sort spilled to disk.",
            "DISTINCT_SCAN": "Distinct values were read directly from an index.",
            "TEXT_MATCH": "Text search match phase.",
            "TEXT": "Text search.",
            "GEO_NEAR": "Geospatial $near query.",
            "GEO_SORT_KEY_GENERATOR": "Geospatial sort key generation.",
            "NEED_TIME": "Stage requested more time from its child.",
            "RECORD_STORE_FAST_COUNT": "Fast count from the storage engine.",
            "GROUP": "Grouping stage.",
            "UNPACK": "Time-series bucket unpacking.",
            "$_internalSearchMongotRemote": "Atlas Search query executed on the search node.",
            "$cursor": "Aggregation cursor over the source collection.",
            "$match": "$match stage.", "$group": "$group stage.", "$sort": "$sort stage.", "$limit": "$limit stage.", "$skip": "$skip stage.",
            "$project": "$project stage.", "$lookup": "$lookup (join) stage.", "$unwind": "$unwind stage.", "$facet": "$facet stage.",
            "$count": "$count stage.", "$addFields": "$addFields stage.", "$set": "$set stage.", "$replaceRoot": "$replaceRoot stage.",
            "$out": "$out stage — writes results to a collection.", "$merge": "$merge stage — writes results to a collection.",
            "$search": "Atlas Search stage.", "$vectorSearch": "Atlas Vector Search stage.", "$sample": "$sample stage.",
            "$bucket": "$bucket stage.", "$graphLookup": "$graphLookup stage."
        ]
        return descriptions[stage] ?? "Execution stage: \(stage)"
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
