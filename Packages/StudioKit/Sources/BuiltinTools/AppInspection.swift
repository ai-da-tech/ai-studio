import AgentKit
import Foundation

public struct AppInspection: Sendable, Codable {
    public let executable: String
    public let binary: String
    public let signing: String
    public enum SignatureCheck: String, Codable, Sendable { case passed, failed, unavailable }
    public private(set) var signatureCheck: SignatureCheck?
    public private(set) var signatureDiagnostics: String?
    public let libraries: String
    /// Shared report fields, as in ArtifactInspection. Absent in reports saved before they existed.
    public private(set) var sourceName: String?
    public private(set) var scope: String?
    public private(set) var limitations: [String]?

    static func executableURL(_ url: URL) throws -> URL {
        let root = url.resolvingSymlinksInPath().standardizedFileURL
        guard root.isFileURL, root.pathExtension.lowercased() == "app",
              let executable = Bundle(url: root)?.executableURL?.resolvingSymlinksInPath(),
              executable.path.hasPrefix(root.path + "/Contents/MacOS/"),
              try executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ToolFailure("Expected a macOS application with an executable inside Contents/MacOS.")
        }
        return executable
    }

    public static func inspect(_ url: URL) async throws -> Self {
        let root = url.resolvingSymlinksInPath().standardizedFileURL
        let path = try executableURL(root).path
        let binary = try await ProcessRunner.run("/usr/bin/file", ["-b", path], timeout: .seconds(10))
        guard binary.status == 0, binary.output.contains("Mach-O") else {
            throw ToolFailure("The application has no readable Mach-O executable.")
        }
        // Display signing metadata only. This does not establish trust.
        let signing = try await ProcessRunner.run("/usr/bin/codesign", ["-dv", root.path], timeout: .seconds(10))
        let libraries = try await ProcessRunner.run("/usr/bin/otool", ["-arch", "all", "-L", path], timeout: .seconds(15))
        var report = Self(executable: path, binary: binary.output, signing: signing.output, libraries: libraries.output)
        try Task.checkCancellation()
        report.signatureCheck = .unavailable
        if let check = try? await ProcessRunner.run("/usr/bin/codesign",
            ["--verify", "--deep", "--strict", "--all-architectures", root.path],
            timeout: .seconds(20), limit: 64 * 1024), !check.timedOut {
            report.signatureCheck = check.status == 0 ? .passed : .failed
            if !check.output.isEmpty { report.signatureDiagnostics = check.output }
        }
        try Task.checkCancellation()
        report.sourceName = root.lastPathComponent
        report.scope = "staticMetadata"
        report.limitations = report.signatureCheck == .passed ? [] : ["signatureAndTrustUnverified"]
        return report
    }
}

struct InspectAppTool: Tool {
    let spec = ToolSpec(
        name: "app_inspect",
        description: "Read a local macOS app’s Mach-O architectures, signing metadata and linked libraries without launching it. Check code signatures recursively without establishing publisher trust.",
        inputSchema: schema([("path", "string", "Path to a macOS .app bundle.")], required: ["path"]),
        risk: .read
    )

    func spec(for arguments: JSONValue) -> ToolSpec {
        guard let path = arguments["path"]?.stringValue, isPrivatePath(resolvePath(path)) else { return spec }
        return spec.with(risk: .external, note: "The application is in a private location.")
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let report = try await AppInspection.inspect(resolvePath(try arguments.string("path")))
        return ToolResult(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
    }
}

public struct AppBundleReport: Codable, Sendable {
    public let identifier: String?
    public let version: String?
    public let build: String?
    public let minimumSystem: String?
    public let frameworks: [String]
    public let plugins: [String]
    public let services: [String]
    public let manifests: [String]
    public private(set) var declarations: [String]?
    public private(set) var declarationsIncomplete: Bool?

    public private(set) var helperDeclarations: [String]?
    /// Shared report fields, as in ArtifactInspection. Absent in reports saved before they existed.
    public private(set) var sourceName: String?
    public private(set) var scope: String?
    public private(set) var limitations: [String]?

