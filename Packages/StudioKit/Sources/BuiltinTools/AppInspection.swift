import AgentKit
import Foundation

public struct AppInspection: Sendable, Encodable {
    public let executable: String
    public let binary: String
    public let signing: String
    public let libraries: String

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
        return Self(executable: path, binary: binary.output, signing: signing.output, libraries: libraries.output)
    }
}

struct InspectAppTool: Tool {
    let spec = ToolSpec(
        name: "app_inspect",
        description: "Read a local macOS app’s Mach-O architectures, signing metadata and linked libraries without launching it. Signing metadata does not verify trust.",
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

public struct AppBundleReport: Encodable, Sendable {
    public let identifier: String?
    public let version: String?
    public let build: String?
    public let minimumSystem: String?
    public let frameworks: [String]
    public let plugins: [String]
    public let services: [String]
    public let manifests: [String]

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
        return try Self(identifier: info?["CFBundleIdentifier"] as? String,
                        version: info?["CFBundleShortVersionString"] as? String,
                        build: info?["CFBundleVersion"] as? String,
                        minimumSystem: info?["LSMinimumSystemVersion"] as? String,
                        frameworks: entries("Frameworks"), plugins: entries("PlugIns"), services: entries("XPCServices"),
                        manifests: AppManifests.read(root))
    }
}

struct AppBundleTool: Tool {
    let spec = ToolSpec(name: "app_bundle",
                        description: "List bundle ID, version, minimum macOS, embedded frameworks, plug-ins, XPC services, JavaScript and .NET manifests without launching a local app.",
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
