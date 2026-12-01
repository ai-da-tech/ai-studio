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

    public var id: String { name }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        hasher.combine(type)
    }

    public init(name: String, type: String, request: String, arguments: JSONValue, preLaunchTask: String? = nil, workspace: String) {
        self.name = name
        self.type = type
        self.request = request
        self.arguments = arguments
        self.preLaunchTask = preLaunchTask
        self.workspace = workspace
    }

    /// Where the program and adapter work: the configuration's `cwd`, or the repository.
    public var folder: String {
        arguments["cwd"]?.stringValue ?? workspace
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
            fields = ["type": .string("go"), "request": .string("launch"), "mode": .string("debug"), "program": .string(folder)]
        case (.go, .test):
            fields = ["type": .string("go"), "request": .string("launch"), "mode": .string("test"), "program": .string(folder),
                      "args": .array([.string("-test.run"), .string("^\(entry.name)$"), .string("-test.v")])]
        case (.go, .benchmark):
            fields = ["type": .string("go"), "request": .string("launch"), "mode": .string("test"), "program": .string(folder),
                      "args": .array([.string("-test.run"), .string("^$"), .string("-test.bench"), .string("^\(entry.name)$")])]
        case (.python, _):
            fields = ["type": .string("python"), "request": .string("launch"), "program": .string((folder as NSString).appendingPathComponent(file)), "cwd": .string(folder)]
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
    /// A Dart or Flutter launch on a chosen device: Flutter's adapter refuses to pick one itself when several are
    /// connected (this Mac and Chrome already are). Other configurations, and attaches, stay as they are.
    public func on(flutterDevice device: String?) -> DebugConfiguration {
        guard type == "dart", request == "launch", let device, !device.isEmpty, case .object(var fields) = arguments,
              fields["deviceId"] == nil else { return self }
        fields["deviceId"] = .string(device)
        return DebugConfiguration(name: name, type: type, request: request, arguments: .object(fields), preLaunchTask: preLaunchTask, workspace: workspace)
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
