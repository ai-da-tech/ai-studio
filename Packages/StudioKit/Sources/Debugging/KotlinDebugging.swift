import AgentKit
import Environments
import Foundation
import LanguageServers

/// Kotlin through the debugger of JetBrains' Kotlin language server: the server imports the project above the file
/// (Gradle or Maven) and starts its debug adapter on a port; a launch names the main class, and the server builds
/// its module and runs it. An attach joins a JVM listening with JDWP. The server stays up for the session.
enum KotlinDebugging {
    static func start(_ configuration: DebugConfiguration, on host: any ProjectHost) async throws -> JavaDebugging.Started {
        guard let spec = LanguageServerSpec.all.first(where: { $0.id == "kotlin" }) else { throw DAPError("No Kotlin language server.") }
        var fields = configuration.arguments.objectValue ?? [:]
        let root = await JavaDebugging.projectRoot(above: configuration.workspace, on: host)
        let server = try await LanguageServer.start(spec, root: root, on: host)
        do {
            if let file = fields["file"]?.stringValue, let data = try? await host.read(file) {
                await server.open(file, languageID: "kotlin", text: String(decoding: data, as: UTF8.self))
            }
            // The launch finds the main class's module, which needs the project imported.
            try await server.waitUntilFinished("Importing", timeout: .seconds(900))
            let folder = URL(filePath: root, directoryHint: .isDirectory).absoluteString
            guard let port = try await server.execute("start_debug_server", [.string(folder)], timeout: .seconds(900)).intValue else {
                throw DAPError(String(localized: "Kotlin’s debugger didn’t start."))
            }
            if configuration.request == "attach" {
                fields["file"] = nil
            } else {
                if fields["cwd"] == nil { fields["cwd"] = .string(root) }
                // The server runs the program and streams its output; the debug console shows it.
                fields["console"] = .string("internalConsole")
            }
            // The adapter knows its configurations by VS Code's names: AI Studio's own `kotlin` is its plain JVM one.
            let type = configuration.type == "kotlin" ? "intellij_jvm" : configuration.type
            fields["type"] = .string(type)
            return JavaDebugging.Started(server: server, port: port, configuration: configuration.with(arguments: .object(fields), type: type))
        } catch {
            let said = await server.log.trimmingCharacters(in: .whitespacesAndNewlines)
            await server.stop()
            throw said.isEmpty ? error : DAPError(error.localizedDescription + "\n" + String(said.suffix(2000)))
        }
    }
}
