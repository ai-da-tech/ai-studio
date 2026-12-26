import Environments
import Foundation

/// Finds what a project can run by reading its files on the host: `.vscode/tasks.json`, Makefiles, package
/// scripts, and the usual commands of the languages whose project files it has.
public enum RunDiscovery {
    /// File names that say what can run where they are.
    static let markers = ["Makefile", "makefile", "GNUmakefile", "package.json", "go.mod", "Cargo.toml", "pubspec.yaml", "Package.swift", "pyproject.toml", "requirements.txt", "*.csproj", "*.sh"] + ComposeFile.names
    /// Folders not searched: dependencies and build output.
    static let skipped = ["node_modules", ".git", "build", ".build", ".dart_tool", "Pods", "vendor", "target", "dist", "DerivedData", ".venv", "venv", "__pycache__"]

    /// Every configuration in the repositories' folders, the main repository's first; at most four folders deep.
    public static func discover(on host: any ProjectHost, folders: [String]) async -> [RunConfiguration] {
        var all: [RunConfiguration] = []
        for folder in folders {
            guard let found = try? await host.run(findCommand, in: folder, timeout: .seconds(60)), found.status == 0 || !found.output.isEmpty else { continue }
            let paths = found.output.split(separator: "\n").map { String($0.trimmingCharacters(in: .whitespaces)) }
                .filter { $0.hasPrefix("./") }
                .map { String($0.dropFirst(2)) }
                .sorted { ($0.split(separator: "/").count, $0) < ($1.split(separator: "/").count, $1) }
            let byFolder = Dictionary(grouping: paths) { ($0 as NSString).deletingLastPathComponent }
                .mapValues { Set($0.map { ($0 as NSString).lastPathComponent }) }
            let inputs = Set(paths.filter { path in
                let file = (path as NSString).lastPathComponent
                return path == ".vscode/tasks.json" || ["Makefile", "makefile", "GNUmakefile", "package.json", "pubspec.yaml"].contains(file)
                    || ComposeFile.names.contains(file)
            })
            let batch = await DiscoveryBatch(on: host, files: inputs.map { (folder as NSString).appendingPathComponent($0) })
            for path in paths {
                let file = (path as NSString).lastPathComponent
                let place = (path as NSString).deletingLastPathComponent
                let full = place.isEmpty ? folder : (folder as NSString).appendingPathComponent(place)
                let data = inputs.contains(path) ? await batch.read((folder as NSString).appendingPathComponent(path)) : nil
                let text = data.map { String(decoding: $0, as: UTF8.self) }
                let siblings = byFolder[place] ?? []
                all += configurations(file: file, place: place, folder: full, workspace: folder, text: text, siblings: siblings)
            }
        }
        return all
    }

    /// `find` for the marker files, pruning dependency and build folders; it prints `./path` per file.
    static var findCommand: String {
        let prune = skipped.map { "-name \(RunConfiguration.quote($0))" }.joined(separator: " -o ")
        let names = (markers + ["yarn.lock", "pnpm-lock.yaml", "bun.lockb"]).map { "-name \(RunConfiguration.quote($0))" }.joined(separator: " -o ")
        return "find . -maxdepth 4 \\( \(prune) \\) -prune -o \\( \(names) -o -path ./.vscode/tasks.json \\) -type f -print"
    }