    static func declarationRows(_ info: [String: Any], embedded: Bool = false) -> (rows: [String], incomplete: Bool) {
        var keys: Set<String> = [
            "CFBundleURLTypes", "CFBundleDocumentTypes", "UTExportedTypeDeclarations", "UTImportedTypeDeclarations",
            "LSApplicationCategoryType", "LSUIElement", "LSBackgroundOnly", "LSMinimumSystemVersionByArchitecture",
            "NSAppTransportSecurity", "NSBonjourServices", "NSServices", "SMPrivilegedExecutables"
        ]
        if embedded {
            keys.formUnion(["CFBundleIdentifier", "CFBundleExecutable", "CFBundleVersion", "CFBundleShortVersionString",
                            "CFBundlePackageType", "LSMinimumSystemVersion"])
        }
        var rows = [String]()
        var remaining = 1_048_576
        var incomplete = false
        for key in info.keys.sorted() where keys.contains(key) || (key.hasPrefix("NS") && key.hasSuffix("UsageDescription")) {
            guard rows.count < 128 else { return (rows, true) }
            guard let value = info[key],
                  JSONSerialization.isValidJSONObject([key: value]),
                  let data = try? JSONSerialization.data(withJSONObject: [key: value], options: [.sortedKeys, .withoutEscapingSlashes]),
                  data.count <= remaining else { incomplete = true; continue }
            remaining -= data.count
            rows.append(String(decoding: data, as: UTF8.self))
        }
        return (rows, incomplete)
    }
    public private(set) var privacy: [String]?
    public private(set) var privacyIncomplete: Bool?

    public static func inspect(_ url: URL) throws -> Self {
        let root = url.resolvingSymlinksInPath().standardizedFileURL
        _ = try AppInspection.executableURL(root)
        let info = Bundle(url: root)?.infoDictionary
        func entries(_ folder: String) throws -> [String] {
            let directory = root.appending(path: "Contents/" + folder)
            guard directory.resolvingSymlinksInPath().path == directory.path,
                  FileManager.default.fileExists(atPath: directory.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter { !$0.hasPrefix(".") }.sorted()
        }
        var report = try Self(identifier: info?["CFBundleIdentifier"] as? String,
                        version: info?["CFBundleShortVersionString"] as? String,
                        build: info?["CFBundleVersion"] as? String,
                        minimumSystem: info?["LSMinimumSystemVersion"] as? String,
                        frameworks: entries("Frameworks"), plugins: entries("PlugIns"), services: entries("XPCServices"),
                        manifests: AppManifests.read(root))
        let declarations = declarationRows(info ?? [:])
        report.declarations = declarations.rows.isEmpty ? nil : declarations.rows
        report.declarationsIncomplete = info == nil || declarations.incomplete ? true : nil
        let scan = BundlePrivacy.local(root)
        var helpers = [String]()
        var remaining = 1_048_576
        if scan.helpersIncomplete { report.declarationsIncomplete = true }
        for path in scan.helperPaths.sorted() {
            let file = root.appending(path: path)
            guard file.resolvingSymlinksInPath().path == file.path,
                  let handle = try? FileHandle(forReadingFrom: file) else {
                report.declarationsIncomplete = true
                continue
            }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 1_048_577), data.count <= 1_048_576,
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                report.declarationsIncomplete = true
                continue
            }
            let fields = declarationRows(plist, embedded: true)
            if fields.incomplete { report.declarationsIncomplete = true }
            let row = ([path] + fields.rows).joined(separator: "\n")
            guard row.utf8.count <= remaining else { report.declarationsIncomplete = true; break }
            remaining -= row.utf8.count
            helpers.append(row)
        }
        report.helperDeclarations = helpers.isEmpty ? nil : helpers
        report.privacy = scan.rows.isEmpty ? nil : scan.rows
        report.privacyIncomplete = scan.incomplete ? true : nil
        report.sourceName = url.lastPathComponent
        report.scope = "staticMetadata"
        report.limitations = report.declarationsIncomplete == true || scan.incomplete ? ["partialReport"] : []
        return report
    }
}

struct AppBundleTool: Tool {
    let spec = ToolSpec(name: "app_bundle",
                        description: "List bundle ID, version, minimum macOS, selected Info.plist declarations, embedded frameworks, plug-ins, XPC services, JavaScript and .NET manifests without launching a local app.",
                        inputSchema: InspectAppTool().spec.inputSchema, risk: .read)

    func spec(for arguments: JSONValue) -> ToolSpec {
        guard let path = arguments["path"]?.stringValue, isPrivatePath(resolvePath(path)) else { return spec }
        return spec.with(risk: .external, note: "The application is in a private location.")
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let report = try AppBundleReport.inspect(resolvePath(try arguments.string("path")))
        return ToolResult(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
    }
}
