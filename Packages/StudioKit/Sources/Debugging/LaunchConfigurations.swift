import AgentKit
import Foundation
import Running

/// A debug configuration from `.vscode/launch.json`: what to debug and how, as the adapter takes it.
public struct DebugConfiguration: Identifiable, Hashable, Sendable {
    public let name: String
    /// VS Code's adapter type: `go`, `python`/`debugpy`, `lldb`/`lldb-dap`/`codelldb`, `dart`, `coreclr`, `node`…
    public let type: String
    /// `launch` starts the program; `attach` joins one that runs.
    public let request: String
    /// The whole configuration with variables filled in; it goes to the adapter as the request's arguments.
    public let arguments: JSONValue
    /// A task of `tasks.json` to run first, by its label.
    public let preLaunchTask: String?
    /// The repository's folder on the host.
    public let workspace: String
    /// A shell command run in `folder` before the adapter starts, such as building the program with debug
    /// information; AI Studio's own, not launch.json's. A failure stops the session with its output.
    public let prepare: String?
    /// A shell command started in `folder` after `prepare` and kept for the session, such as a test runner whose
    /// JVM waits for the debugger to join; AI Studio's own. The adapter starts once it prints `@ai-studio:ready`;
    /// its lines `@ai-studio:<key>=<value>` before that fill `${prepared:<key>}`, and its output goes to the console.
    public let background: String?
    /// Runs on this Mac whatever the project's place: an Apple app, a Swift package for the Mac alone, a Flutter
    /// app on a device here. For a project elsewhere it runs on a copy of the repository here (`onMacCopy`).
    public var onMac = false
    /// The repository's folder where the project is and the copy here the configuration was moved to: frames and
    /// breakpoints are told by the project's paths, the program knows the copy's.
    public private(set) var copied: (copy: String, folder: String)?

    public var id: String { name }

    public static func == (a: DebugConfiguration, b: DebugConfiguration) -> Bool {
        a.name == b.name && a.type == b.type && a.request == b.request && a.arguments == b.arguments && a.preLaunchTask == b.preLaunchTask
            && a.workspace == b.workspace && a.prepare == b.prepare && a.background == b.background && a.onMac == b.onMac
            && a.copied?.copy == b.copied?.copy && a.copied?.folder == b.copied?.folder
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        hasher.combine(type)
    }

    public init(name: String, type: String, request: String, arguments: JSONValue, preLaunchTask: String? = nil, workspace: String, prepare: String? = nil,
                background: String? = nil) {
        self.name = name
        self.type = type
        self.request = request
        self.arguments = arguments
        self.preLaunchTask = preLaunchTask
        self.workspace = workspace
        self.prepare = prepare
        self.background = background
    }

    /// The same configuration with other arguments, and another adapter type.
    func with(arguments: JSONValue, type: String? = nil) -> DebugConfiguration {
        var made = DebugConfiguration(name: name, type: type ?? self.type, request: request, arguments: arguments, preLaunchTask: preLaunchTask,
                                      workspace: workspace, prepare: prepare, background: background)
        made.onMac = onMac
        made.copied = copied
        return made
    }

    /// Every text in the arguments — program and tool arguments, the environment's values — and the background
    /// step's: where a run names the addresses its program calls, such as `API_BASE_URL=http://localhost:8080`.
    public var texts: [String] {
        func strings(_ value: JSONValue) -> [String] {
            switch value {
            case .string(let text): [text]
            case .array(let items): items.flatMap(strings)
            case .object(let fields): fields.keys.sorted().flatMap { strings(fields[$0]!) }
            default: []
            }
        }
        return strings(arguments) + [prepare, background].compactMap { $0 }
    }

    /// The configuration moved to `copy`, a copy on this Mac of the repository at `folder` where the project is:
    /// every path under the folder — in the arguments, the workspace, the prepare and background steps — under the
    /// copy instead. A Flutter device of this Mac's is named as Flutter here knows it.
    public func onMacCopy(_ copy: String, of folder: String) -> DebugConfiguration {
        let folder = folder.count > 1 && folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        let copy = copy.count > 1 && copy.hasSuffix("/") ? String(copy.dropLast()) : copy
        func moved(_ text: String) -> String {
            // Each path that is the folder or under it: the folder followed by the end, a slash or a quote.
            var result = ""
            var rest = Substring(text)
            while let range = rest.range(of: folder) {
                let after = rest[range.upperBound...].first
                let isPath = after == nil || after == "/" || after == "\"" || after == "'" || after == " " || after == ":"
                result += rest[..<range.lowerBound] + (isPath ? copy : folder)
                rest = rest[range.upperBound...]
            }
            return result + rest
        }
        func move(_ value: JSONValue) -> JSONValue {
            switch value {
            case .string(let text): .string(moved(text))
            case .array(let items): .array(items.map(move))
            case .object(let fields): .object(fields.mapValues(move))
            default: value
            }
        }
        var arguments = move(arguments)
        if type == "dart", case .object(var fields) = arguments, let device = fields["deviceId"]?.stringValue, let own = FlutterMacDevice.id(device) {
            fields["deviceId"] = .string(own)
            arguments = .object(fields)
        }
        var made = DebugConfiguration(name: name, type: type, request: request, arguments: arguments, preLaunchTask: preLaunchTask,
                                      workspace: moved(workspace), prepare: prepare.map(moved), background: background.map(moved))
        made.onMac = true
        made.copied = (copy, folder)
        return made
    }

    /// Where the program and adapter work: the configuration's `cwd`, or the repository.
    public var folder: String {
        // A `cwd` the prepare step fills in isn't a folder yet: the prepare step runs in the workspace.
        guard let cwd = arguments["cwd"]?.stringValue, !cwd.contains("${prepared:") else { return workspace }
        return cwd
    }
}

