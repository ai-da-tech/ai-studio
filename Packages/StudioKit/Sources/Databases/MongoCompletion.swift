import Foundation

/// Completion for the query bar's Filter, Project and Sort and for the aggregation pipeline, ported from the
/// mongo-compass extension's queryAutocomplete.ts. The text before the caret says where the caret is — a key or a
/// value, and inside which object (the document, a field's operators, an `$and` element, a pipeline stage, an
/// expression) — and the suggestions come from the sampled field paths and a catalogue of stages, operators,
/// constructors and values for that place and the field's type. A suggestion's `insert` marks with `|` where the
/// caret goes after it; `apply` puts it in as the extension does.
public enum MongoCompletion {
    public enum Kind: Sendable { case filter, project, sort, pipeline }

    public struct Field: Sendable, Equatable {
        public let path: String
        /// BSON type names seen there, such as String or ObjectId.
        public let types: [String]
        /// For arrays: the types of their scalar elements.
        public let elementTypes: [String]

        public init(path: String, types: [String], elementTypes: [String] = []) {
            self.path = path
            self.types = types
            self.elementTypes = elementTypes
        }
    }

    public struct Suggestion: Sendable, Equatable, Identifiable {
        public enum Role: Sendable { case field, `operator`, value }

        public let label: String
        public let detail: String
        public let role: Role
        /// What goes in; `|` is where the caret goes on, a new line continues at the line's indentation.
        public let insert: String
        /// Offered anywhere, not for this place or the field's type: lists opened by themselves leave these out.
        public var generic = false
        /// Replaces from this UTF-16 offset instead of the typed word's start.
        public var replaceFrom: Int?
        /// New lines are indented as the line holding this offset.
        public var indentFrom: Int?
        public var id: String { label + "\u{0}" + insert }
    }

    // MARK: Fields

    /// Field paths of `documents` with their types, nested documents and documents in arrays included.
    static func fields(of documents: [BSON.Document]) -> [Field] {
        var order: [String] = []
        var types: [String: [String]] = [:]
        var elements: [String: [String]] = [:]
        func add(_ type: String, to list: inout [String]) { if !list.contains(type) { list.append(type) } }
        func visit(_ document: BSON.Document, _ prefix: String) {
            for (key, value) in document.fields {
                let path = prefix.isEmpty ? key : "\(prefix).\(key)"
                if types[path] == nil { order.append(path); types[path] = [] }
                add(MongoSchema.typeName(value), to: &types[path]!)
                if case .document(let inner) = value { visit(inner, path) }
                for item in value.array ?? [] {
                    if case .document(let inner) = item {
                        visit(inner, path)
                    } else {
                        add(MongoSchema.typeName(item), to: &elements[path, default: []])
                    }
                }
            }
        }
        documents.forEach { visit($0, "") }
        return order.sorted().map { Field(path: $0, types: types[$0] ?? [], elementTypes: elements[$0] ?? []) }
    }

    // MARK: Catalogues

    static func op(_ label: String, _ detail: String, _ insert: String? = nil) -> Suggestion {
        Suggestion(label: label, detail: detail, role: .operator, insert: insert ?? "\(label): |")
    }

    static func value(_ label: String, _ detail: String, _ insert: String? = nil) -> Suggestion {
        Suggestion(label: label, detail: detail, role: .value, insert: insert ?? label)
    }

    static func key(_ label: String, _ detail: String, _ insert: String? = nil) -> Suggestion {
        Suggestion(label: label, detail: detail, role: .field, insert: insert ?? "\(label): |")
    }

