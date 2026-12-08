import AgentKit
import Environments
import Foundation
import LanguageServers

/// Java through java-debug, the debugger of VS Code's Java support, which lives in Eclipse's language server:
/// the server imports the project (Maven, Gradle, or a lone file), builds it, works out the main class, its class
/// path and Java, and starts the debugger on a port. The server stays up for the session.
enum JavaDebugging {
    struct Started {
        let server: LanguageServer
        let port: Int
        let configuration: DebugConfiguration
    }

    /// The nearest Maven or Gradle project above a folder, else the folder: where the server imports from.
    static func projectRoot(above folder: String, on host: any ProjectHost) async -> String {
        let script = "root=$(pwd); while [ \"$root\" != / ] && [ ! -f \"$root/pom.xml\" ] && [ ! -f \"$root/build.gradle\" ] && [ ! -f \"$root/build.gradle.kts\" ] && [ ! -f \"$root/settings.gradle\" ] && [ ! -f \"$root/settings.gradle.kts\" ]; do root=$(dirname \"$root\"); done; [ \"$root\" = / ] && root=$(pwd); printf %s \"$root\""
        guard let found = try? await host.run(script, in: folder, timeout: .seconds(20)), found.status == 0 else { return folder }
        let root = found.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return root.hasPrefix("/") ? root : folder
    }

    /// The file of `mainClass` (by its simple name) under a folder, else the first file with a `main`: what the
    /// server must have open to make a project of a folder without a build.
    static func mainFile(for mainClass: String?, under root: String, on host: any ProjectHost) async -> String? {
        let simple = mainClass.map { String($0.split(separator: ".").last ?? Substring($0)) } ?? ""
        let safe = simple.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" } ? simple : ""
        let script = safe.isEmpty
            ? "grep -rl --include='*.java' 'static void main' . 2>/dev/null | head -1"
            : "f=$(find . -maxdepth 6 -name '\(safe).java' -not -path '*/.*' 2>/dev/null | head -1); [ -n \"$f\" ] || f=$(grep -rl --include='*.java' 'static void main' . 2>/dev/null | head -1); printf %s \"$f\""
        guard let found = try? await host.run(script, in: root, timeout: .seconds(20)), found.status == 0 else { return nil }
        let relative = found.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !relative.isEmpty else { return nil }
        return (root as NSString).appendingPathComponent(relative.hasPrefix("./") ? String(relative.dropFirst(2)) : relative)
    }

    static func start(_ configuration: DebugConfiguration, on host: any ProjectHost) async throws -> Started {
        guard let spec = LanguageServerSpec.all.first(where: { $0.id == "java" }) else { throw DAPError("No Java language server.") }
        var fields = configuration.arguments.objectValue ?? [:]
        let root = await projectRoot(above: configuration.workspace, on: host)
        // launch.json names only the class; in a folder without Maven or Gradle the server makes a project of the
        // files it has open, so the class's file is found and opened, as VS Code has it open beside the folder.
        var file = fields["file"]?.stringValue
        if file == nil, configuration.request != "attach" {
            file = await mainFile(for: fields["mainClass"]?.stringValue, under: root, on: host)
        }
        let server = try await LanguageServer.start(spec, root: root, on: host)
        do {
            // A lone file becomes a project of its own once the server has it open.
            if let file, let data = try? await host.read(file) {
                await server.open(file, languageID: "java", text: String(decoding: data, as: UTF8.self))
            }
            try await server.waitUntilReady(timeout: .seconds(900))
            // Joining a JVM started with JDWP (`hostName`, `port`) needs only the debugger.
            if configuration.request == "attach" {
                guard let port = try await server.execute("vscode.java.startDebugSession").intValue else {
                    throw DAPError(String(localized: "Java’s debugger didn’t start."))
                }
                fields["file"] = nil
                return Started(server: server, port: port, configuration: configuration.with(arguments: .object(fields)))
            }
            var mainClass = fields["mainClass"]?.stringValue
            var projectName = fields["projectName"]?.stringValue
            if mainClass == nil || projectName == nil {
                let scope = URL(filePath: file ?? root).absoluteString
                let found = try await server.execute("vscode.java.resolveMainClass", [.string(scope)], timeout: .seconds(120)).arrayValue ?? []
                let pick = found.first { mainClass != nil && $0["mainClass"]?.stringValue == mainClass }
                    ?? found.first { file != nil && $0["filePath"]?.stringValue == file }
                    ?? found.first
                mainClass = mainClass ?? pick?["mainClass"]?.stringValue
                projectName = projectName ?? pick?["projectName"]?.stringValue
            }
            guard let mainClass else { throw DAPError(String(localized: "There is no main class to debug here.")) }
            let target: [JSONValue] = [.string(mainClass), projectName.map { .string($0) } ?? .null]
            let request = String(decoding: try JSONEncoder().encode(JSONValue.object([
                "mainClass": .string(mainClass), "projectName": projectName.map { .string($0) } ?? .null, "isFullBuild": .bool(false),
            ])), as: UTF8.self)
            // 0 failed, 1 built, 2 built with errors (the program may still run), 3 cancelled.
            let built = try await server.execute("vscode.java.buildWorkspace", [.string(request)], timeout: .seconds(900)).intValue
            if built == 0 || built == 3 { throw DAPError(String(localized: "The Java build before debugging failed; the editor shows its problems.")) }
            if fields["classPaths"] == nil || fields["modulePaths"] == nil {
                let paths = try await server.execute("vscode.java.resolveClasspath", target, timeout: .seconds(300)).arrayValue ?? []
                if fields["modulePaths"] == nil { fields["modulePaths"] = paths.first ?? .array([]) }
                if fields["classPaths"] == nil { fields["classPaths"] = paths.count > 1 ? paths[1] : .array([]) }
            }
            if fields["javaExec"] == nil, let java = try? await server.execute("vscode.java.resolveJavaExecutable", target).stringValue {
                fields["javaExec"] = .string(java)
            }
            guard let port = try await server.execute("vscode.java.startDebugSession").intValue else {
                throw DAPError(String(localized: "Java’s debugger didn’t start."))
            }
            fields["mainClass"] = .string(mainClass)
            if let projectName { fields["projectName"] = .string(projectName) }
            if fields["cwd"] == nil { fields["cwd"] = .string(root) }
            if fields["console"] == nil || fields["console"]?.stringValue != "internalConsole" { fields["console"] = .string("internalConsole") }
            fields["file"] = nil
            return Started(server: server, port: port, configuration: configuration.with(arguments: .object(fields)))
        } catch {
            let said = await server.log.trimmingCharacters(in: .whitespacesAndNewlines)
            await server.stop()
            throw said.isEmpty ? error : DAPError(error.localizedDescription + "\n" + String(said.suffix(2000)))
        }
    }
}
