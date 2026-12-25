import Foundation

extension ToolLoading {
    /// Clients that list tools once must keep every callable name and the original argument constraints.
    /// Defer only long field documentation. Calls still go to the original tool and its permission check.
    public static let documentationName = "studio_tool_help"

    public static func staticBridge(_ tools: [any Tool]) -> [ToolSpec] {
        let specs = tools.map(\.spec)
        guard !specs.contains(where: { $0.name == documentationName }),
              size(tools.filter(\.deferrable).map(\.spec)) > threshold else { return specs }
        var compact = specs
        for index in tools.indices where tools[index].deferrable {
            let spec = specs[index]
            let schema = shortSchema(spec.inputSchema)
            guard schema != spec.inputSchema else { continue }
            compact[index] = ToolSpec(name: spec.name, description: spec.description,
                                      inputSchema: schema, risk: spec.risk, alwaysAsks: spec.alwaysAsks, grantable: spec.grantable)
        }
        let help = ToolSpec(name: documentationName,
                            description: "Get full argument documentation for a listed project tool by name.",
                            inputSchema: .object(["type": .string("object"),
                                                  "properties": .object(["name": .object(["type": .string("string")])]),
                                                  "required": .array([.string("name")])]), risk: .read)
        return size(compact) + size([help]) < size(specs) ? compact + [help] : specs
    }

    private static func shortSchema(_ schema: JSONValue) -> JSONValue {
        guard case .object(var fields) = schema else { return schema }
        for (key, value) in fields {
            switch key {
            case "description":
                if let text = value.stringValue, text.utf8.count > 360 {
                    fields[key] = .string(String(text.prefix(160)) + "… (studio_tool_help)")
                }
            case "properties", "patternProperties", "$defs", "definitions", "dependentSchemas":
                if let map = value.objectValue { fields[key] = .object(map.mapValues(shortSchema)) }
            case "allOf", "oneOf", "anyOf", "prefixItems":
                if let list = value.arrayValue { fields[key] = .array(list.map(shortSchema)) }
            case "items", "additionalProperties", "contains", "not", "if", "then", "else":
                fields[key] = shortSchema(value)
            default: break
            }
        }
        return .object(fields)
    }

    public static func documentation(_ arguments: JSONValue, among tools: [any Tool]) -> ToolResult {
        guard let name = arguments["name"]?.stringValue,
              let tool = tools.first(where: { $0.deferrable && $0.spec.name == name }) else {
            return ToolResult("No such project tool.", isError: true)
        }
        return ToolResult(String(decoding: tool.spec.inputSchema.json(), as: UTF8.self))
    }
}
