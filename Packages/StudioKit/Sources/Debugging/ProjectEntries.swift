import AgentKit
import Environments
import Foundation
import Running

/// Debug configurations a project has without a launch.json, as VS Code's language extensions offer them: the app of
/// each Flutter, Dart, Go, Rust, Python, .NET and Swift project the run configurations found, from the file that
/// holds its `main` — `lib/main.dart`, `bin/*.dart`, `main.go` and `cmd/*/main.go`, `src/main.rs` and `src/bin/*.rs`,
/// `main.py`, `Program.cs`, `Sources/*/main.swift`.
public enum ProjectEntries {
    /// The kinds of project whose entry points are looked for.
    static let sources: Set<RunConfiguration.Source> = [.flutter, .dart, .go, .cargo, .python, .dotnet, .swift]

    /// Each project's folders once, with the kind it is.
    static func projects(in runs: [RunConfiguration]) -> [(source: RunConfiguration.Source, folder: String, place: String)] {
        var seen = Set<String>()
        return runs.compactMap { run in
            guard sources.contains(run.source), let folder = run.steps.last?.folder, seen.insert("\(run.source.rawValue)|\(folder)").inserted else { return nil }
            return (run.source, folder, run.place)
        }
    }

    /// The files that may hold a project's `main`, relative to its folder; `list` gives a subfolder's entries as a
    /// host lists them, folders ending in `/`.
    static func candidates(_ source: RunConfiguration.Source, list listing: (String) async -> [String]) async -> [String] {
        func files(_ folder: String) async -> [String] { await listing(folder).filter { !$0.hasSuffix("/") } }
        func folders(_ folder: String) async -> [String] { await listing(folder).filter { $0.hasSuffix("/") }.map { String($0.dropLast()) } }
        switch source {
        case .flutter:
            return ["lib/main.dart"]
        case .dart:
            return await files("bin").filter { $0.hasSuffix(".dart") }.sorted().map { "bin/\($0)" }
        case .go:
            return ["main.go"] + (await folders("cmd")).sorted().map { "cmd/\($0)/main.go" }
        case .cargo:
            return ["src/main.rs"] + (await files("src/bin")).filter { $0.hasSuffix(".rs") }.sorted().map { "src/bin/\($0)" }
        case .python:
            return ["main.py", "app.py", "__main__.py"]
        case .dotnet:
            return ["Program.cs"]
        case .swift:
            return (await folders("Sources")).sorted().map { "Sources/\($0)/main.swift" }
        default:
            return []
        }
    }

    /// The configurations for the projects among `runs`, named by language and file (`Flutter: app/lib/main.dart`).
    /// A Flutter app's device is chosen when it starts.
    public static func configurations(for runs: [RunConfiguration], on host: any ProjectHost) async -> [DebugConfiguration] {
        var configurations: [DebugConfiguration] = []
        for project in projects(in: runs) {
            let files = await candidates(project.source) { subfolder in
                (try? await host.list((project.folder as NSString).appendingPathComponent(subfolder))) ?? []
            }
            for relative in files {
                let path = (project.folder as NSString).appendingPathComponent(relative)
                guard let data = try? await host.read(path) else { continue }
                let fileName = (relative as NSString).lastPathComponent
                guard let entry = EntryPoints.find(fileName: fileName, text: String(decoding: data, as: UTF8.self)).first(where: { $0.kind == .main }),
                      let configuration = DebugConfiguration.entry(entry, folder: (path as NSString).deletingLastPathComponent, file: fileName) else { continue }
                let shown = project.place.isEmpty ? relative : (project.place as NSString).appendingPathComponent(relative)
                configurations.append(configuration.named("\(project.source.title): \(shown)"))
            }
        }
        return configurations
    }
}

extension DebugConfiguration {
    /// The same configuration under another name, the adapter's arguments included.
    func named(_ name: String) -> DebugConfiguration {
        var arguments = arguments
        if case .object(var fields) = arguments {
            fields["name"] = .string(name)
            arguments = .object(fields)
        }
        return DebugConfiguration(name: name, type: type, request: request, arguments: arguments, preLaunchTask: preLaunchTask,
                                  workspace: workspace, prepare: prepare, background: background)
    }
}