    /// What one found file offers. `folder` is its folder on the host, `workspace` the repository's.
    static func configurations(file: String, place: String, folder: String, workspace: String, text: String?, siblings: Set<String>) -> [RunConfiguration] {
        func make(_ name: String, _ source: RunConfiguration.Source, _ command: String) -> RunConfiguration {
            RunConfiguration(name: name, source: source, place: place, steps: [.init(command: command, folder: folder)])
        }
        switch file {
        case "tasks.json" where place == ".vscode":
            return text.map { VSCodeTasks.parse($0, workspace: workspace) } ?? []
        case let name where ComposeFile.names.contains(name):
            return text.map { ComposeFile.configurations(file: name, place: place, folder: folder, text: $0) } ?? []
        case "Makefile", "makefile", "GNUmakefile":
            let program = file == "GNUmakefile" ? "make -f GNUmakefile" : "make"
            return (text.map(Makefile.targets) ?? []).map { make("make \($0)", .make, "\(program) \($0)") }
        case "package.json":
            let runner = siblings.contains("pnpm-lock.yaml") ? "pnpm" : siblings.contains("yarn.lock") ? "yarn" : siblings.contains("bun.lockb") ? "bun" : "npm"
            return (text.map(PackageScripts.names) ?? []).map { make("\(runner) run \($0)", .npm, "\(runner) run \($0)") }
        case "go.mod":
            return [make("go run .", .go, "go run ."), make("go test ./...", .go, "go test ./..."), make("go build ./...", .go, "go build ./...")]
        case "Cargo.toml":
            return [make("cargo run", .cargo, "cargo run"), make("cargo test", .cargo, "cargo test"), make("cargo build", .cargo, "cargo build")]
        case "pubspec.yaml":
            let flutter = text?.contains("sdk: flutter") ?? false
            return flutter
                ? [make("flutter run", .flutter, "flutter run"), make("flutter test", .flutter, "flutter test"), make("flutter pub get", .flutter, "flutter pub get")]
                : [make("dart run", .dart, "dart run"), make("dart test", .dart, "dart test"), make("dart pub get", .dart, "dart pub get")]
        case "Package.swift":
            return [make("swift build", .swift, "swift build"), make("swift test", .swift, "swift test")]
        case "pyproject.toml":
            return [make("pytest", .python, "python3 -m pytest")]
        case "requirements.txt":
            // A project without pyproject.toml, such as a service deployed from requirements.txt.
            return siblings.contains("pyproject.toml") ? [] : [make("pytest", .python, "python3 -m pytest")]
        // Shell scripts at the repository's top and one folder down — `scripts/`, `bin/`, `tools/` — each a run of
        // its own; deeper ones are run from their file.
        case let name where name.hasSuffix(".sh"):
            return place.split(separator: "/").count <= 1 ? [make(name, .shell, EntryPoint.shellScript(name))] : []
        case let name where name.hasSuffix(".csproj"):
            return [make("dotnet run (\(name))", .dotnet, "DOTNET_ROLL_FORWARD=${DOTNET_ROLL_FORWARD:-Major} dotnet run --project \(RunConfiguration.quote(name))"), make("dotnet test (\(name))", .dotnet, "DOTNET_ROLL_FORWARD=${DOTNET_ROLL_FORWARD:-Major} dotnet test \(RunConfiguration.quote(name))")]
        default:
            return []
        }
    }
}

/// A Makefile's own targets: those defined at the start of a line, without patterns, variables or special ones.
enum Makefile {
    static func targets(_ text: String) -> [String] {
        targetLines(text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)).map(\.name)
    }

    /// Each target with its one-based line, where it is first defined.
    static func targetLines(_ lines: [String]) -> [(name: String, line: Int)] {
        var found: [(name: String, line: Int)] = []
        for (index, line) in lines.enumerated() {
            guard let first = line.first, first.isLetter || first.isNumber || first == "_" else { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let after = line[line.index(after: colon)...]
            // `NAME := value` and `NAME ::= value` are variables; `a:b` paths in commands start with a tab.
            if after.hasPrefix("=") || after.hasPrefix(":=") { continue }
            // `export NAME:=value` and `override NAME := value` set variables too.
            let head = line[..<colon].trimmingCharacters(in: .whitespaces)
            if head.contains("=") || head.contains("%") || head.contains("$") { continue }
            let names = head.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if let keyword = names.first, ["export", "override", "private", "define", "undefine", "include", "-include", "sinclude", "vpath"].contains(keyword) { continue }
            // `a b &: c` is a grouped target.
            for name in names where name != "&" && !found.contains(where: { $0.name == name }) {
                found.append((name, index + 1))
            }
        }
        return found
    }
}

/// The `scripts` of a `package.json`, in the file's order.
enum PackageScripts {
    static func names(_ text: String) -> [String] {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scripts = object["scripts"] as? [String: Any] else { return [] }
        // JSONSerialization forgets the order; find each name's place in the text.
        return scripts.keys.sorted { (text.range(of: "\"\($0)\"")?.lowerBound ?? text.endIndex) < (text.range(of: "\"\($1)\"")?.lowerBound ?? text.endIndex) }
    }
}