/// Several configurations started together, such as every backend service.
public struct DebugCompound: Identifiable, Hashable, Sendable {
    public let name: String
    public let configurations: [String]
    public let preLaunchTask: String?
    public var id: String { name }
}

public enum LaunchConfigurations {
    public static func parse(_ text: String, workspace: String) -> (configurations: [DebugConfiguration], compounds: [DebugCompound]) {
        guard let data = JSONC.plain(text).data(using: .utf8), let root = try? JSONValue(json: data) else { return ([], []) }
        let configurations: [DebugConfiguration] = (root["configurations"]?.arrayValue ?? []).compactMap { item in
            var item = expand(item, workspace: workspace)
            // macOS overrides, as VS Code applies them.
            if case .object(var fields) = item, let osx = fields["osx"]?.objectValue {
                for (key, value) in osx { fields[key] = value }
                fields["osx"] = nil
                item = .object(fields)
            }
            guard let name = item["name"]?.stringValue, let type = item["type"]?.stringValue else { return nil }
            return DebugConfiguration(
                name: name, type: type, request: item["request"]?.stringValue ?? "launch",
                arguments: item, preLaunchTask: item["preLaunchTask"]?.stringValue, workspace: workspace
            )
        }
        let compounds: [DebugCompound] = (root["compounds"]?.arrayValue ?? []).compactMap { item in
            guard let name = item["name"]?.stringValue else { return nil }
            return DebugCompound(
                name: name,
                configurations: (item["configurations"]?.arrayValue ?? []).compactMap { $0.stringValue ?? $0["name"]?.stringValue },
                preLaunchTask: item["preLaunchTask"]?.stringValue
            )
        }
        return (configurations, compounds)
    }

    /// Every string in the configuration with `${workspaceFolder}` and the like filled in.
    static func expand(_ value: JSONValue, workspace: String) -> JSONValue {
        switch value {
        case .string(let text): .string(Variables.expand(text, workspace: workspace))
        case .array(let items): .array(items.map { expand($0, workspace: workspace) })
        case .object(let fields): .object(fields.mapValues { expand($0, workspace: workspace) })
        default: value
        }
    }
}

extension DebugConfiguration {
    /// A configuration for debugging an entry point the editor found, as VS Code's language extensions make
    /// one; nil where AI Studio has no way yet.
    public static func entry(_ entry: EntryPoint, folder: String, file: String) -> DebugConfiguration? {
        let fields: [String: JSONValue]
        switch (entry.language, entry.kind) {
        case (.go, .main):
            // From the module root — the nearest go.mod's folder — as Run starts it: a service reads its config and
            // data by paths from there.
            let name = "Debug " + entry.title
            return DebugConfiguration(
                name: name, type: "go", request: "launch",
                arguments: .object(["name": .string(name), "type": .string("go"), "request": .string("launch"), "mode": .string("debug"),
                                    "program": .string(folder), "cwd": .string("${prepared:root}")]),
                workspace: folder, prepare: "mod=$(go env GOMOD); case \"$mod\" in ''|/dev/null) root=$(pwd) ;; *) root=$(dirname \"$mod\") ;; esac; echo \"@ai-studio:root=$root\""
            )
        case (.go, .test):
            fields = ["type": .string("go"), "request": .string("launch"), "mode": .string("test"), "program": .string(folder),
                      "args": .array([.string("-test.run"), .string("^\(entry.name)$"), .string("-test.v")])]
        case (.go, .benchmark):
            fields = ["type": .string("go"), "request": .string("launch"), "mode": .string("test"), "program": .string(folder),
                      "args": .array([.string("-test.run"), .string("^$"), .string("-test.bench"), .string("^\(entry.name)$")])]
        case (.python, .main):
            fields = ["type": .string("python"), "request": .string("launch"), "program": .string((folder as NSString).appendingPathComponent(file)), "cwd": .string(folder),
                      "console": .string("internalConsole"), "justMyCode": .bool(true)]
        case (.python, _):
            // One pytest test, `file.py::Class::test`, as the Testing view runs it.
            fields = ["type": .string("python"), "request": .string("launch"), "module": .string("pytest"), "cwd": .string(folder),
                      "args": .array([.string("\(file)::\(entry.name)"), .string("-q"), .string("-p"), .string("no:cacheprovider")]),
                      "console": .string("internalConsole"), "justMyCode": .bool(false)]
        case (.c, .main):
            // Built with debug information next to nothing of the project's, then run under LLDB.
            let program = Self.debugBinary(folder: folder, file: file)
            let name = "Debug " + entry.title
            return DebugConfiguration(
                name: name, type: "lldb", request: "launch",
                arguments: .object(["name": .string(name), "type": .string("lldb"), "request": .string("launch"), "program": .string(program), "cwd": .string(folder)]),
                workspace: folder, prepare: "mkdir -p \(Self.debugFolder) && " + Self.compiler(file) + " -g -O0 \(quote(file)) -o \(quote(program))"
            )
        case (.rust, _):
            return rust(entry, folder: folder, file: file)
        case (.javascript, let kind) where kind == .test || EntryPoints.isJavaScriptTest(file):
            return javaScriptTest(entry, folder: folder, file: file)
        case (.javascript, _):
            return script((folder as NSString).appendingPathComponent(file))
        case (.csharp, .main):
            // Built in Debug; MSBuild says where the program went, and netcoredbg runs that .dll under dotnet.
            let prepare = EntryPoint.fromDotnetProject(
                "dotnet build \"$proj\" -c Debug -nologo -v q || exit 1; echo \"@ai-studio:program=$(dotnet msbuild \"$proj\" -getProperty:TargetPath -p:Configuration=Debug)\""
            )
            let name = "Debug " + entry.title
            return DebugConfiguration(
                name: name, type: "coreclr", request: "launch",
                arguments: .object(["name": .string(name), "type": .string("coreclr"), "request": .string("launch"),
                                    "program": .string(Self.preparedProgram), "cwd": .string(folder), "stopAtEntry": .bool(false)]),
                workspace: folder, prepare: prepare
            )
        case (.java, .main):
            // Eclipse's language server imports the project above the file, builds it and finds its class path.
            let name = "Debug " + entry.title
            return DebugConfiguration(
                name: name, type: "java", request: "launch",
                arguments: .object(["name": .string(name), "type": .string("java"), "request": .string("launch"),
                                    "mainClass": .string(entry.name), "file": .string((folder as NSString).appendingPathComponent(file))]),
                workspace: folder
            )
        case (.java, _):
            return javaTest(entry, folder: folder, file: file)
        case (.kotlin, .main):
            // JetBrains' Kotlin server imports the project above the file, builds the main class's module and runs it.
            let name = "Debug " + entry.title
            return DebugConfiguration(
                name: name, type: "kotlin", request: "launch",
                arguments: .object(["name": .string(name), "type": .string("kotlin"), "request": .string("launch"),
                                    "mainClass": .string(entry.name), "file": .string((folder as NSString).appendingPathComponent(file))]),
                workspace: folder
            )
        case (.kotlin, _):
            return javaTest(entry, folder: folder, file: file, type: "kotlin")
        case (.swift, .main):
            // The package's product built for debugging (a lone file compiled), linked to a stable path, under LLDB.
            let program = Self.debugBinary(folder: folder, file: file)
            let build = EntryPoint.fromSwiftPackage(
                file,
                package: "swift build --product \"$target\" && ln -sf \"$(swift build --show-bin-path)/$target\" \(quote(program))",
                script: "swiftc -g -Onone \(quote(file)) -o \(quote(program))"
            )
            let name = "Debug " + entry.title
            return DebugConfiguration(
                name: name, type: "lldb", request: "launch",
                arguments: .object(["name": .string(name), "type": .string("lldb"), "request": .string("launch"), "program": .string(program), "cwd": .string(folder)]),
                workspace: folder, prepare: "mkdir -p \(Self.debugFolder) && { \(build); }"
            )
        case (.swift, _):
            return swiftTest(entry, folder: folder, file: file)
        case (.dart, _):
            // From the package root, as `flutter run` and `flutter test` want it; a test by its description.
            let root = dartPackageRoot(folder)
            let path = (folder as NSString).appendingPathComponent(file)
            let program = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
            var dart: [String: JSONValue] = ["type": .string("dart"), "request": .string("launch"), "program": .string(program), "cwd": .string(root)]
            if entry.kind == .test { dart["args"] = .array([.string("--plain-name"), .string(entry.name)]) }
            let all = dart.merging(["name": .string("Debug " + entry.title)]) { $1 }
            return DebugConfiguration(name: "Debug " + entry.title, type: "dart", request: "launch", arguments: .object(all), workspace: root)
        default:
            return nil
        }
        var all = fields
        let name = "Debug " + entry.title
        all["name"] = .string(name)
        return DebugConfiguration(name: name, type: fields["type"]?.stringValue ?? "", request: "launch", arguments: .object(all), workspace: folder)
    }
}

