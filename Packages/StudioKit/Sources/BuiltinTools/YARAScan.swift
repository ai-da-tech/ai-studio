import AgentKit
import Foundation

/// YARA rule matches through the user's own `yara` 4.x or YARA-X `yr`, chosen by path in Settings → Agents at Work.
/// AI Studio installs nothing and looks for nothing on its own: without a chosen program the tool says so.
/// Only which rules matched which files is reported, never the matched bytes.
public enum YARAScan {
    public static let pathKey = "YARAExecutablePath"

    package struct Match: Codable, Equatable, Sendable {
        package let rule: String
        package let file: String
    }

    package struct Report: Codable, Sendable {
        package let engine: String
        package let matches: [Match]
        package let warnings: [String]
        package let incomplete: Bool
    }

    static let matchLimit = 5000

    package static func executable(_ defaults: UserDefaults = .standard) throws -> String {
        let path = (defaults.string(forKey: pathKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else {
            throw ToolFailure("No YARA program is chosen. Set the path to yara 4.x or YARA-X yr in Settings → Agents at Work.")
        }
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw ToolFailure("The YARA program set in Settings → Agents at Work is not an executable file: \(path)")
        }
        return path
    }

    package static func scan(rules: URL, target: URL, executable: String) async throws -> Report {
        let files = FileManager.default
        guard files.fileExists(atPath: rules.path) else { throw ToolFailure("No rules file at \(rules.path)") }
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: target.path, isDirectory: &isDirectory) else { throw ToolFailure("Nothing at \(target.path)") }
        let isX = URL(fileURLWithPath: executable).lastPathComponent == "yr"
        // Both scan only a folder's top level unless asked to recurse.
        let arguments = isX
            ? ["scan", "--disable-console-logs"] + (isDirectory.boolValue ? ["--recursive"] : []) + [rules.path, target.path]
            : ["-w"] + (isDirectory.boolValue ? ["-r"] : []) + [rules.path, target.path]
        let output = try await ProcessRunner.run(executable, arguments, timeout: .seconds(300), limit: 2_000_000)
        return parse(output.output, status: output.status, timedOut: output.timedOut, engine: isX ? "YARA-X" : "yara")
    }

    /// Lines are `rule path`; anything else (errors, warnings) is kept as a warning.
    static func parse(_ text: String, status: Int32, timedOut: Bool, engine: String) -> Report {
        var matches: [Match] = []
        var warnings: [String] = []
        var incomplete = timedOut || status != 0
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if let space = line.firstIndex(of: " "),
               line[..<space].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
               line[line.index(after: space)...].hasPrefix("/") {
                guard matches.count < matchLimit else { incomplete = true; continue }
                matches.append(Match(rule: String(line[..<space]), file: String(line[line.index(after: space)...])))
            } else if warnings.count < 100 {
                warnings.append(String(line.prefix(500)))
            }
        }
        if timedOut { warnings.append("Stopped after 5 minutes.") }
        return Report(engine: engine, matches: matches, warnings: warnings, incomplete: incomplete)
    }
}

struct YARAScanTool: Tool {
    let spec = ToolSpec(name: "app_yara", description: "Match a local file or folder against a YARA rules file with the yara 4.x or YARA-X program the user set in Settings → Agents at Work. Reports which rules matched which files, not the matched bytes; fails if no program is set.",
                        inputSchema: schema([("rules", "string", "Local .yar rules file"), ("path", "string", "Local file or folder to scan")], required: ["rules", "path"]), risk: .external)

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let report = try await YARAScan.scan(rules: resolvePath(try arguments.string("rules")), target: resolvePath(try arguments.string("path")), executable: try YARAScan.executable())
        let data = try JSONEncoder().encode(report)
        guard data.count <= 100_000 else { throw ToolFailure("Too many matches for chat; scan a narrower folder.") }
        return ToolResult(String(decoding: data, as: UTF8.self))
    }
}
