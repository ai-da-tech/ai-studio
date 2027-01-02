import AgentKit
import Foundation

/// A read-only inventory of the main executable. Symbol names are evidence of linkage, not calls.
public struct AppMachO: Sendable, Codable {
    public struct Symbol: Sendable, Codable {
        public let architecture: String
        public let entry: String
    }

    public let layout: String
    public let symbols: [Symbol]
    public let incomplete: Bool
    /// Go 1.18+ function table rows (see `GoFunctionTable`), nil when the executable has none.
    public var goFunctions: [String]? = nil

    public static func inspect(_ url: URL) async throws -> Self {
        let path = try AppInspection.executableURL(url).path
        let layout = try await ProcessRunner.run("/usr/bin/size", ["-arch", "all", "-m", path], timeout: .seconds(15))
        guard layout.status == 0, !layout.timedOut, layout.output.contains("Segment ") else {
            throw ToolFailure("Could not read Mach-O segments.")
        }
        let result = try await ProcessRunner.run("/usr/bin/nm", ["-arch", "all", "-g", "-m", path],
                                                 timeout: .seconds(15), limit: 8_000_000)
        guard result.status == 0, !result.timedOut else { throw ToolFailure("Could not read the global symbol table.") }
        // nm omits architecture headings for single-slice executables.
        var singleArchitecture = ""
        if !result.output.contains(" (for architecture ") {
            let slices = try await ProcessRunner.run("/usr/bin/lipo", ["-archs", path], timeout: .seconds(5))
            let names = slices.output.split(whereSeparator: \.isWhitespace)
            if slices.status == 0, names.count == 1 { singleArchitecture = String(names[0]) }
        }
        var report = parse(layout: layout.output, output: result.output, singleArchitecture: singleArchitecture)
        if let go = try? GoFunctionTable.machORows(URL(fileURLWithPath: path)) {
            report.goFunctions = go.rows + (go.incomplete ? ["incomplete = true"] : [])
        }
        return report
    }

    static func parse(layout: String, output: String, singleArchitecture: String = "") -> Self {
        var architecture = singleArchitecture
        var symbols: [Symbol] = []
        let marker = output.range(of: "\n… [", options: .literal)
        let incomplete = layout.contains("bytes of output left out]") || marker != nil
        // Discard the cut line and tail, which may belong to a different architecture.
        var complete = output[...]
        if let marker {
            let head = output[..<marker.lowerBound]
            complete = head[..<(head.lastIndex(of: "\n") ?? head.startIndex)]
        }
        for line in complete.split(separator: "\n") {
            if line.hasSuffix("):"), let marker = line.range(of: " (for architecture ", options: .backwards) {
                architecture = String(line[marker.upperBound...].dropLast(2))
            } else if line.contains(" external ") {
                symbols.append(Symbol(architecture: architecture, entry: line.trimmingCharacters(in: .whitespaces)))
            }
        }
        return Self(layout: layout, symbols: symbols, incomplete: incomplete)
    }

    public func matching(_ query: String) -> [Symbol] {
        guard !query.isEmpty else { return symbols }
        return symbols.filter { $0.entry.localizedCaseInsensitiveContains(query) || $0.architecture.localizedCaseInsensitiveContains(query) }
    }
}

struct AppMachOTool: Tool {
    let spec = ToolSpec(name: "app_macho",
                        description: "Read a local app’s Mach-O segment and section sizes or search global symbols by name, library or architecture. Does not launch the app.",
                        inputSchema: schema([("path", "string", "Path to a local macOS .app."),
                                             ("query", "string", "Case-insensitive symbol filter. Omit for the layout and symbol count."),
                                             ("offset", "integer", "Skip this many matches. Returns up to 100.")], required: ["path"]), risk: .read)

    func spec(for arguments: JSONValue) -> ToolSpec {
        guard let path = arguments["path"]?.stringValue, isPrivatePath(resolvePath(path)) else { return spec }
        return spec.with(risk: .external, note: "The application is in a private location.")
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        struct Page: Encodable {
            let layout: String?
            let count: Int
            let symbols: [AppMachO.Symbol]
            let incomplete: Bool
            let goFunctions: [String]?
        }
        let offset: Int
        if let value = arguments["offset"] {
            guard let n = value.numberValue.flatMap({ Int(exactly: $0) }), n >= 0 else {
                throw ToolFailure("Expected a nonnegative integer offset.")
            }
            offset = n
        } else { offset = 0 }
        let report = try await AppMachO.inspect(resolvePath(try arguments.string("path")))
        let query = arguments["query"]?.stringValue
        let matches = report.matching(query ?? "")
        let page = Page(layout: query == nil ? report.layout : nil, count: matches.count,
                        symbols: query == nil ? [] : Array(matches.dropFirst(offset).prefix(100)), incomplete: report.incomplete,
                        goFunctions: query == nil ? report.goFunctions.map { Array($0.prefix(300)) + ($0.count > 300 ? ["rowsLeftOut = \($0.count - 300)"] : []) } : nil)
        return ToolResult(String(decoding: try JSONEncoder().encode(page), as: UTF8.self))
    }
}
