import AgentKit
import Foundation

/// How a configuration's debug adapter is reached, on the project's host.
public enum AdapterStart: Equatable, Sendable {
    /// Started for the session; it speaks over its standard input and output.
    case stdio(command: String)
    /// Started for the session; it listens on a port it prints, like `dlv dap`.
    case server(command: String)
    /// Already running and listening, as a program started under a debugger in a container.
    case connect(address: String, port: Int)
}

public enum DebugAdapters {
    /// The adapter for a configuration. `onMac` tells whether the host is this Mac, where LLDB comes with Xcode.
    public static func start(for configuration: DebugConfiguration, onMac: Bool) throws -> AdapterStart {
        let arguments = configuration.arguments
        let attaching = configuration.request == "attach"
        switch configuration.type {
        case "go":
            if attaching, arguments["mode"]?.stringValue == "remote" {
                return .connect(address: arguments["host"]?.stringValue ?? "127.0.0.1", port: try port(arguments["port"]))
            }
            return .server(command: "dlv dap --listen=127.0.0.1:0")
        case "python", "debugpy":
            if attaching {
                let connect = arguments["connect"]
                return .connect(
                    address: connect?["host"]?.stringValue ?? arguments["host"]?.stringValue ?? "127.0.0.1",
                    port: try port(connect?["port"] ?? arguments["port"])
                )
            }
            return .stdio(command: "python3 -m debugpy.adapter")
        case "lldb", "lldb-dap", "codelldb", "cppdbg", "swift":
            return .stdio(command: onMac ? "xcrun lldb-dap" : "lldb-dap")
        case "dart":
            // A Flutter app's configuration has Flutter's tool arguments or a program under lib/.
            let program = arguments["program"]?.stringValue ?? ""
            let flutter = arguments["toolArgs"] != nil || arguments["deviceId"] != nil || program.hasPrefix("lib/") || program.contains("/lib/")
            return .stdio(command: flutter ? "flutter debug_adapter" : "dart debug_adapter")
        case "coreclr":
            return .stdio(command: "netcoredbg --interpreter=vscode")
        default:
            throw DAPError(String(localized: "AI Studio can’t debug “\(configuration.type)” configurations yet."))
        }
    }

    /// The `adapterID` for `initialize`.
    static func adapterID(_ type: String) -> String {
        switch type {
        case "lldb", "codelldb", "cppdbg", "swift": "lldb-dap"
        case "debugpy": "python"
        default: type
        }
    }

    /// The arguments of `launch` or `attach`: the configuration as written, with what an adapter needs filled in
    /// where VS Code would fill it.
    static func requestArguments(_ configuration: DebugConfiguration) -> JSONValue {
        guard case .object(var fields) = configuration.arguments else { return configuration.arguments }
        switch configuration.type {
        case "go":
            // dlv's own names: `debug` builds and runs the package in the folder.
            if configuration.request == "launch" {
                if fields["mode"] == nil || fields["mode"]?.stringValue == "auto" { fields["mode"] = .string("debug") }
                if fields["program"] == nil { fields["program"] = .string(configuration.folder) }
                // dlv runs in the folder; a program inside it goes relative, so a folder reached through a
                // symbolic link (/tmp is /private/tmp) isn't taken for another one, "outside main module".
                if let program = fields["program"]?.stringValue {
                    let folder = configuration.folder.hasSuffix("/") ? String(configuration.folder.dropLast()) : configuration.folder
                    if program == folder || program == folder + "/" {
                        fields["program"] = .string(".")
                    } else if program.hasPrefix(folder + "/") {
                        fields["program"] = .string("./" + program.dropFirst(folder.count + 1))
                    }
                }
            }
        case "lldb", "codelldb", "cppdbg", "swift":
            // lldb-dap takes `env` as "NAME=value" strings.
            if let env = fields["env"]?.objectValue {
                fields["env"] = .array(env.sorted { $0.key < $1.key }.map { .string("\($0.key)=\($0.value.stringValue ?? "")") })
            }
        case "dart":
            if fields["cwd"] == nil { fields["cwd"] = .string(configuration.workspace) }
        default:
            break
        }
        return .object(fields)
    }

    /// The port a `dlv dap`-like server prints: "DAP server listening at: 127.0.0.1:54321".
    static func listeningPort(in output: String) -> Int? {
        guard let match = output.firstMatch(of: /listening at:?\s*\[?[0-9A-Za-z.:]*?\]?:(\d+)/) else { return nil }
        return Int(match.1)
    }

    private static func port(_ value: JSONValue?) throws -> Int {
        if let number = value?.numberValue { return Int(number) }
        if let text = value?.stringValue, let number = Int(text) { return number }
        throw DAPError(String(localized: "The configuration has no port to attach to."))
    }
}
