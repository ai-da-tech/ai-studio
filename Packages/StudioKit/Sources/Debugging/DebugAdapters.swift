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
        // VS Code's way to use an adapter already listening, as while developing one.
        if let server = arguments["debugServer"], server != .null {
            return .connect(address: "127.0.0.1", port: try port(server))
        }
        if isJavaScript(configuration.type) { return .server(command: JSDebug.serverCommand) }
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
            return .stdio(command: pythonAdapter)
        case "lldb", "lldb-dap", "codelldb", "cppdbg", "swift":
            return .stdio(command: onMac ? "xcrun lldb-dap" : "lldb-dap")
        case "dart":
            return .stdio(command: dartAdapter(arguments))
        case "coreclr":
            return .stdio(command: "netcoredbg --interpreter=vscode")
        default:
            throw DAPError(String(localized: "AI Studio can’t debug “\(configuration.type)” configurations yet."))
        }
    }

    /// Dart's adapter, or Flutter's: for a configuration with Flutter's tool arguments or a device, else for a
    /// package that depends on the Flutter SDK (its pubspec.yaml, where the adapter starts). A test file —
    /// `*_test.dart`, or under `test/` or `integration_test/` — goes to the adapter's test mode, which runs it
    /// under `flutter test` or `dart test`.
    static func dartAdapter(_ arguments: JSONValue) -> String {
        let program = arguments["program"]?.stringValue ?? ""
        let test = program.hasSuffix("_test.dart") || program.hasPrefix("test/") || program.contains("/test/") || program.hasPrefix("integration_test/") || program.contains("/integration_test/")
        let mode = test ? " --test" : ""
        if arguments["toolArgs"] != nil || arguments["deviceId"] != nil {
            return "flutter debug_adapter" + mode
        }
        // One command, as hosts start an adapter with `exec <command>`.
        let script = "if grep -qE '^[[:space:]]+sdk:[[:space:]]*flutter' pubspec.yaml 2>/dev/null; then exec flutter debug_adapter\(mode); else exec dart debug_adapter\(mode); fi"
        return "sh -c '" + script.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// debugpy's adapter under the project's Python — the nearest `.venv` or `venv` above the folder, as Run
    /// picks it — so the program it starts has the project's packages. Where that Python has no debugpy, a copy
    /// is installed once into `~/.cache/ai-studio/debugpy` for it.
    static let pythonAdapter: String = {
        let script = [
            "py=python3; d=$(pwd)",
            "while [ \"$d\" != / ]; do for v in .venv venv; do if [ -x \"$d/$v/bin/python\" ]; then py=\"$d/$v/bin/python\"; break 2; fi; done; d=$(dirname \"$d\"); done",
            "if ! \"$py\" -c 'import debugpy' 2>/dev/null; then cache=\"${XDG_CACHE_HOME:-$HOME/.cache}/ai-studio/debugpy\"; if [ ! -d \"$cache/debugpy\" ]; then \"$py\" -m pip install --quiet --disable-pip-version-check --target \"$cache\" debugpy >&2 || exit 1; fi; export PYTHONPATH=\"$cache${PYTHONPATH:+:$PYTHONPATH}\"; fi",
            "exec \"$py\" -m debugpy.adapter",
        ].joined(separator: "; ")
        return "sh -c '" + script.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }()

    /// Node, Chrome and Edge configurations, old names and new; js-debug runs them all.
    static func isJavaScript(_ type: String) -> Bool {
        JSDebug.types[type] != nil
    }

    /// The `adapterID` for `initialize`.
    static func adapterID(_ type: String) -> String {
        if let modern = JSDebug.types[type] { return modern }
        return switch type {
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
        case let type where isJavaScript(type):
            // js-debug knows only its own names (`pwa-node`…), which VS Code's extension maps the old ones to.
            fields["type"] = .string(JSDebug.types[type] ?? type)
            if fields["cwd"] == nil, type.hasSuffix("node") { fields["cwd"] = .string(configuration.workspace) }
            fields["debugServer"] = nil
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
        if let number = value?.intValue, (1...65535).contains(number) { return number }
        if let text = value?.stringValue, let number = Int(text) { return number }
        throw DAPError(String(localized: "The configuration has no port to attach to."))
    }
}

/// Microsoft's JavaScript debugger, the one in VS Code, as a standalone DAP server: it debugs Node, and Chrome
/// and Edge pages, with source maps for TypeScript. It needs Node on the host and is fetched there the first
/// time, a pinned release into a cache folder. Each program it debugs is a child session it asks the client to
/// open with `startDebugging`.
public enum JSDebug {
    public static let version = "1.140.1"
    static let types: [String: String] = [
        "node": "pwa-node", "pwa-node": "pwa-node", "node-terminal": "node-terminal",
        "chrome": "pwa-chrome", "pwa-chrome": "pwa-chrome", "msedge": "pwa-msedge", "pwa-msedge": "pwa-msedge",
    ]

    static var download: String {
        "https://github.com/microsoft/vscode-js-debug/releases/download/v\(version)/js-debug-dap-v\(version).tar.gz"
    }

    /// Fetches the release if this host hasn't it yet, then starts the server on a free port, which it prints:
    /// "Debug server listening at 127.0.0.1:54321".
    static var serverCommand: String {
        let folder = "\"${XDG_CACHE_HOME:-$HOME/.cache}/ai-studio/js-debug-\(version)\""
        let server = "\(folder)/js-debug/src/dapDebugServer.js"
        return """
        command -v node >/dev/null || { echo "Node isn’t installed on this host; js-debug needs it." >&2; exit 1; }; \
        [ -f \(server) ] || { echo "Fetching js-debug \(version)…"; mkdir -p \(folder) && curl -fsSL \(download) | tar -xz -C \(folder) || exit 1; }; \
        exec node \(server) 0 127.0.0.1
        """
    }
}