extension DebugConfiguration {
    /// The configuration telling more of what it does: a Flutter launch runs `flutter run --verbose`. Others stay as
    /// they are; the session's own events show for them.
    public func verbose() -> DebugConfiguration {
        guard type == "dart", request == "launch", case .object(var fields) = arguments,
              fields["deviceId"] != nil || fields["toolArgs"] != nil else { return self }
        var toolArgs = fields["toolArgs"]?.arrayValue ?? []
        guard !toolArgs.contains(.string("--verbose")), !toolArgs.contains(.string("-v")) else { return self }
        toolArgs.append(.string("--verbose"))
        fields["toolArgs"] = .array(toolArgs)
        return with(arguments: .object(fields))
    }

    /// The configuration with more arguments for `flutter run`.
    public func withToolArgs(_ more: [String]) -> DebugConfiguration {
        guard case .object(var fields) = arguments else { return self }
        fields["toolArgs"] = .array((fields["toolArgs"]?.arrayValue ?? []) + more.map { .string($0) })
        return with(arguments: .object(fields))
    }

    /// A Dart or Flutter launch on a chosen device: Flutter's adapter refuses to pick one itself when several are
    /// connected (this Mac and Chrome already are). Other configurations, and attaches, stay as they are.
    public func on(flutterDevice device: String?) -> DebugConfiguration {
        guard type == "dart", request == "launch", let device, !device.isEmpty, case .object(var fields) = arguments,
              fields["deviceId"] == nil else { return self }
        fields["deviceId"] = .string(device)
        return with(arguments: .object(fields))
    }

    /// A Dart configuration as Flutter's own adapter reads it. `deviceId` and `flutterMode` are VS Code's Dart
    /// extension's: it turns them into `flutter run`'s `-d <device>` and `--profile`/`--release` before the adapter
    /// sees them, and the adapter knows nothing else — so this does too.
    public func forFlutterAdapter() -> DebugConfiguration {
        guard type == "dart", case .object(var fields) = arguments else { return self }
        var toolArgs = fields["toolArgs"]?.arrayValue?.compactMap(\.stringValue) ?? []
        var changed = false
        if let device = fields.removeValue(forKey: "deviceId")?.stringValue {
            changed = true
            let named = toolArgs.contains { $0 == "-d" || $0 == "--device-id" || $0.hasPrefix("--device-id=") }
            if !device.isEmpty, !named { toolArgs = ["-d", device] + toolArgs }
        }
        if let mode = fields.removeValue(forKey: "flutterMode")?.stringValue {
            changed = true
            if ["profile", "release"].contains(mode), !toolArgs.contains("--\(mode)") { toolArgs.append("--\(mode)") }
        }
        guard changed else { return self }
        if !toolArgs.isEmpty { fields["toolArgs"] = .array(toolArgs.map(JSONValue.string)) }
        return with(arguments: .object(fields))
    }

