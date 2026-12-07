import Foundation

/// Completion for the query bar's Filter, Project and Sort, after the mongo-compass extension's queryAutocomplete.ts:
/// the collection's field paths where a key goes, query operators after `$`, value constructors where a value goes.
/// Each suggestion is the whole new text, as the field completes it, ending where the caret goes on.
public enum MongoCompletion {
    public enum Kind: Sendable { case filter, project, sort }

    public struct Field: Sendable, Equatable {
        public let path: String
        /// BSON type names seen there, such as String or ObjectId.
        public let types: [String]
    }

    public struct Suggestion: Sendable, Equatable, Identifiable {
        public let label: String
        public let detail: String
        public let text: String
        public var id: String { text }
    }

    /// Field paths of `documents` with their types, nested documents and documents in arrays included.
    static func fields(of documents: [BSON.Document]) -> [Field] {
        var order: [String] = []
        var types: [String: [String]] = [:]
        func visit(_ document: BSON.Document, _ prefix: String) {
            for (key, value) in document.fields {
                let path = prefix.isEmpty ? key : "\(prefix).\(key)"
                let type = MongoSchema.typeName(value)
                if types[path] == nil { order.append(path); types[path] = [] }
                if !types[path]!.contains(type) { types[path]!.append(type) }
                if case .document(let inner) = value { visit(inner, path) }
                for item in value.array ?? [] { if case .document(let inner) = item { visit(inner, path) } }
            }
        }
        documents.forEach { visit($0, "") }
        return order.sorted().map { Field(path: $0, types: types[$0] ?? []) }
    }

    static let rootOperators: [(String, String, String)] = [
        ("$and", "All conditions must match", "$and: [{ "), ("$or", "Any condition must match", "$or: [{ "),
        ("$nor", "No condition may match", "$nor: [{ "), ("$expr", "Aggregation expression", "$expr: { "),
        ("$text", "Full-text search", "$text: { $search: \""), ("$jsonSchema", "Match a JSON Schema", "$jsonSchema: { "),
        ("$comment", "Attach a comment", "$comment: \""),
    ]

    static let fieldOperators: [(String, String, String)] = [
        ("$eq", "Equal to", "$eq: "), ("$ne", "Not equal to", "$ne: "), ("$gt", "Greater than", "$gt: "),
        ("$gte", "Greater than or equal", "$gte: "), ("$lt", "Less than", "$lt: "), ("$lte", "Less than or equal", "$lte: "),
        ("$in", "Matches any value in array", "$in: ["), ("$nin", "Matches no value in array", "$nin: ["),
        ("$exists", "Field is present", "$exists: true"), ("$type", "Field has BSON type", "$type: \""),
        ("$regex", "Matches a regular expression", "$regex: /"), ("$options", "Regex options", "$options: \""),
        ("$not", "Negates an operator expression", "$not: { "), ("$elemMatch", "Array element matches all conditions", "$elemMatch: { "),
        ("$all", "Array contains all values", "$all: ["), ("$size", "Array has length", "$size: "),
        ("$mod", "Divisor and remainder", "$mod: ["), ("$geoWithin", "Within a geometry", "$geoWithin: { $geometry: "),
        ("$near", "Near a point", "$near: { $geometry: { type: \"Point\", coordinates: ["),
    ]

    static let projectionOperators: [(String, String, String)] = [
        ("$slice", "Limit array elements", "$slice: "), ("$elemMatch", "First matching array element", "$elemMatch: { "),
        ("$meta", "Text search metadata", "$meta: \"textScore\""),
    ]

    static let constructors: [(String, String, String)] = [
        ("ObjectId", "ObjectId(\"…\")", "ObjectId(\""), ("ISODate", "ISODate(\"…\")", "ISODate(\""),
        ("NumberLong", "Int64", "NumberLong("), ("NumberInt", "Int32", "NumberInt("), ("NumberDecimal", "Decimal128", "NumberDecimal(\""),
        ("UUID", "UUID(\"…\")", "UUID(\""), ("true", "Boolean", "true"), ("false", "Boolean", "false"), ("null", "Null or missing", "null"),
    ]

    /// The constructor a field's values are written with, first among the values.
    static let typeConstructors: [String: String] = ["ObjectId": "ObjectId", "Date": "ISODate", "Int64": "NumberLong", "Decimal128": "NumberDecimal", "UUID": "UUID"]

