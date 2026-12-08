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
    /// Java's debugger, which Eclipse's language server starts and resolves the program for.
    case java
    /// Kotlin's, which JetBrains' language server starts; it builds and runs the program itself.
    case kotlin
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
        case "swift" where !onMac:
            // Swift's own lldb-dap, beside its swift: another LLVM's — the native kit's, first on the PATH — doesn't know Swift.
            return .stdio(command: swiftLLDBDAP)
        case "lldb", "lldb-dap", "codelldb", "cppdbg", "swift":
            return .stdio(command: onMac ? "xcrun lldb-dap" : "lldb-dap")
        case "gdb":
            return .stdio(command: gdbAdapter)
        case "dart":
            return .stdio(command: dartAdapter(arguments))
        case "coreclr":
            return .stdio(command: NetCoreDbg.command)
        case "java":
            return .java
        // VS Code's Kotlin extension names its configurations `intellij_jvm` (formerly `intellij_debugger`) and
        // `intellij_gradle`.
        case "kotlin", "intellij_jvm", "intellij_debugger", "intellij_gradle":
            return .kotlin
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

    /// The configurations LLDB debugs: C-family, Rust, Swift.
    /// Swift's lldb-dap on Linux: the one in the toolchain's folder, else whichever the PATH has.
    static let swiftLLDBDAP = #"sh -c 'swift=$(command -v swift) && [ -x "$(dirname "$swift")/lldb-dap" ] && exec "$(dirname "$swift")/lldb-dap"; exec lldb-dap'"#

    static let nativeTypes: Set<String> = ["lldb", "lldb-dap", "codelldb", "cppdbg", "swift"]

    /// GDB's own DAP server (GDB 14 and later), which Linux hosts use for native programs: LLDB's server fails in
    /// a sandbox's VM. Rust's pretty printers load from its toolchain when there is one.
    static let gdbAdapter: String = {
        let script = [
            "root=$(rustc --print sysroot 2>/dev/null)",
            "if [ -n \"$root\" ] && [ -d \"$root/lib/rustlib/etc\" ]; then exec gdb -q -i dap -iex 'set debuginfod enabled off' -iex \"add-auto-load-safe-path $root/lib/rustlib/etc\" --directory=\"$root/lib/rustlib/etc\"; fi",
            "exec gdb -q -i dap -iex 'set debuginfod enabled off'",
        ].joined(separator: "; ")
        return "sh -c '" + script.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }()

    /// debugpy's own wheel (pure Python), pinned with its SHA-256, for a Python without pip — Fedora's and Debian's
    /// system Python have none until python3-pip is installed: fetched from PyPI and unpacked with zipfile, which
    /// every Python has.
    static let debugpyWheel = (
        version: "1.8.22",
        // curl first: it falls back from an IPv6 that doesn't answer at once, where urllib waits out its timeout.
        fetch: "import hashlib, io, subprocess, sys, urllib.request, zipfile; u = 'https://files.pythonhosted.org/packages/56/3d/c7dc9f35bc9e22cdb53679f844bee40fd5cff871862f60595869a433400d/debugpy-1.8.22-py2.py3-none-any.whl'\n"
            + "try: d = subprocess.run(['curl', '-fsSL', u], capture_output=True, timeout=300, check=True).stdout\n"
            + "except Exception: d = urllib.request.urlopen(u, timeout=20).read()\n"
            + "sys.exit('debugpy: the download is not the one expected') if hashlib.sha256(d).hexdigest() != 'a9e9d3550e15ca479c59333e90845029190531f0cacfedab3b815a57bd913947' else zipfile.ZipFile(io.BytesIO(d)).extractall(sys.argv[1])"
    )

    /// debugpy's adapter under the project's Python — the nearest `.venv` or `venv` above the folder, as Run
    /// picks it — so the program it starts has the project's packages. Where that Python has no debugpy, a copy
    /// is installed once into `~/.cache/ai-studio/debugpy` for it.
    static let pythonAdapter: String = {
        let script = [
            "py=python3; d=$(pwd)",
            "while [ \"$d\" != / ]; do for v in .venv venv; do if [ -x \"$d/$v/bin/python\" ]; then py=\"$d/$v/bin/python\"; break 2; fi; done; d=$(dirname \"$d\"); done",
            // A sandbox made with AI Studio's python kit has it in /usr/local/lib/ai-studio.
            "if ! \"$py\" -c 'import debugpy' 2>/dev/null; then cache=\"${XDG_CACHE_HOME:-$HOME/.cache}/ai-studio/debugpy\"; [ -d /usr/local/lib/ai-studio/debugpy/debugpy ] && cache=/usr/local/lib/ai-studio/debugpy; if [ ! -d \"$cache/debugpy\" ]; then \"$py\" -m pip install --quiet --disable-pip-version-check --target \"$cache.part.$$\" debugpy >&2 2>/dev/null || { rm -rf \"$cache.part.$$\"; echo \"Fetching debugpy \(debugpyWheel.version)…\" >&2; \"$py\" -c \"\(debugpyWheel.fetch)\" \"$cache.part.$$\" >&2 || { rm -rf \"$cache.part.$$\"; exit 1; }; }; if [ -d \"$cache/debugpy\" ]; then rm -rf \"$cache.part.$$\"; else rm -rf \"$cache\"; mv \"$cache.part.$$\" \"$cache\" || exit 1; fi; fi; export PYTHONPATH=\"$cache${PYTHONPATH:+:$PYTHONPATH}\"; fi",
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
        case "gdb": "gdb"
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
            // Turning ASLR off for the program fails in containers ("Sending vRun packet failed"); it only makes
            // addresses repeat between runs, so it stays on unless the configuration says otherwise.
            if configuration.request == "launch", fields["disableASLR"] == nil { fields["disableASLR"] = .bool(false) }
            // lldb-dap takes `env` as "NAME=value" strings.
            if let env = fields["env"]?.objectValue {
                fields["env"] = .array(env.sorted { $0.key < $1.key }.map { .string("\($0.key)=\($0.value.stringValue ?? "")") })
            }
        case "gdb":
            // GDB's names: no LLDB commands or ASLR switch; `env` stays an object.
            for key in ["initCommands", "preRunCommands", "disableASLR", "type"] { fields[key] = nil }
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

/// Samsung's open-source .NET debugger, which speaks DAP (`--interpreter=vscode`); Microsoft's vsdbg may only
/// be used inside Microsoft's own products. The one on the host's PATH, else a pinned release fetched once into
/// a cache folder and checked against its SHA-256.
public enum NetCoreDbg {
    public static let version = "3.2.0-1092"
    /// The release's archive for each host, and its SHA-256 as taken when the version was pinned.
    static let archives: [(platform: String, file: String, sha256: String)] = [
        ("Darwin arm64", "netcoredbg-osx-arm64.zip", "f4fa33b3ff874910cc184b4bb3b9c56d0abdf5c6521cee0b144d7c6e4a6e59ea"),
        ("Linux x86_64", "netcoredbg-linux-amd64.tar.gz", "080eb3b2d2152465f599d3b33d1ee6e747794e11cc0a3773ec689f5e5f2c5afa"),
        ("Linux aarch64", "netcoredbg-linux-arm64.tar.gz", "065ff49badec8a695dbea2de6ab6a330c774a191e426a217ab8cc05250627ccb"),
    ]

    static var command: String {
        let folder = "\"${XDG_CACHE_HOME:-$HOME/.cache}/ai-studio/netcoredbg-\(version)\""
        let cases = archives.map { archive in
            "'\(archive.platform)') file=\(archive.file); sum=\(archive.sha256);;"
        }.joined(separator: " ")
        let script = [
            // A program built for a .NET that isn't installed (net9.0 beside .NET 10 only) runs on the next major
            // one instead of failing to start; with its own version present nothing changes.
            "export DOTNET_ROLL_FORWARD=\"${DOTNET_ROLL_FORWARD:-Major}\"",
            "if command -v netcoredbg >/dev/null; then exec netcoredbg --interpreter=vscode; fi",
            "dir=\(folder)",
            "if [ ! -x \"$dir/netcoredbg/netcoredbg\" ]; then",
            "case \"$(uname -s) $(uname -m)\" in \(cases) *) echo \"There is no netcoredbg for $(uname -s) $(uname -m); install one on the PATH.\" >&2; exit 1;; esac",
            // Into a folder of this process's own, moved into place whole, so two starts at once don't meet.
            "echo \"Fetching netcoredbg \(version)…\" >&2; part=\"$dir.part.$$\"; mkdir -p \"$part\" && tmp=\"$part/$file\"",
            "curl -fsSL \"https://github.com/Samsung/netcoredbg/releases/download/\(version)/$file\" -o \"$tmp\" || { rm -rf \"$part\"; exit 1; }",
            "got=$( (shasum -a 256 \"$tmp\" 2>/dev/null || sha256sum \"$tmp\") | cut -d' ' -f1)",
            "if [ \"$got\" != \"$sum\" ]; then rm -rf \"$part\"; echo 'The netcoredbg download doesn’t match its checksum.' >&2; exit 1; fi",
            "case \"$file\" in *.zip) unzip -qo \"$tmp\" -d \"$part\" -x '__MACOSX/*';; *) tar -xzf \"$tmp\" -C \"$part\";; esac || { rm -rf \"$part\"; exit 1; }",
            "rm -f \"$tmp\"; chmod +x \"$part/netcoredbg/netcoredbg\"",
            "if [ -x \"$dir/netcoredbg/netcoredbg\" ]; then rm -rf \"$part\"; else rm -rf \"$dir\"; mv \"$part\" \"$dir\" || exit 1; fi",
            "fi",
            "exec \"$dir/netcoredbg/netcoredbg\" --interpreter=vscode",
        ].joined(separator: "\n")
        return "sh -c '" + script.replacingOccurrences(of: "'", with: "'\\''") + "'"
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
        // A sandbox made with AI Studio's node kit has it in /usr/local/lib/ai-studio.
        let kit = "/usr/local/lib/ai-studio/js-debug-\(version)/js-debug/src/dapDebugServer.js"
        return """
        command -v node >/dev/null || { echo "Node isn’t installed on this host; js-debug needs it." >&2; exit 1; }; \
        [ -f \(kit) ] && exec node \(kit) 0 127.0.0.1; \
        [ -f \(server) ] || { echo "Fetching js-debug \(version)…"; part=\(folder).part.$$; mkdir -p "$part" && curl -fsSL \(download) | tar -xz -C "$part" || { rm -rf "$part"; exit 1; }; if [ -f \(server) ]; then rm -rf "$part"; else rm -rf \(folder); mv "$part" \(folder) || exit 1; fi; }; \
        exec node \(server) 0 127.0.0.1
        """
    }
}