    /// The configuration for Flutter's `chrome` device with `chrome` as its browser: the browser bridge's stand-in.
    func throughBridge(chrome: String) -> DebugConfiguration {
        guard case .object(var fields) = arguments else { return self }
        fields["deviceId"] = .string("chrome")
        var environment = fields["env"]?.objectValue ?? [:]
        environment["CHROME_EXECUTABLE"] = .string(chrome)
        fields["env"] = .object(environment)
        return with(arguments: .object(fields))
    }

    /// The device a Flutter app on this Mac goes to without a choice, as its Run does: the desktop where the app
    /// has a `macos` folder, Chrome for an app only for the web; nil leaves it to Flutter.
    public static func defaultFlutterDevice(packageRoot: String) -> String? {
        let manager = FileManager.default
        func has(_ folder: String) -> Bool { manager.fileExists(atPath: (packageRoot as NSString).appendingPathComponent(folder)) }
        guard manager.fileExists(atPath: (packageRoot as NSString).appendingPathComponent("pubspec.yaml")) else { return nil }
        if has("macos") { return "macos" }
        if has("web"), !has("android"), !has("ios") { return "chrome" }
        return nil
    }
}

extension DebugConfiguration {
    /// What a `prepare` step names for the launch, in place of this text in the arguments: a build's output
    /// path that only the build knows, as .NET's.
    static let preparedProgram = "${prepared:program}"

    /// The arguments with what the prepare step said filled in: each line `@ai-studio:<key>=<value>` it printed
    /// takes the place of `${prepared:<key>}`.
    func filled(fromPrepared output: String) -> DebugConfiguration {
        var values: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix("@ai-studio:") {
            let pair = line.dropFirst("@ai-studio:".count).split(separator: "=", maxSplits: 1)
            if pair.count == 2 { values[String(pair[0])] = String(pair[1]).trimmingCharacters(in: .whitespaces) }
        }
        guard !values.isEmpty else { return self }
        func fill(_ value: JSONValue) -> JSONValue {
            switch value {
            case .string(var text):
                // A whole `${prepared:key}` whose value is a JSON array, a flag or a number becomes that value, as
                // arguments or a port.
                if text.hasPrefix("${prepared:"), text.hasSuffix("}"), let found = values[String(text.dropFirst(11).dropLast())],
                   found.hasPrefix("[") || found == "true" || found == "false" || Int(found) != nil, let list = try? JSONValue(json: Data(found.utf8)) {
                    return list
                }
                for (key, found) in values { text = text.replacingOccurrences(of: "${prepared:\(key)}", with: found) }
                return .string(text)
            case .array(let items): return .array(items.map(fill))
            case .object(let fields): return .object(fields.mapValues(fill))
            default: return value
            }
        }
        return with(arguments: fill(arguments))
    }

    /// The same configuration for another adapter type, such as GDB in place of LLDB on Linux.
    func retyped(_ type: String) -> DebugConfiguration {
        var fields = arguments.objectValue ?? [:]
        fields["type"] = .string(type)
        return with(arguments: .object(fields), type: type)
    }

    /// Whether this debugs a Swift program: VS Code's Swift type, AI Studio's own build of a Swift file or package,
    /// or a program SwiftPM built.
    public var isSwift: Bool {
        type == "swift" || (prepare?.contains("swift build") ?? false) || (prepare?.contains("swiftc ") ?? false)
            || (arguments["program"]?.stringValue?.contains("/.build/") ?? false)
    }