    /// Where the end of the text is: in a key or a value, the keys of the objects around it, and the word being typed.
    struct Place {
        var inKey = true
        /// The key each open object is the value of (nil for the outermost and for objects in arrays).
        var parents: [String?] = []
        var token = ""
        var open = false
        /// The text ends inside a string.
        var inString = false
    }

    static func place(_ text: String) -> Place {
        var place = Place()
        // Each open bracket with the key it belongs to: "{" or "[".
        var stack: [(bracket: Character, key: String?)] = []
        var lastKey: String?
        var inKey = true
        var word = ""
        var quote: Character?
        for character in text {
            if let open = quote {
                if character == open { quote = nil }
                word.append(character)
                continue
            }
            switch character {
            case "\"", "'":
                quote = character
                word = String(character)
            case "{":
                stack.append(("{", inKey ? nil : lastKey))
                inKey = true
                word = ""
            case "[":
                stack.append(("[", inKey ? nil : lastKey))
                inKey = false
                word = ""
            case "}", "]":
                if !stack.isEmpty { stack.removeLast() }
                inKey = false
                word = ""
            case ":":
                lastKey = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                inKey = false
                word = ""
            case ",":
                inKey = stack.last?.bracket != "["
                word = ""
            case " ", "\n", "\t":
                if !word.isEmpty, !inKey { word = "" }
            default:
                word.append(character)
            }
        }
        place.open = !stack.isEmpty
        place.inKey = stack.last?.bracket == "[" ? false : inKey
        // An object inside an array belongs to the array's key.
        place.parents = stack.map(\.key)
        if stack.last?.bracket == "[" { place.inKey = false }
        place.inString = quote != nil
        place.token = quote == nil ? word.trimmingCharacters(in: .whitespaces) : ""
        return place
    }

    public static func suggestions(_ text: String, kind: Kind, fields: [Field], limit: Int = 12) -> [Suggestion] {
        var place = place(text)
        guard !place.inString else { return [] }
        var base = String(text.dropLast(place.token.count))
        if !place.open {
            // Nothing open yet: the first key starts the object.
            guard text.trimmingCharacters(in: .whitespaces).isEmpty || !text.contains("}") else { return [] }
            base = "{ "
            place.token = text.trimmingCharacters(in: .whitespaces)
            place.inKey = true
            place.parents = [nil]
        }
        let token = place.token
        var candidates: [(String, String, String)] = []
        let parent = place.parents.last ?? nil
        if place.inKey {
            let fieldKeys = fields.map { field in (field.path, field.types.joined(separator: ", "), quoted(field.path) + ": ") }
            switch kind {
            case .filter:
                if let parent, !parent.hasPrefix("$") {
                    candidates = fieldOperators
                } else if parent == "$elemMatch" {
                    candidates = fieldKeys + fieldOperators
                } else {
                    candidates = token.hasPrefix("$") ? rootOperators : fieldKeys + rootOperators
                }
            case .project:
                candidates = parent == nil ? fieldKeys : projectionOperators
            case .sort:
                candidates = fieldKeys
            }
        } else {
            switch kind {
            case .filter:
                let field = fields.first { $0.path == parent }
                let preferred = (field?.types ?? []).compactMap { typeConstructors[$0] }
                candidates = constructors.sorted { preferred.contains($0.0) && !preferred.contains($1.0) }
            case .project:
                candidates = [("1", "Include", "1"), ("0", "Exclude", "0")] + (token.hasPrefix("$") ? projectionOperators.map { ($0.0, $0.1, "{ " + $0.2) } : [])
            case .sort:
                candidates = [("1", "Ascending", "1"), ("-1", "Descending", "-1")]
            }
        }
        let lowered = token.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        // The word's start, or a nested path's last part (`city` finds address.city).
        let ranked = candidates.filter { candidate in
            let label = candidate.0.lowercased()
            return lowered.isEmpty || label.hasPrefix(lowered) || label.contains("." + lowered)
        }
        .sorted { left, right in left.0.lowercased().hasPrefix(lowered) && !right.0.lowercased().hasPrefix(lowered) }
        var seen: Set<String> = []
        return ranked.compactMap { label, detail, insert in
            guard seen.insert(label).inserted, !(label == token && place.inKey == false) else { return nil }
            return Suggestion(label: label, detail: detail, text: base + insert)
        }
        .prefix(limit).map { $0 }
    }

    static func quoted(_ path: String) -> String {
        path.range(of: #"^[A-Za-z_$][\w$]*$"#, options: .regularExpression) != nil ? path : "\"\(path)\""
    }
}