    static let rootFilterOperators = [
        op("$and", "All conditions must match", "$and: [{ | }]"),
        op("$or", "Any condition must match", "$or: [{ | }]"),
        op("$nor", "No condition may match", "$nor: [{ | }]"),
        op("$expr", "Aggregation expression", "$expr: { | }"),
        op("$text", "Full-text search", #"$text: { $search: "|" }"#),
        op("$where", "JavaScript predicate", #"$where: "|""#),
        op("$jsonSchema", "Match a JSON Schema", "$jsonSchema: { | }"),
        op("$comment", "Attach a comment", #"$comment: "|""#),
    ]

    static let fieldOperators = [
        op("$eq", "Equal to"), op("$ne", "Not equal to"), op("$gt", "Greater than"), op("$gte", "Greater than or equal"),
        op("$lt", "Less than"), op("$lte", "Less than or equal"),
        op("$in", "Matches any value in array", "$in: [|]"), op("$nin", "Matches no value in array", "$nin: [|]"),
        op("$exists", "Field is present", "$exists: true|"), op("$type", "Field has BSON type", #"$type: "|""#),
        op("$regex", "Matches a regular expression", "$regex: /|/"), op("$options", "Regex options", #"$options: "|""#),
        op("$not", "Negates an operator expression", "$not: { | }"),
        op("$elemMatch", "Array element matches all conditions", "$elemMatch: { | }"),
        op("$all", "Array contains all values", "$all: [|]"), op("$size", "Array has length"),
        op("$mod", "Divisor and remainder", "$mod: [|, 0]"),
        op("$bitsAllSet", "All bit positions set"), op("$bitsAnySet", "Any bit position set"),
        op("$bitsAllClear", "All bit positions clear"), op("$bitsAnyClear", "Any bit position clear"),
        op("$geoWithin", "Within a geometry", "$geoWithin: { $geometry: | }"),
        op("$geoIntersects", "Intersects a geometry", "$geoIntersects: { $geometry: | }"),
        op("$near", "Near a point", #"$near: { $geometry: { type: "Point", coordinates: [|] } }"#),
        op("$nearSphere", "Near a point on a sphere", #"$nearSphere: { $geometry: { type: "Point", coordinates: [|] } }"#),
    ]

    static let textOperators = [
        op("$search", "Search string", #"$search: "|""#), op("$language", "Text index language", #"$language: "|""#),
        op("$caseSensitive", "Case-sensitive search", "$caseSensitive: true|"),
        op("$diacriticSensitive", "Diacritic-sensitive search", "$diacriticSensitive: true|"),
    ]

    static let projectionOperators = [
        op("$slice", "Limit array elements"), op("$elemMatch", "First matching array element", "$elemMatch: { | }"),
        op("$meta", "Text search metadata", #"$meta: "textScore"|"#),
    ]

    static let filterValues: [Suggestion] = [
        value("ObjectId", #"ObjectId("…")"#, #"ObjectId("|")"#), value("ISODate", #"ISODate("…")"#, #"ISODate("|")"#),
        value("NumberLong", "Int64", "NumberLong(|)"), value("NumberInt", "Int32", "NumberInt(|)"),
        value("NumberDecimal", "Decimal128", #"NumberDecimal("|")"#), value("UUID", #"UUID("…")"#, #"UUID("|")"#),
        value("RegExp", "Regular expression", "/|/"), value("true", "Boolean"), value("false", "Boolean"), value("null", "Null or missing"),
    ].map { var item = $0; item.generic = true; return item }

    static let numericTypes: Set = ["Int32", "Int64", "Double", "Decimal128"]

    /// A literal of the given BSON types, as an operand (`$gt: |`, `$in: [|]`).
    static func scalarValues(_ types: [String]) -> [Suggestion] {
        types.flatMap { type -> [Suggestion] in
            switch type {
            case "String": [value("\"…\"", "String", "\"|\"")]
            case "Date": [value("ISODate", "Date", #"ISODate("|")"#)]
            case "ObjectId": [value("ObjectId", "ObjectId", #"ObjectId("|")"#)]
            case "Int64": [value("NumberLong", "Int64", "NumberLong(|)")]
            case "Decimal128": [value("NumberDecimal", "Decimal128", #"NumberDecimal("|")"#)]
            case "UUID": [value("UUID", "UUID", #"UUID("|")"#)]
            case "Boolean": [value("true", "Boolean"), value("false", "Boolean")]
            case "Null": [value("null", "Null")]
            default: []
            }
        }
    }

    /// What to write right after `field: ` in a filter, by the field's sampled types.
    static func typedFilterValues(_ field: Field) -> [Suggestion] {
        var out: [Suggestion] = []
        for type in field.types {
            if type == "String" {
                out += [value("\"…\"", "String · exact match", "\"|\""), value("/regex/", "String · regular expression", "/|/"),
                        value("$regex", "String · case-insensitive", #"{ $regex: /|/, $options: "i" }"#),
                        value("$in", "String · any of", #"{ $in: ["|"] }"#), value("$ne", "String · not equal", #"{ $ne: "|" }"#)]
            } else if numericTypes.contains(type) {
                out += scalarValues([type]).map { Suggestion(label: $0.label, detail: "\(type) · exact match", role: .value, insert: $0.insert) }
                out += [value("$gt", "\(type) · greater than", "{ $gt: | }"), value("$gte", "\(type) · greater or equal", "{ $gte: | }"),
                        value("$lt", "\(type) · less than", "{ $lt: | }"), value("$lte", "\(type) · less or equal", "{ $lte: | }"),
                        value("range", "\(type) · from … to", "{ $gte: |, $lt:  }"), value("$in", "\(type) · any of", "{ $in: [|] }")]
            } else if type == "Date" {
                out += [value("ISODate", "Date · exact match", #"ISODate("|")"#), value("$gte", "Date · on or after", #"{ $gte: ISODate("|") }"#),
                        value("$lt", "Date · before", #"{ $lt: ISODate("|") }"#),
                        value("range", "Date · from … to", #"{ $gte: ISODate("|"), $lt: ISODate("") }"#)]
            } else if type == "ObjectId" {
                out += [value("ObjectId", "ObjectId · exact match", #"ObjectId("|")"#), value("$in", "ObjectId · any of", #"{ $in: [ObjectId("|")] }"#)]
            } else if type == "Boolean" {
                out += [value("true", "Boolean"), value("false", "Boolean")]
            } else if type == "UUID" {
                out.append(value("UUID", "UUID · exact match", #"UUID("|")"#))
            } else if type == "Array" {
                out += scalarValues(field.elementTypes).map { Suggestion(label: $0.label, detail: "Array · has element (\($0.detail))", role: .value, insert: $0.insert) }
                out += [value("$elemMatch", "Array · element matches", "{ $elemMatch: { | } }"), value("$all", "Array · contains all", "{ $all: [|] }"),
                        value("$in", "Array · contains any", "{ $in: [|] }"), value("$size", "Array · has length", "{ $size: | }"),
                        value("not empty", "Array · has elements", "{ $exists: true, $ne: [] }|")]
            } else if type == "Document" {
                out.append(value("{ }", "Document · exact match", "{ | }"))
            } else if type == "Null" {
                out.append(value("null", "Null or missing"))
            }
        }
        if !field.types.isEmpty { out.append(value("$exists", "Field is present", "{ $exists: true }|")) }
        return unique(out)
    }

    static func unique(_ items: [Suggestion]) -> [Suggestion] {
        var seen: Set<String> = []
        return items.filter { seen.insert($0.id).inserted }
    }

    /// Values for `field: |` in a projection.
    static func projectionValues(_ field: Field?) -> [Suggestion] {
        var out = [value("1", "Include field"), value("0", "Exclude field")]
        if field?.types.contains("Array") == true {
            out += [value("$slice", "Array · first N elements", "{ $slice: | }"), value("$elemMatch", "Array · first matching element", "{ $elemMatch: { | } }")]
        }
        var meta = value("$meta", "Text search score", #"{ $meta: "textScore" }|"#)
        meta.generic = true
        return out + [meta]
    }

    static let sortValues: [Suggestion] = {
        var meta = value("$meta", "Text search score", #"{ $meta: "textScore" }|"#)
        meta.generic = true
        return [value("1", "Ascending"), value("-1", "Descending"), meta]
    }()

    static let booleanValues = [value("true", "Boolean"), value("false", "Boolean")]

    static let bsonTypeAliases = ["double", "string", "object", "array", "binData", "objectId", "bool", "date", "null",
                                  "regex", "javascript", "int", "timestamp", "long", "decimal", "number", "minKey", "maxKey"]

    static let regexOptions = [value("\"i\"", "Case-insensitive"), value("\"m\"", "Multiline anchors"),
                               value("\"s\"", "Dot matches newlines"), value("\"x\"", "Ignore whitespace")]

    /// Sampled types → the constructor their values are written with.
    static let typeToValue = ["ObjectId": "ObjectId", "Date": "ISODate", "Int64": "NumberLong", "Int32": "NumberInt",
                              "Decimal128": "NumberDecimal", "UUID": "UUID", "Boolean": "true"]

    /// Pipeline stages: the key and its value, without the braces around.
    static let stages = [
        op("$match", "Filter documents", "$match: {\n  |\n}"),
        op("$project", "Select or compute fields", "$project: {\n  |\n}"),
        op("$addFields", "Add computed fields", "$addFields: {\n  |\n}"),
        op("$set", "Add computed fields (alias of $addFields)", "$set: {\n  |\n}"),
        op("$unset", "Remove fields", #"$unset: ["|"]"#),
        op("$group", "Group documents by a key", "$group: {\n  _id: \"$|\",\n  count: { $sum: 1 }\n}"),
        op("$sort", "Sort documents", "$sort: {\n  |\n}"),
        op("$limit", "Limit result count", "$limit: |"),
        op("$skip", "Skip documents", "$skip: |"),
        op("$unwind", "One document per array element", #"$unwind: "$|""#),
        op("$lookup", "Join another collection", "$lookup: {\n  from: \"|\",\n  localField: \"\",\n  foreignField: \"\",\n  as: \"\"\n}"),
        op("$graphLookup", "Recursive lookup", "$graphLookup: {\n  from: \"|\",\n  startWith: \"$\",\n  connectFromField: \"\",\n  connectToField: \"\",\n  as: \"\"\n}"),
        op("$facet", "Run multiple sub-pipelines", "$facet: {\n  |: []\n}"),
        op("$bucket", "Group into explicit buckets", "$bucket: {\n  groupBy: \"$|\",\n  boundaries: [],\n  default: \"Other\"\n}"),
        op("$bucketAuto", "Group into evenly sized buckets", "$bucketAuto: {\n  groupBy: \"$|\",\n  buckets: 5\n}"),
        op("$count", "Count documents", #"$count: "|""#),
        op("$sortByCount", "Group and count by value", #"$sortByCount: "$|""#),
        op("$replaceRoot", "Replace the root document", #"$replaceRoot: { newRoot: "$|" }"#),
        op("$replaceWith", "Replace the root document", #"$replaceWith: "$|""#),
        op("$sample", "Random sample", "$sample: { size: | }"),
        op("$unionWith", "Append another collection", #"$unionWith: { coll: "|", pipeline: [] }"#),
        op("$setWindowFields", "Window functions", "$setWindowFields: {\n  partitionBy: \"$|\",\n  sortBy: {},\n  output: {}\n}"),
        op("$densify", "Fill gaps in a sequence", #"$densify: { field: "|", range: { step: 1, bounds: "full" } }"#),
        op("$fill", "Fill missing values", #"$fill: { output: { |: { method: "linear" } } }"#),
        op("$redact", "Restrict content by expression", "$redact: { | }"),
        op("$geoNear", "Sort by distance (first stage)", "$geoNear: {\n  near: { type: \"Point\", coordinates: [|] },\n  distanceField: \"distance\"\n}"),
        op("$search", "Atlas Search (first stage)", "$search: {\n  index: \"default\",\n  text: { query: \"|\", path: \"\" }\n}"),
        op("$searchMeta", "Atlas Search metadata", "$searchMeta: { | }"),
        op("$vectorSearch", "Atlas Vector Search (first stage)", "$vectorSearch: {\n  index: \"|\",\n  path: \"\",\n  queryVector: [],\n  numCandidates: 100,\n  limit: 10\n}"),
        op("$indexStats", "Index usage statistics", "$indexStats: {}|"),
        op("$collStats", "Collection statistics", "$collStats: { storageStats: {} }|"),
        op("$out", "Write results to a collection", #"$out: "|""#),
        op("$merge", "Merge results into a collection", #"$merge: { into: "|" }"#),
    ]

    /// Keys an object-valued stage takes.
    static let stageKeys: [String: [Suggestion]] = [
        "$lookup": [key("from", "Collection to join", #"from: "|""#), key("localField", "Field in the input documents", #"localField: "|""#),
                    key("foreignField", "Field in the \"from\" collection", #"foreignField: "|""#), key("as", "Output array field", #"as: "|""#),
                    key("let", "Variables for the sub-pipeline", "let: { | }"), key("pipeline", "Sub-pipeline on the joined collection", "pipeline: [|]")],
        "$graphLookup": [key("from", "Collection to search", #"from: "|""#), key("startWith", "Expression to start from", #"startWith: "$|""#),
                         key("connectFromField", "Field to recurse from", #"connectFromField: "|""#),
                         key("connectToField", "Field to match against", #"connectToField: "|""#), key("as", "Output array field", #"as: "|""#),
                         key("maxDepth", "Maximum recursion depth"), key("depthField", "Field holding the depth", #"depthField: "|""#),
                         key("restrictSearchWithMatch", "Filter for the search", "restrictSearchWithMatch: { | }")],
        "$unwind": [key("path", "Array field to unwind", #"path: "$|""#), key("includeArrayIndex", "Field holding the element index", #"includeArrayIndex: "|""#),
                    key("preserveNullAndEmptyArrays", "Keep documents without elements", "preserveNullAndEmptyArrays: true|")],
        "$replaceRoot": [key("newRoot", "Document to promote", #"newRoot: "$|""#)],
        "$sample": [key("size", "Number of documents")],
        "$bucket": [key("groupBy", "Expression to bucket by", #"groupBy: "$|""#), key("boundaries", "Bucket boundaries", "boundaries: [|]"),
                    key("default", "Bucket for values outside boundaries", #"default: "|""#), key("output", "Accumulated output fields", "output: { | }")],
        "$bucketAuto": [key("groupBy", "Expression to bucket by", #"groupBy: "$|""#), key("buckets", "Number of buckets"),
                        key("output", "Accumulated output fields", "output: { | }"), key("granularity", "Preferred number series", #"granularity: "|""#)],
        "$unionWith": [key("coll", "Collection to append", #"coll: "|""#), key("pipeline", "Pipeline on that collection", "pipeline: [|]")],
        "$merge": [key("into", "Target collection", #"into: "|""#), key("on", "Field(s) identifying documents", #"on: "|""#),
                   key("whenMatched", "replace | keepExisting | merge | fail | pipeline", #"whenMatched: "|""#),
                   key("whenNotMatched", "insert | discard | fail", #"whenNotMatched: "|""#)],
        "$setWindowFields": [key("partitionBy", "Partition expression", #"partitionBy: "$|""#), key("sortBy", "Sort within partitions", "sortBy: { | }"),
                             key("output", "Window output fields", "output: { | }")],
        "$geoNear": [key("near", "Point to measure from", #"near: { type: "Point", coordinates: [|] }"#),
                     key("distanceField", "Output distance field", #"distanceField: "|""#), key("maxDistance", "Maximum distance (meters)"),
                     key("minDistance", "Minimum distance (meters)"), key("query", "Additional filter", "query: { | }"),
                     key("spherical", "Spherical geometry", "spherical: true|"), key("key", "Geospatial index field", #"key: "|""#)],
    ]

    /// Stage keys whose string value is a plain field name, not a `$field` reference.
    static let fieldNameKeys: Set = ["localField", "foreignField", "connectFromField", "connectToField", "field"]

    static let accumulators = [
        op("$sum", "Sum (use 1 to count)", "$sum: |"), op("$avg", "Average", #"$avg: "$|""#), op("$min", "Minimum", #"$min: "$|""#),
        op("$max", "Maximum", #"$max: "$|""#), op("$first", "First value in group", #"$first: "$|""#), op("$last", "Last value in group", #"$last: "$|""#),
        op("$push", "Array of all values", #"$push: "$|""#), op("$addToSet", "Array of unique values", #"$addToSet: "$|""#),
        op("$count", "Number of documents", "$count: {}|"), op("$mergeObjects", "Merge documents", #"$mergeObjects: "$|""#),
        op("$stdDevPop", "Population standard deviation", #"$stdDevPop: "$|""#), op("$stdDevSamp", "Sample standard deviation", #"$stdDevSamp: "$|""#),
        op("$top", "Top element by sort", #"$top: { sortBy: { | }, output: "$" }"#), op("$bottom", "Bottom element by sort", #"$bottom: { sortBy: { | }, output: "$" }"#),
        op("$topN", "Top N elements by sort", #"$topN: { n: |, sortBy: {}, output: "$" }"#), op("$firstN", "First N values", #"$firstN: { n: |, input: "$" }"#),
        op("$lastN", "Last N values", #"$lastN: { n: |, input: "$" }"#), op("$maxN", "N largest values", #"$maxN: { n: |, input: "$" }"#),
        op("$minN", "N smallest values", #"$minN: { n: |, input: "$" }"#),
    ]

    static let expressionOperators = [
        op("$eq", "Values are equal", #"$eq: ["$|", ]"#), op("$ne", "Values differ", #"$ne: ["$|", ]"#), op("$gt", "First is greater", #"$gt: ["$|", ]"#),
        op("$gte", "First is greater or equal", #"$gte: ["$|", ]"#), op("$lt", "First is less", #"$lt: ["$|", ]"#),
        op("$lte", "First is less or equal", #"$lte: ["$|", ]"#), op("$and", "All expressions true", "$and: [|]"), op("$or", "Any expression true", "$or: [|]"),
        op("$not", "Negate an expression", "$not: [|]"), op("$in", "Value is in array", #"$in: ["$|", []]"#),
        op("$cond", "If / then / else", "$cond: { if: |, then: , else:  }"), op("$ifNull", "First non-null value", #"$ifNull: ["$|", ]"#),
        op("$switch", "Multi-branch condition", "$switch: { branches: [{ case: |, then:  }], default:  }"),
        op("$add", "Add numbers or dates", #"$add: ["$|", ]"#), op("$subtract", "Subtract", #"$subtract: ["$|", ]"#),
        op("$multiply", "Multiply", #"$multiply: ["$|", ]"#), op("$divide", "Divide", #"$divide: ["$|", ]"#), op("$mod", "Remainder", #"$mod: ["$|", ]"#),
        op("$abs", "Absolute value", #"$abs: "$|""#), op("$round", "Round to a place", #"$round: ["$|", 0]"#), op("$floor", "Round down", #"$floor: "$|""#),
        op("$ceil", "Round up", #"$ceil: "$|""#), op("$concat", "Concatenate strings", #"$concat: ["$|", ]"#), op("$substrCP", "Substring", #"$substrCP: ["$|", 0, 1]"#),
        op("$toLower", "Lower-case string", #"$toLower: "$|""#), op("$toUpper", "Upper-case string", #"$toUpper: "$|""#),
        op("$trim", "Trim whitespace", #"$trim: { input: "$|" }"#), op("$split", "Split a string", #"$split: ["$|", ""]"#),
        op("$strLenCP", "String length", #"$strLenCP: "$|""#), op("$regexMatch", "String matches regex", #"$regexMatch: { input: "$|", regex: // }"#),
        op("$dateToString", "Format a date", #"$dateToString: { format: "%Y-%m-%d", date: "$|" }"#),
        op("$dateFromString", "Parse a date", #"$dateFromString: { dateString: "$|" }"#), op("$dateTrunc", "Truncate a date", #"$dateTrunc: { date: "$|", unit: "day" }"#),
        op("$dateDiff", "Difference between dates", #"$dateDiff: { startDate: "$|", endDate: "$", unit: "day" }"#),
        op("$dateAdd", "Add to a date", #"$dateAdd: { startDate: "$|", unit: "day", amount: 1 }"#), op("$year", "Year of a date", #"$year: "$|""#),
        op("$month", "Month of a date", #"$month: "$|""#), op("$dayOfMonth", "Day of month", #"$dayOfMonth: "$|""#), op("$hour", "Hour of a date", #"$hour: "$|""#),
        op("$size", "Array length", #"$size: "$|""#), op("$arrayElemAt", "Element at index", #"$arrayElemAt: ["$|", 0]"#),
        op("$first", "First array element", #"$first: "$|""#), op("$last", "Last array element", #"$last: "$|""#), op("$slice", "Sub-array", #"$slice: ["$|", 1]"#),
        op("$filter", "Filter array elements", #"$filter: { input: "$|", as: "item", cond: {} }"#),
        op("$map", "Transform array elements", #"$map: { input: "$|", as: "item", in: {} }"#),
        op("$reduce", "Fold an array", #"$reduce: { input: "$|", initialValue: 0, in: {} }"#),
        op("$concatArrays", "Concatenate arrays", #"$concatArrays: ["$|", ]"#), op("$setUnion", "Union of arrays", #"$setUnion: ["$|", ]"#),
        op("$mergeObjects", "Merge documents", #"$mergeObjects: ["$|", ]"#), op("$objectToArray", "Document to k/v array", #"$objectToArray: "$|""#),
        op("$arrayToObject", "k/v array to document", #"$arrayToObject: "$|""#), op("$toString", "Convert to string", #"$toString: "$|""#),
        op("$toInt", "Convert to Int32", #"$toInt: "$|""#), op("$toDouble", "Convert to Double", #"$toDouble: "$|""#),
        op("$toDate", "Convert to Date", #"$toDate: "$|""#), op("$toObjectId", "Convert to ObjectId", #"$toObjectId: "$|""#),
        op("$type", "BSON type name", #"$type: "$|""#), op("$literal", "Value without parsing", "$literal: |"),
        op("$let", "Define variables", "$let: { vars: { | }, in: {} }"), op("$sum", "Sum of values", #"$sum: "$|""#),
        op("$avg", "Average of values", #"$avg: "$|""#), op("$min", "Minimum of values", #"$min: "$|""#), op("$max", "Maximum of values", #"$max: "$|""#),
    ]

    static let systemVariables = [value("$$ROOT", "The whole input document"), value("$$CURRENT", "The current document"),
                                  value("$$NOW", "Current date and time"), value("$$REMOVE", "Remove the field")]

    // MARK: Where the caret is

    struct Frame: Equatable {
        enum Bracket { case brace, bracket }
        var type: Bracket
        /// The key whose value this is; nil at the top.
        var key: String?
        /// The last key written inside this object.
        var currentKey: String?
        /// The opening bracket's offset.
        var start: Int
    }

    struct Context: Equatable {
        enum Position { case key, value }
        var position: Position
        /// The word being typed, without a leading quote.
        var token: String
        /// Where the replaced range starts (with a leading quote, if any).
        var replaceStart: Int
        /// Where the spaces and comma before `replaceStart` start.
        var separatorStart: Int
        var quote: String
        var stack: [Frame]
        /// Nothing is open yet: what goes in is wrapped in `{ }`.
        var wrap: Bool
        var inString: Bool
    }

    static func isWord(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95 || unit == 36 || unit == 46
    }

    static func isSpace(_ unit: UInt16) -> Bool { unit == 32 || unit == 9 || unit == 10 || unit == 13 }

    /// What is being typed at `caret` (a UTF-16 offset) in `text`.
    static func analyze(_ text: String, caret: Int) -> Context {
        let before = Array(text.utf16.prefix(caret))
        // The token: a quote, then a minus and word characters, at the end.
        var tokenStart = before.count
        while tokenStart > 0, isWord(before[tokenStart - 1]) { tokenStart -= 1 }
        if tokenStart > 0, before[tokenStart - 1] == 45 { tokenStart -= 1 }
        var quote = ""
        var replaceStart = tokenStart
        if replaceStart > 0, before[replaceStart - 1] == 34 || before[replaceStart - 1] == 39 {
            quote = String(decoding: [before[replaceStart - 1]], as: UTF16.self)
            replaceStart -= 1
        }
        let token = String(decoding: before[tokenStart...], as: UTF16.self)
        let scanned = Array(before[..<replaceStart])

        var stack: [Frame] = []
        var lastWord: String?
        enum Last { case open, comma, colon, word, none }
        var last = Last.none
        var inString = false
        var index = 0
        while index < scanned.count {
            let unit = scanned[index]
            if unit == 34 || unit == 39 {
                var end = index + 1
                var content: [UInt16] = []
                while end < scanned.count, scanned[end] != unit {
                    if scanned[end] == 92 { end += 1 }
                    if end < scanned.count { content.append(scanned[end]) }
                    end += 1
                }
                inString = end >= scanned.count
                lastWord = String(decoding: content, as: UTF16.self)
                last = .word
                index = end + 1
                continue
            }
            if unit == 47, index + 1 < scanned.count, scanned[index + 1] == 47 {
                while index < scanned.count, scanned[index] != 10 { index += 1 }
                continue
            }
            if isWord(unit) {
                var end = index
                while end < scanned.count, isWord(scanned[end]) { end += 1 }
                lastWord = String(decoding: scanned[index..<end], as: UTF16.self)
                last = .word
                index = end
                continue
            }
            switch unit {
            case 123, 91:
                var key: String?
                if last == .colon, stack.last?.type == .brace {
                    key = stack.last?.currentKey
                } else if stack.last?.type == .bracket {
                    key = stack.last?.key
                }
                stack.append(Frame(type: unit == 123 ? .brace : .bracket, key: key, currentKey: nil, start: index))
                last = .open
            case 125, 93:
                if !stack.isEmpty { stack.removeLast() }
                last = .word
            case 58:
                if stack.last?.type == .brace { stack[stack.count - 1].currentKey = lastWord }
                last = .colon
            case 44:
                last = .comma
            default:
                if !isSpace(unit) { last = .word }
            }
            index += 1
        }

        let position: Context.Position = if let top = stack.last {
            top.type == .bracket ? .value : (last == .colon ? .value : .key)
        } else {
            .key
        }
        var separatorStart = scanned.count
        while separatorStart > 0, isSpace(scanned[separatorStart - 1]) { separatorStart -= 1 }
        if separatorStart > 0, scanned[separatorStart - 1] == 44 { separatorStart -= 1 }
        while separatorStart > 0, isSpace(scanned[separatorStart - 1]) { separatorStart -= 1 }
        let blank = scanned.allSatisfy(isSpace)
        return Context(position: position, token: token, replaceStart: replaceStart, separatorStart: separatorStart, quote: quote,
                       stack: stack, wrap: stack.isEmpty && blank, inString: inString)
    }

    // MARK: Building

    static let logicalArrayKeys: Set = ["$and", "$or", "$nor"]

    static func quoteKey(_ path: String) -> String {
        path.range(of: #"^[A-Za-z_$][\w$]*$"#, options: .regularExpression) != nil ? path : "\"\(path)\""
    }

    static func fieldSuggestions(_ fields: [Field], base: String = "") -> [Suggestion] {
        fields.compactMap { field in
            var path = field.path
            if !base.isEmpty {
                guard path.hasPrefix(base + ".") else { return nil }
                path = String(path.dropFirst(base.count + 1))
            }
            return Suggestion(label: path, detail: field.types.joined(separator: " | "), role: .field, insert: quoteKey(path) + ": |")
        }
    }

    static func fieldReferences(_ fields: [Field], quote: String) -> [Suggestion] {
        let q = quote.isEmpty ? "\"" : quote
        return fields.map { Suggestion(label: "$" + $0.path, detail: $0.types.joined(separator: " | "), role: .field, insert: "\(q)$\($0.path)\(q)|") }
            + systemVariables.map { Suggestion(label: $0.label, detail: $0.detail, role: .value, insert: "\(q)\($0.label)\(q)|") }
    }

    static func fieldNameStrings(_ fields: [Field], quote: String) -> [Suggestion] {
        let q = quote.isEmpty ? "\"" : quote
        return fields.map { Suggestion(label: $0.path, detail: $0.types.joined(separator: " | "), role: .field, insert: "\(q)\($0.path)\(q)|") }
    }

    static func elemMatchBase(_ stack: [Frame]) -> String {
        guard stack.count >= 2, let key = stack[stack.count - 2].key, !key.hasPrefix("$") else { return "" }
        return key
    }

    static func isArrayElement(_ stack: [Frame]) -> Bool {
        stack.count >= 2 && stack[stack.count - 2].type == .bracket
    }

    static func valueKey(_ stack: [Frame]) -> String? {
        guard let top = stack.last else { return nil }
        return top.type == .brace ? top.currentKey : top.key
    }

    static func filterKeySuggestions(_ stack: [Frame], _ fields: [Field]) -> [Suggestion] {
        guard let top = stack.last, let key = top.key, !(logicalArrayKeys.contains(key) && isArrayElement(stack)) else {
            return fieldSuggestions(fields) + rootFilterOperators
        }
        if stack.contains(where: { $0.key == "$expr" }) { return expressionOperators }
        switch key {
        case "$elemMatch": return fieldSuggestions(fields, base: elemMatchBase(stack)) + fieldOperators
        case "$text": return textOperators
        default: return fieldOperators
        }
    }

    static func filterValueSuggestions(_ context: Context, _ stack: [Frame], _ fields: [Field]) -> [Suggestion] {
        if stack.contains(where: { $0.key == "$expr" || $0.currentKey == "$expr" }) { return expressionValues(context, fields) }
        switch valueKey(stack) {
        case "$exists": return booleanValues
        case "$type": return bsonTypeAliases.map { value("\"\($0)\"", "BSON type alias") }
        case "$options": return regexOptions
        case "$and", "$or", "$nor": return context.quote.isEmpty ? [value("{ }", "Condition document", "{ | }")] : []
        default: break
        }
        guard context.quote.isEmpty else { return [] }
        let field = fieldAt(stack, fields)
        let operatorKey = valueKey(stack)
        var typed: [Suggestion] = []
        if let field, operatorKey.map({ !$0.hasPrefix("$") }) ?? true {
            typed = typedFilterValues(field)
        } else if let field, let operatorKey, !["$size", "$mod", "$exists", "$type", "$regex"].contains(operatorKey) {
            let arrayOperand = field.types.contains("Array") && ["$in", "$nin", "$all", "$eq", "$ne"].contains(operatorKey)
            typed = scalarValues(arrayOperand ? field.elementTypes : field.types)
        }
        let preferred = Set((field?.types ?? []).compactMap { typeToValue[$0] })
        return unique(typed + filterValues.filter { preferred.contains($0.label) } + filterValues.filter { !preferred.contains($0.label) })
    }

    static func fieldAt(_ stack: [Frame], _ fields: [Field]) -> Field? {
        guard let path = fieldPath(stack) else { return nil }
        return fields.first { $0.path == path } ?? fields.first { $0.path.hasSuffix("." + path) }
    }

    static func expressionValues(_ context: Context, _ fields: [Field]) -> [Suggestion] {
        context.token.hasPrefix("$") ? fieldReferences(fields, quote: context.quote) : []
    }

    static func fieldPath(_ stack: [Frame]) -> String? {
        for index in stack.indices.reversed() {
            let frame = stack[index]
            let candidates = index == stack.count - 1 ? [frame.currentKey, frame.key] : [frame.key]
            for case let candidate? in candidates where !candidate.hasPrefix("$") { return candidate }
        }
        return nil
    }

    static func querySuggestions(_ kind: Kind, _ context: Context, _ stack: [Frame], _ fields: [Field]) -> [Suggestion] {
        let atRoot = stack.count <= 1
        if kind == .filter {
            return context.position == .key ? filterKeySuggestions(stack, fields) : filterValueSuggestions(context, stack, fields)
        }
        if context.position == .value, !context.quote.isEmpty { return [] }
        if kind == .project {
            if context.position == .key { return atRoot ? fieldSuggestions(fields) : projectionOperators }
            return atRoot ? projectionValues(fieldAt(stack, fields)) : []
        }
        if context.position == .key { return atRoot ? fieldSuggestions(fields) + [op("$natural", "Natural (storage) order", "$natural: 1|")] : [] }
        return atRoot ? sortValues : []
    }

    static func isPipelineArray(_ stack: [Frame], _ index: Int) -> Bool {
        let frame = stack[index]
        guard frame.type == .bracket else { return false }
        return index == 0 || frame.key == "pipeline" || (index > 0 && stack[index - 1].key == "$facet")
    }

    static func reroot(_ frames: [Frame]) -> [Frame] {
        guard var first = frames.first else { return frames }
        first.key = nil
        return [first] + frames.dropFirst()
    }

    static func indented(_ text: String) -> String { text.replacingOccurrences(of: "\n", with: "\n  ") }

    static func pipelineSuggestions(_ context: Context, _ fields: [Field]) -> [Suggestion] {
        let stack = context.stack
        guard let pipelineIndex = stack.indices.reversed().first(where: { isPipelineArray(stack, $0) }) else { return [] }
        let rel = Array(stack[pipelineIndex...])
        if rel.count == 1 {
            guard context.quote.isEmpty else { return [] }
            return stages.map { Suggestion(label: $0.label, detail: $0.detail, role: $0.role, insert: "{\n  \(indented($0.insert))\n}") }
        }
        let stageName = rel[1].currentKey ?? ""
        if rel.count == 2 {
            if context.position == .key {
                guard context.quote.isEmpty else { return [] }
                guard !stageName.isEmpty else { return stages }
                // A stage holds one operator: close this one and start the next.
                return stages.map { stage in
                    var next = Suggestion(label: stage.label, detail: "New stage · " + stage.detail, role: stage.role,
                                          insert: "\n}, {\n  \(indented(stage.insert))")
                    next.replaceFrom = context.separatorStart
                    next.indentFrom = rel[1].start
                    return next
                }
            }
            if ["$count", "$out", "$limit", "$skip"].contains(stageName) { return [] }
            return expressionValues(context, fields)
        }
        let inner = reroot(Array(rel.dropFirst(2)))
        switch stageName {
        case "$match": return querySuggestions(.filter, context, inner, fields)
        case "$sort": return querySuggestions(.sort, context, inner, fields)
        case "$project", "$addFields", "$set", "$group": return computedFieldSuggestions(stageName, context, inner, fields)
        case "$unset": return context.quote.isEmpty ? [] : fieldNameStrings(fields, quote: context.quote)
        default: return stageOptionSuggestions(stageName, context, inner, fields)
        }
    }

    static func computedFieldSuggestions(_ stageName: String, _ context: Context, _ inner: [Frame], _ fields: [Field]) -> [Suggestion] {
        let atRoot = inner.count == 1
        if context.position == .key {
            if !context.quote.isEmpty { return atRoot && stageName != "$group" ? fieldSuggestions(fields) : [] }
            if atRoot { return stageName == "$group" ? [key("_id", "Group key", #"_id: "$|""#)] : fieldSuggestions(fields) }
            return stageName == "$group" && inner.count == 2 ? accumulators : expressionOperators
        }
        if !context.quote.isEmpty || context.token.hasPrefix("$") { return expressionValues(context, fields) }
        guard atRoot else { return [] }
        if stageName == "$group" {
            return inner[0].currentKey == "_id"
                ? [value("null", "Single group for all documents"), value("{ }", "Compound group key", "{ | }")]
                : accumulators.map { Suggestion(label: $0.label, detail: $0.detail, role: .value, insert: "{ \($0.insert) }") }
        }
        let starters = [value("\"$…\"", "Value of another field", "\"$|\""), value("{ $… }", "Expression operator", "{ $| }")]
        if stageName == "$project" { return projectionValues(fieldAt(inner, fields)).filter { !$0.generic } + starters }
        return starters
    }

    static func stageOptionSuggestions(_ stageName: String, _ context: Context, _ inner: [Frame], _ fields: [Field]) -> [Suggestion] {
        let atRoot = inner.count == 1
        if context.position == .key {
            if atRoot { return context.quote.isEmpty ? stageKeys[stageName] ?? [] : [] }
            return context.token.hasPrefix("$") ? expressionOperators : []
        }
        let current = valueKey(inner)
        if atRoot, let current, fieldNameKeys.contains(current) {
            return context.quote.isEmpty ? [] : fieldNameStrings(fields, quote: context.quote)
        }
        if current == "preserveNullAndEmptyArrays" || current == "spherical" { return booleanValues }
        return expressionValues(context, fields)
    }

    static func build(_ kind: Kind, _ context: Context, _ fields: [Field]) -> [Suggestion] {
        guard !context.inString else { return [] }
        return kind == .pipeline ? pipelineSuggestions(context, fields) : querySuggestions(kind, context, context.stack, fields)
    }

    /// Those that begin with the typed word first (a dotted path's last part counts), then fields that hold it.
    static func rank(_ suggestions: [Suggestion], token: String, limit: Int = 12) -> [Suggestion] {
        let needle = token.lowercased()
        guard !needle.isEmpty else { return Array(suggestions.prefix(limit)) }
        let bare = String(needle.drop { $0 == "$" })
        var prefix: [Suggestion] = []
        var partial: [Suggestion] = []
        for item in suggestions {
            let label = item.label.lowercased()
            let lastSegment = label.split(separator: ".").last.map(String.init) ?? label
            if label == needle, item.role != .field { continue }
            if label.hasPrefix(needle) || (!bare.isEmpty && lastSegment.hasPrefix(bare) && label.contains(".")) {
                prefix.append(item)
            } else if item.role == .field, bare.count >= 2, label.contains(bare) {
                partial.append(item)
            }
        }
        return Array((prefix + partial).prefix(limit))
    }

    /// The suggestions for `text` with the caret at `caret` (UTF-16). `auto`: the list opened by itself, right after
    /// a completion, so catch-alls are left out.
    public static func suggestions(_ kind: Kind, text: String, caret: Int, fields: [Field], auto: Bool = false, limit: Int = 12) -> [Suggestion] {
        let context = analyze(text, caret: caret)
        let built = build(kind, context, fields)
        return rank(auto ? built.filter { !$0.generic } : built, token: context.token, limit: limit)
    }

    /// Whether the list opens by itself as the user types: a word or a quote is begun, a `{` or `,` opens a key, a
    /// value takes only a few words (`$exists`, `$type`, `$options`).
    public static func opensByItself(_ kind: Kind, text: String, caret: Int) -> Bool {
        let context = analyze(text, caret: caret)
        let before = String(decoding: Array(text.utf16.prefix(caret)), as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let justTyped = before.last.map(String.init) ?? ""
        let structure = (context.position == .key && (justTyped == "{" || justTyped == ","))
            || (kind == .pipeline && context.stack.count == 1 && (justTyped == "[" || justTyped == ","))
        let enumValue = context.position == .value && ["$exists", "$type", "$options"].contains(valueKey(context.stack) ?? "")
        return !context.token.isEmpty || !context.quote.isEmpty || structure || enumValue
    }

    /// The text after `suggestion` is put in at `caret`, where the caret goes, and whether it left a hole to fill
    /// (`field: |`, `"$|"`), after which the list opens again.
    public static func apply(_ suggestion: Suggestion, kind: Kind, to text: String, caret: Int, multiline: Bool)
        -> (text: String, caret: Int, leavesHole: Bool) {
        let context = analyze(text, caret: caret)
        let units = Array(text.utf16)
        let after = Array(units[min(caret, units.count)...])
        var insert = suggestion.insert
        var end = caret
        let quotedKey = quoteKey(suggestion.label)
        if suggestion.role == .field, context.position == .key, !context.quote.isEmpty, insert.hasPrefix(quotedKey + ":") {
            // The key keeps the quotes the user began it with.
            insert = context.quote + suggestion.label + context.quote + insert.dropFirst(quotedKey.count)
        }
        let start = suggestion.replaceFrom ?? context.replaceStart
        var restOfKey = 0
        while restOfKey < after.count, isWord(after[restOfKey]) { restOfKey += 1 }
        let restOfWord = restOfKey
        if restOfKey < after.count, after[restOfKey] == 34 || after[restOfKey] == 39 { restOfKey += 1 }
        var colon = restOfKey
        while colon < after.count, isSpace(after[colon]) { colon += 1 }
        if suggestion.replaceFrom == nil, context.position == .key, colon < after.count, after[colon] == 58 {
            // Changing a key that is there: the key alone, keeping its colon and value.
            insert = String(insert[..<(insert.firstIndex(of: ":") ?? insert.endIndex)]).replacingOccurrences(of: "|", with: "")
            end = caret + restOfKey
        } else if !context.quote.isEmpty {
            // Inside quotes: the rest of the word, and a closing quote already there.
            end = caret + restOfWord
            let quoteUnit = context.quote.utf16.first!
            if restOfWord < after.count, after[restOfWord] == quoteUnit, insert.range(of: #"["']\|?$"#, options: .regularExpression) != nil { end += 1 }
        }
        let rest = String(decoding: after, as: UTF16.self)
        if context.wrap, rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, kind != .pipeline {
            insert = "{ \(insert) }"
        }
        if multiline {
            insert = insert.replacingOccurrences(of: "\n", with: "\n" + lineIndent(units, suggestion.indentFrom ?? context.replaceStart))
        } else {
            insert = insert.replacingOccurrences(of: #"\n\s*"#, with: " ", options: .regularExpression)
        }
        let insertUnits = Array(insert.utf16)
        let caretOffset = insertUnits.firstIndex(of: 124)
        var clean = insertUnits
        if let caretOffset { clean.remove(at: caretOffset) }
        let result = String(decoding: Array(units[..<start]) + clean + Array(units[min(end, units.count)...]), as: UTF16.self)
        let newCaret = start + (caretOffset ?? clean.count)
        let cleanText = String(decoding: clean, as: UTF16.self)
        let leavesHole = caretOffset.map { $0 < clean.count || cleanText.hasSuffix(": ") } ?? false
        return (result, newCaret, leavesHole)
    }

    static func lineIndent(_ units: [UInt16], _ offset: Int) -> String {
        var lineStart = min(offset, units.count)
        while lineStart > 0, units[lineStart - 1] != 10 { lineStart -= 1 }
        var end = lineStart
        while end < units.count, units[end] == 32 || units[end] == 9 { end += 1 }
        return String(decoding: units[lineStart..<end], as: UTF16.self)
    }
}