    /// The same program run by gdbserver, which Swift's LLDB joins with `gdb-remote`: where LLDB's own server can't
    /// start programs, as in the Linux VM of a Mac with SME (M4 and later), whose ZA registers it advertises but
    /// won't give. The program's output comes through gdbserver to the console.
    func underGDBServer() -> DebugConfiguration {
        var fields = arguments.objectValue ?? [:]
        let program = fields["program"]?.stringValue ?? ""
        let args: [String] = fields["args"]?.arrayValue?.compactMap(\.stringValue)
            ?? (fields["args"]?.stringValue.map { [$0] } ?? [])
        var environment: [String] = []
        if let env = fields["env"]?.objectValue {
            environment = env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.stringValue ?? "")" }
        } else if let env = fields["env"]?.arrayValue {
            environment = env.compactMap(\.stringValue)
        }
        let command = (environment.isEmpty ? [] : ["env"] + environment.map(Self.quote))
            + ["gdbserver", "--once", "127.0.0.1:$port", Self.quote(program)] + args.map(Self.quote)
        let background = [
            "port=$(( $(od -An -N2 -tu2 /dev/urandom | tr -d ' ') % 30000 + 30000 ))",
            "echo \"@ai-studio:port=$port\"",
            command.joined(separator: " ") + " 2>&1 | while IFS= read -r line; do",
            "  case \"$line\" in",
            "    *\"Listening on port\"*) echo @ai-studio:ready ;;",
            "    \"Process \"*\" created; pid = \"*|\"Remote debugging from host\"*|\"Child exited with status\"*) ;;",
            "    *) printf '%s\\n' \"$line\" ;;",
            "  esac",
            "done",
        ].joined(separator: "\n")
        for key in ["args", "env", "disableASLR", "stopOnEntry", "launchCommands", "runInTerminal"] { fields[key] = nil }
        fields["type"] = .string("swift")
        fields["request"] = .string("attach")
        fields["attachCommands"] = .array([.string("gdb-remote 127.0.0.1:${prepared:port}")])
        return DebugConfiguration(name: name, type: "swift", request: "attach", arguments: .object(fields), preLaunchTask: preLaunchTask,
                                  workspace: workspace, prepare: prepare, background: background)
    }

    /// Where programs built for debugging go: a folder every host has.
    static let debugFolder = "/tmp/ai-studio-debug"

    /// A stable path for the file's debug build, the same each time so its breakpoints and the binary match.
    static func debugBinary(folder: String, file: String) -> String {
        var hash: UInt64 = 5381
        for byte in (folder + "/" + file).utf8 { hash = (hash &* 33) ^ UInt64(byte) }
        return debugFolder + "/" + (file as NSString).deletingPathExtension + "-" + String(hash % 0xFFFFFF, radix: 16)
    }

    /// The compiler a C-family file builds with, as Run does: C++ and Objective-C don't link under plain `cc`.
    static func compiler(_ file: String) -> String {
        switch (file as NSString).pathExtension.lowercased() {
        case "cc", "cpp", "cxx": "c++"
        case "mm": "c++ -fobjc-arc -framework Foundation"
        case "m": "cc -fobjc-arc -framework Foundation"
        default: "cc"
        }
    }

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A JUnit test, `Class#method`, run as its Run runs it — by Maven's Surefire or Gradle's test task — in a JVM that
    /// waits for the debugger on a port picked here; java-debug joins it once it listens. Surefire keeps the JVM's
    /// own word on where it listens to itself, so the port is watched for instead.
    /// Kotlin's tests run the same way, joined by Kotlin's debugger (`type`).
    static func javaTest(_ entry: EntryPoint, folder: String, file: String, type: String = "java") -> DebugConfiguration {
        let name = "Debug " + entry.title
        let gradleName = entry.name.replacingOccurrences(of: "#", with: ".")
        let runner = EntryPoint.fromJavaProject(
            maven: "mvn test -Dtest=\(quote(entry.name)) -Dsurefire.failIfNoSpecifiedTests=false -DforkCount=1 -Dmaven.surefire.debug=\"$debug\" &",
            gradle: "init=$(mktemp -d)/debug.gradle; printf '%s\\n' \"allprojects { tasks.withType(Test).configureEach { jvmArgs('$debug'); maxParallelForks = 1 } }\" > \"$init\"; "
                + "$gradle test --tests \(quote(gradleName)) --init-script \"$init\" &",
            plain: "echo 'JUnit tests debug in a Maven or Gradle project.' >&2; exit 1"
        )
        let background = [
            "port=$(( $(od -An -N2 -tu2 /dev/urandom | tr -d ' ') % 30000 + 30000 ))",
            "debug=\"-agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=localhost:$port\"",
            runner,
            "pid=$!",
            "while kill -0 $pid 2>/dev/null; do",
            "  if { ss -ltn 2>/dev/null || netstat -an 2>/dev/null; } | grep \"[.:]$port[[:space:]]\" | grep -q LISTEN; then echo \"@ai-studio:port=$port\"; echo @ai-studio:ready; break; fi",
            "  sleep 1",
            "done",
            "wait $pid",
        ].joined(separator: "\n")
        return DebugConfiguration(
            name: name, type: type, request: "attach",
            arguments: .object(["name": .string(name), "type": .string(type), "request": .string("attach"), "hostName": .string("localhost"),
                                "port": .string("${prepared:port}"), "file": .string((folder as NSString).appendingPathComponent(file))]),
            workspace: folder, background: background
        )
    }

    /// A JavaScript or TypeScript test file, or one test in it, under js-debug: the project's runner — Vitest or
    /// Jest when package.json has it, Node's own test runner otherwise — started from the package's root, its
    /// child processes debugged too. The file runs whole for its first line, else the tests whose names match.
    static func javaScriptTest(_ entry: EntryPoint, folder: String, file: String) -> DebugConfiguration {
        let path = (folder as NSString).appendingPathComponent(file)
        let pattern = entry.kind == .test ? entry.name : ""
        func json(_ items: [String]) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: items)) ?? Data("[]".utf8), as: UTF8.self)
        }
        // Vitest's tests in worker threads of its own process, which js-debug follows; its forked workers don't
        // come back to the debugger.
        let vitest = json(["run", path, "-t", pattern, "--pool=threads", "--no-file-parallelism"])
        let jest = json(["--runInBand", path, "-t", pattern])
        let node = json(pattern.isEmpty ? ["--test"] : ["--test", "--test-name-pattern=" + pattern])
        let prepare = [
            "root=$(pwd); while [ \"$root\" != / ] && [ ! -f \"$root/package.json\" ]; do root=$(dirname \"$root\"); done",
            "[ -f \"$root/package.json\" ] || root=$(pwd)",
            "echo \"@ai-studio:root=$root\"",
            "if [ -f \"$root/node_modules/vitest/vitest.mjs\" ]; then echo \"@ai-studio:program=$root/node_modules/vitest/vitest.mjs\"; echo \(quote("@ai-studio:args=" + vitest)); echo '@ai-studio:runtime=[]'; echo '@ai-studio:children=false'",
            "elif [ -f \"$root/node_modules/jest/bin/jest.js\" ]; then echo \"@ai-studio:program=$root/node_modules/jest/bin/jest.js\"; echo \(quote("@ai-studio:args=" + jest)); echo '@ai-studio:runtime=[]'; echo '@ai-studio:children=true'",
            "else echo \(quote("@ai-studio:program=" + path)); echo '@ai-studio:args=[]'; echo \(quote("@ai-studio:runtime=" + node)); echo '@ai-studio:children=true'; fi",
        ].joined(separator: "; ")
        let name = "Debug " + (entry.kind == .test ? entry.name : file)
        return DebugConfiguration(
            name: name, type: "pwa-node", request: "launch",
            arguments: .object([
                "name": .string(name), "type": .string("pwa-node"), "request": .string("launch"),
                "program": .string("${prepared:program}"), "args": .string("${prepared:args}"), "runtimeArgs": .string("${prepared:runtime}"),
                "cwd": .string("${prepared:root}"), "autoAttachChildProcesses": .string("${prepared:children}"), "console": .string("internalConsole"),
            ]),
            workspace: folder, prepare: prepare
        )
    }

    /// One Swift test under LLDB on a Mac: the package's tests built, then XCTest's runner for a `Class/test`
    /// method, or SwiftPM's helper for a Swift Testing function — the bundle's path and Xcode's frameworks come
    /// from the build.
    static func swiftTest(_ entry: EntryPoint, folder: String, file: String) -> DebugConfiguration {
        let isXCTest = entry.name.contains("/")
        let build = EntryPoint.fromSwiftPackage(file, package: [
            "swift build --build-tests || exit 1",
            "bin=$(swift build --show-bin-path)",
            "bundle=$(ls -d \"$bin\"/*.xctest 2>/dev/null | head -1)",
            "[ -n \"$bundle\" ] || { echo 'No test bundle was built.' >&2; exit 1; }",
            "echo \"@ai-studio:bundle=$bundle\"",
            "echo \"@ai-studio:binary=$bundle/Contents/MacOS/$(basename \"$bundle\" .xctest)\"",
            "echo \"@ai-studio:xctest=$(xcrun --find xctest)\"",
            "echo \"@ai-studio:helper=$(dirname \"$(xcrun --find swift)\")/../libexec/swift/pm/swiftpm-testing-helper\"",
            "echo \"@ai-studio:platform=$(xcode-select -p)/Platforms/MacOSX.platform/Developer\"",
        ].joined(separator: "; "), script: "echo 'Swift tests run in a package with Package.swift.' >&2; exit 1")
        var fields: [String: JSONValue] = ["type": .string("lldb"), "request": .string("launch"), "cwd": .string(folder)]
        if isXCTest {
            fields["program"] = .string("${prepared:xctest}")
            fields["args"] = .array([.string("-XCTest"), .string(entry.name), .string("${prepared:bundle}")])
        } else {
            fields["program"] = .string("${prepared:helper}")
            fields["args"] = .array([.string("--test-bundle-path"), .string("${prepared:binary}"), .string("--testing-library"), .string("swift-testing"),
                                     .string("--filter"), .string(entry.name)])
            fields["env"] = .object(["DYLD_FRAMEWORK_PATH": .string("${prepared:platform}/Library/Frameworks"), "DYLD_LIBRARY_PATH": .string("${prepared:platform}/usr/lib")])
        }
        let name = "Debug " + entry.title
        fields["name"] = .string(name)
        return DebugConfiguration(name: name, type: "lldb", request: "launch", arguments: .object(fields), workspace: folder, prepare: build)
    }

    /// A Rust main or test under LLDB. Cargo builds it with debug information and says, as JSON, where the
    /// binary of this very file went (the target directory may be a workspace's); it is linked to a stable
    /// path, and Rust's own LLDB formatters (`String`, `Vec`, `Option`…) are loaded from the toolchain.
    static func rust(_ entry: EntryPoint, folder: String, file: String) -> DebugConfiguration {
        let program = debugBinary(folder: folder, file: file) + (entry.kind == .main ? "" : "-test")
        let commands = program + ".lldb"
        // `src/main.rs`, `bin/tool.rs`, `tests/api.rs`: how cargo's `src_path` ends for this file.
        let tail = (folder as NSString).lastPathComponent + "/" + file
        let build = entry.kind == .main
            ? "cargo build" + EntryPoint.cargoTarget(folder: folder, file: file)
            : "cargo test --no-run" + EntryPoint.cargoTestTarget(folder: folder, file: file)
        // The build profile's `test` (after `overflow_checks`) tells the test binary from the program; the
        // target's own `test` field only says it can be tested.
        let pick = "grep -F \(quote("/" + tail + "\"")) | grep -E '\"overflow_checks\":[a-z]+,\"test\":\(entry.kind == .main ? "false" : "true")'"
        let prepare = [
            "mkdir -p \(debugFolder)",
            "out=$(\(build) --message-format=json-render-diagnostics) || exit 1",
            "exe=$(printf '%s\\n' \"$out\" | \(pick) | sed -n 's/.*\"executable\":\"\\([^\"]*\\)\".*/\\1/p' | tail -1)",
            "[ -n \"$exe\" ] || { echo 'cargo built no binary for \(file)' >&2; exit 1; }",
            "ln -sf \"$exe\" \(quote(program))",
            "root=$(rustc --print sysroot 2>/dev/null)",
            "if [ -n \"$root\" ] && [ -f \"$root/lib/rustlib/etc/lldb_lookup.py\" ]; then printf 'command script import \"%s/lib/rustlib/etc/lldb_lookup.py\"\\ncommand source -s 1 \"%s/lib/rustlib/etc/lldb_commands\"\\n' \"$root\" \"$root\" > \(quote(commands)); else : > \(quote(commands)); fi",
        ].joined(separator: "; ")
        var fields: [String: JSONValue] = [
            "type": .string("lldb"), "request": .string("launch"), "program": .string(program), "cwd": .string(folder),
            "initCommands": .array([.string("command source -s 1 \(commands)")]),
        ]
        // A test binary runs the tests whose names hold this one, one thread, output shown.
        if entry.kind != .main { fields["args"] = .array([.string(entry.name), .string("--nocapture"), .string("--test-threads=1")]) }
        let name = "Debug " + entry.title
        fields["name"] = .string(name)
        return DebugConfiguration(name: name, type: "lldb", request: "launch", arguments: .object(fields), workspace: folder, prepare: prepare)
    }
}

/// A Dart file's package root by the layout every Dart package has: the folder above its last `lib`, `bin`,
/// `test`, `integration_test`, `tool`, `benchmark` or `example` folder; the file's folder when it has none.
func dartPackageRoot(_ folder: String) -> String {
    let parts = folder.split(separator: "/", omittingEmptySubsequences: false)
    let layout: Set<Substring> = ["lib", "bin", "test", "integration_test", "tool", "benchmark", "example"]
    guard let last = parts.lastIndex(where: { layout.contains($0) }), last > 0 else { return folder }
    return parts[..<last].joined(separator: "/")
}

extension DebugConfiguration {
    /// A JavaScript or TypeScript file run under Node and js-debug, as VS Code's "Debug file" does; Node runs
    /// TypeScript itself from 22.18. Nil for other files.
    public static func script(_ path: String) -> DebugConfiguration? {
        let kinds = ["js", "mjs", "cjs", "ts", "mts", "cts"]
        guard kinds.contains((path as NSString).pathExtension.lowercased()) else { return nil }
        let folder = (path as NSString).deletingLastPathComponent
        let name = "Debug " + (path as NSString).lastPathComponent
        return DebugConfiguration(
            name: name, type: "pwa-node", request: "launch",
            arguments: .object(["name": .string(name), "type": .string("pwa-node"), "request": .string("launch"),
                                "program": .string(path), "cwd": .string(folder)]),
            workspace: folder
        )
    }
}

extension DebugConfiguration {
    /// An Xcode scheme's app, or a Swift package's executable, debugged on this Mac under LLDB: built by
    /// `xcodebuild` (the scheme found when none is given: the one named as the project, else the first), then
    /// launched on the Mac, or installed on a simulator — the one given, else the booted one — started waiting for
    /// the debugger and attached to. For a project elsewhere it runs on a copy here (`onMacCopy`).
    public static func xcodeApp(folder: String, scheme: String?, simulator: String?) -> DebugConfiguration {
        let onSimulator = simulator != nil
        let name = "Xcode: \(scheme ?? (folder as NSString).lastPathComponent)" + (onSimulator ? " (Simulator)" : " (Mac)")
        let derived = "$HOME/Library/Application Support/AI Studio/DerivedData/debug-" + Self.slug((folder as NSString).lastPathComponent)
        var steps = [
            "set -e",
            #"container=''; for f in *.xcworkspace; do [ -e "$f" ] && container="-workspace $f" && break; done"#,
            #"[ -n "$container" ] || for f in *.xcodeproj; do [ -e "$f" ] && container="-project $f" && break; done"#,
            #"[ -n "$container" ] || [ -e Package.swift ] || { echo 'No Xcode workspace, project or Package.swift here.' >&2; exit 1; }"#,
            "scheme=\(scheme.map(Self.shellQuote) ?? "''")",
            #"if [ -z "$scheme" ]; then"#,
            #"  schemes=$(xcrun xcodebuild -list $container 2>/dev/null | awk '/Schemes:/{s=1;next} s&&NF{gsub(/^ +| +$/,"");print} s&&!NF{exit}')"#,
            #"  own=$(basename "${container#* }" | sed 's/\.[a-z]*$//')"#,
            #"  scheme=$(printf '%s\n' "$schemes" | grep -x -m1 -- "$own" || printf '%s\n' "$schemes" | grep -x -m1 -- "$(basename "$PWD")" || printf '%s\n' "$schemes" | head -1)"#,
            "fi",
            #"[ -n "$scheme" ] || { echo 'No scheme to build.' >&2; exit 1; }"#,
            #"echo "Building ${scheme}…""#,
        ]
        if onSimulator {
            steps += [
                "udid=\(simulator.map(Self.shellQuote) ?? "''")",
                #"[ -n "$udid" ] && [ "$udid" != booted ] || udid=$(xcrun simctl list devices booted | grep -m1 -oE '[0-9A-F]{8}-([0-9A-F]{4}-){3}[0-9A-F]{12}')"#,
                #"[ -n "$udid" ] || { echo 'No simulator is running: start one, or give one.' >&2; exit 1; }"#,
                #"destination="platform=iOS Simulator,id=$udid""#,
            ]
        } else {
            steps.append(#"destination="platform=macOS""#)
        }
        steps += [
            #"derived=""# + derived + #"""#,
            #"xcrun xcodebuild $container -scheme "$scheme" -configuration Debug -destination "$destination" -derivedDataPath "$derived" -quiet -skipPackagePluginValidation -skipMacroValidation build"#,
            // The product, where the build put it: the scheme's app, else the only app, else its executable.
            #"dir="$derived/Build/Products/Debug"# + (onSimulator ? "-iphonesimulator" : "") + #"""#,
            #"app=''; if [ -d "$dir/${scheme}.app" ]; then app="$dir/${scheme}.app"; else for f in "$dir"/*.app; do [ -d "$f" ] && app="$f" && break; done; fi"#,
            #"if [ -n "$app" ]; then"#,
            #"  exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Info.plist" 2>/dev/null || /usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"#,
            #"  if [ -d "$app/Contents/MacOS" ]; then program="$app/Contents/MacOS/$exe"; else program="$app/$exe"; fi"#,
            #"elif [ -x "$dir/$scheme" ]; then program="$dir/$scheme""#,
            #"else echo "Built, but ${scheme} made no app or program in $dir." >&2; exit 1; fi"#,
        ]
        if onSimulator {
            steps += [
                #"[ -n "$app" ] || { echo "${scheme} made no app to install on the simulator." >&2; exit 1; }"#,
                #"bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"#,
                #"xcrun simctl install "$udid" "$app""#,
                #"pid=$(xcrun simctl launch --wait-for-debugger --terminate-running-process "$udid" "$bundle" | grep -oE '[0-9]+$')"#,
                #"echo "@ai-studio:pid=$pid""#,
            ]
        }
        steps.append(#"echo "@ai-studio:program=$program""#)
        var fields: [String: JSONValue] = ["name": .string(name), "type": .string("lldb"), "cwd": .string(folder)]
        if onSimulator {
            fields["request"] = .string("attach")
            fields["pid"] = .string("${prepared:pid}")
            fields["program"] = .string(preparedProgram)
        } else {
            fields["request"] = .string("launch")
            fields["program"] = .string(preparedProgram)
        }
        var configuration = DebugConfiguration(name: name, type: "lldb", request: onSimulator ? "attach" : "launch", arguments: .object(fields),
                                               workspace: folder, prepare: "sh -c " + Self.shellQuote(steps.joined(separator: "\n")))
        configuration.onMac = true
        return configuration
    }

    static func shellQuote(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func slug(_ name: String) -> String {
        String(name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" })
    }
}

extension DebugConfiguration {
    /// A native Android app (Java or Kotlin) debugged on a device or emulator of this Mac's: built by its Gradle
    /// wrapper with a JDK Gradle takes and the Mac's SDK, installed, started waiting for the debugger, its JDWP
    /// forwarded to a port here, and Java's debugger joined to it. `folder` holds gradlew (or its android folder
    /// does); `device` is a serial, the only running one when nil. For a project elsewhere it runs on a copy here.
    public static func androidApp(folder: String, device: String?, task: String = "assembleDebug") -> DebugConfiguration {
        let name = "Android: \((folder as NSString).lastPathComponent)"
        let steps = [
            "set -e",
            #"[ -x ./gradlew ] || [ -f ./gradlew ] || { [ -f android/gradlew ] && cd android; } || true"#,
            #"[ -f ./gradlew ] || { echo 'No Gradle wrapper (gradlew) here or in android/.' >&2; exit 1; }"#,
            #"for j in "$JAVA_HOME" "/Applications/Android Studio.app/Contents/jbr/Contents/Home" /opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home /usr/local/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home; do [ -n "$j" ] && [ -x "$j/bin/java" ] && JAVA_HOME="$j" && break; done; export JAVA_HOME"#,
            #"sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"; export ANDROID_HOME="$sdk""#,
            #"adb="$sdk/platform-tools/adb"; [ -x "$adb" ] || adb=$(command -v adb)"#,
            "device=\(device.map(Self.shellQuote) ?? "''")",
            #"[ -n "$device" ] || device=$("$adb" devices | awk 'NR>1 && $2=="device" {print $1; exit}')"#,
            #"[ -n "$device" ] || { echo 'No Android device or emulator is running: start one.' >&2; exit 1; }"#,
            "echo 'Building with Gradle…'",
            "sh ./gradlew \(Self.shellQuote(task)) --console=plain -q",
            // The newest APK the build left — Gradle doesn't write it again when nothing changed.
            #"apk=$(find . -path '*/build/outputs/apk/*' -name '*.apk' -exec ls -t {} + 2>/dev/null | head -1)"#,
            #"[ -n "$apk" ] || { echo 'Gradle made no APK.' >&2; exit 1; }"#,
            #"aapt=$(ls -d "$sdk"/build-tools/*/aapt2 2>/dev/null | tail -1)"#,
            #"package=$("$aapt" dump packagename "$apk")"#,
            #""$adb" -s "$device" install -r "$apk" >/dev/null"#,
            #"activity=$("$adb" -s "$device" shell cmd package resolve-activity --brief "$package" | tail -1 | tr -d '\r')"#,
            #""$adb" -s "$device" shell am force-stop "$package""#,
            #""$adb" -s "$device" shell am start -D -n "$activity" >/dev/null"#,
            #"pid=''; for i in $(seq 1 60); do pid=$("$adb" -s "$device" shell pidof "$package" | tr -d '\r'); [ -n "$pid" ] && break; sleep 0.5; done"#,
            #"[ -n "$pid" ] || { echo "$package didn't start." >&2; exit 1; }"#,
            #"port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])' 2>/dev/null || echo 8700)"#,
            #""$adb" -s "$device" forward "tcp:$port" "jdwp:$pid" >/dev/null"#,
            #"echo "Started $package ($pid) on $device, waiting for the debugger.""#,
            #"echo "@ai-studio:port=$port""#,
            // Where the sources are, for the frames' files: Eclipse's server doesn't import an Android project.
            #"sources=$(find "$PWD" -type d \( -path '*/src/*/java' -o -path '*/src/*/kotlin' \) -not -path '*/build/*' | awk 'BEGIN{printf "["} {if(NR>1)printf ","; printf "\"%s\"", $0} END{printf "]"}')"#,
            #"echo "@ai-studio:sources=$sources""#,
        ]
        let fields: [String: JSONValue] = ["name": .string(name), "type": .string("java"), "request": .string("attach"),
                                           "hostName": .string("127.0.0.1"), "port": .string("${prepared:port}"), "cwd": .string(folder),
                                           "sourcePaths": .string("${prepared:sources}")]
        var configuration = DebugConfiguration(name: name, type: "java", request: "attach", arguments: .object(fields), workspace: folder,
                                               prepare: "sh -c " + Self.shellQuote(steps.joined(separator: "\n")))
        configuration.onMac = true
        return configuration
    }
}
