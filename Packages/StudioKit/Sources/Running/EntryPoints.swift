import Foundation

/// A place in a source file that can be run by itself: a program's `main`, a test or a benchmark. The editor
/// marks it in the gutter with Run, Debug and Profile.
public struct EntryPoint: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case main, test, benchmark
    }

    public enum Language: Hashable, Sendable {
        case go, python, rust, c
    }

    /// One-based.
    public let line: Int
    public let kind: Kind
    /// The function's name: `TestParse`, `main`…
    public let name: String
    public let language: Language

    public init(line: Int, kind: Kind, name: String, language: Language) {
        self.line = line
        self.kind = kind
        self.name = name
        self.language = language
    }
}

public enum EntryPoints {
    /// The entry points of a file, by its name and text.
    public static func find(fileName: String, text: String) -> [EntryPoint] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        switch (fileName as NSString).pathExtension.lowercased() {
        case "go": return go(lines, isTestFile: fileName.hasSuffix("_test.go"))
        case "py": return python(lines)
        case "rs": return rust(lines)
        case "c", "cc", "cpp", "cxx", "m", "mm": return c(lines)
        default: return []
        }
    }

    private static func go(_ lines: [String], isTestFile: Bool) -> [EntryPoint] {
        let isMain = lines.contains { $0.trimmingCharacters(in: .whitespaces) == "package main" }
        var found: [EntryPoint] = []
        for (index, line) in lines.enumerated() {
            if isMain, line.hasPrefix("func main()") {
                found.append(EntryPoint(line: index + 1, kind: .main, name: "main", language: .go))
            } else if isTestFile, let match = line.firstMatch(of: /^func (Test\w*)\(\s*\w+\s+\*testing\.T\s*\)/) {
                found.append(EntryPoint(line: index + 1, kind: .test, name: String(match.1), language: .go))
            } else if isTestFile, let match = line.firstMatch(of: /^func (Benchmark\w*)\(\s*\w+\s+\*testing\.B\s*\)/) {
                found.append(EntryPoint(line: index + 1, kind: .benchmark, name: String(match.1), language: .go))
            }
        }
        return found
    }

    private static func python(_ lines: [String]) -> [EntryPoint] {
        lines.enumerated().compactMap { index, line in
            line.firstMatch(of: /^if\s+__name__\s*==\s*["']__main__["']\s*:/) != nil
                ? EntryPoint(line: index + 1, kind: .main, name: "__main__", language: .python) : nil
        }
    }

    private static func rust(_ lines: [String]) -> [EntryPoint] {
        var found: [EntryPoint] = []
        var testAttribute = false
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#[test]") || trimmed.hasPrefix("#[tokio::test") { testAttribute = true; continue }
            if line.hasPrefix("fn main()") {
                found.append(EntryPoint(line: index + 1, kind: .main, name: "main", language: .rust))
            } else if testAttribute, let match = trimmed.firstMatch(of: /^(?:pub\s+)?(?:async\s+)?fn (\w+)/) {
                found.append(EntryPoint(line: index + 1, kind: .test, name: String(match.1), language: .rust))
            }
            if !trimmed.hasPrefix("#") && !trimmed.isEmpty { testAttribute = false }
        }
        return found
    }

    private static func c(_ lines: [String]) -> [EntryPoint] {
        lines.enumerated().compactMap { index, line in
            line.firstMatch(of: /^(?:int|void)\s+main\s*\(/) != nil
                ? EntryPoint(line: index + 1, kind: .main, name: "main", language: .c) : nil
        }
    }
}

extension EntryPoint {
    /// Runs it from `folder`, the file's folder on the host; `file` is the file's name there.
    public func runConfiguration(folder: String, file: String) -> RunConfiguration? {
        let command: String? = switch (language, kind) {
        case (.go, .main): Self.fromGoModuleRoot("go run \"$pkg\"")
        case (.go, .test): "go test -run \(RunConfiguration.quote("^\(name)$")) -v ."
        case (.go, .benchmark): "go test -run '^$' -bench \(RunConfiguration.quote("^\(name)$")) -benchmem ."
        case (.python, _): "python3 \(RunConfiguration.quote(file))"
        case (.rust, .main): "cargo run"
        case (.rust, _): "cargo test \(RunConfiguration.quote(name)) -- --exact --nocapture"
        case (.c, _): "cc -g -O0 \(RunConfiguration.quote(file)) -o \"${TMPDIR:-/tmp}/ais-main\" && \"${TMPDIR:-/tmp}/ais-main\""
        }
        return command.map { RunConfiguration(name: title, source: source, place: "", steps: [.init(command: $0, folder: folder)]) }
    }

    /// A Go program's commands run from its module root — the folder of the nearest go.mod — as the package
    /// `$pkg`, so config and data found by relative paths behave as when it is run from the project's root.
    static func fromGoModuleRoot(_ command: String) -> String {
        "pkg=$(go list -f '{{.ImportPath}}' .) && root=$(dirname \"$(go env GOMOD)\") && cd \"$root\" && " + command
    }

    /// Built for speed rather than debugging, and run; nil where a build has no such difference.
    public func releaseConfiguration(folder: String, file: String) -> RunConfiguration? {
        let command: String? = switch (language, kind) {
        case (.go, .main):
            Self.fromGoModuleRoot("go build -trimpath -ldflags '-s -w' -o \"${TMPDIR:-/tmp}/ais-release\" \"$pkg\" && \"${TMPDIR:-/tmp}/ais-release\"")
        case (.rust, .main): "cargo run --release"
        case (.c, .main): "cc -O2 \(RunConfiguration.quote(file)) -o \"${TMPDIR:-/tmp}/ais-main\" && \"${TMPDIR:-/tmp}/ais-main\""
        default: nil
        }
        return command.map { RunConfiguration(name: "Release " + title, source: source, place: "", steps: [.init(command: $0, folder: folder)]) }
    }

    /// How long a Go program's CPU profile runs before its main is left.
    public static let goProfileSeconds = 30

    /// A Go program's main under the CPU profiler, as go-runner does it: a test that runs main() for a while,
    /// added through `go test -overlay` so no project file changes, built with `go test -c` and run from the
    /// module root; the profile lands in `.go-profile/cpu.pprof` there, and pprof prints where the time went.
    static func goMainProfile() -> String {
        let seconds = goProfileSeconds
        let wrapper = [
            "package main", "", "import (", "\t\"testing\"", "\t\"time\"", ")", "",
            "func TestAIStudioProfile(t *testing.T) {", "\tdone := make(chan struct{})",
            "\tgo func() { main(); close(done) }()", "\tselect {", "\tcase <-done:",
            "\tcase <-time.After(\(seconds) * time.Second):", "\t}", "}",
        ].map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        return [
            "dir=$(pwd)",
            "pkg=$(go list -f '{{.ImportPath}}' .)",
            "root=$(dirname \"$(go env GOMOD)\")",
            "tmp=\"${TMPDIR:-/tmp}\"",
            "printf '%s\\n' \(wrapper) > \"$tmp/ais-profile_test.go\"",
            "printf '{\"Replace\":{\"%s\":\"%s\"}}' \"$dir/ais_profile_test.go\" \"$tmp/ais-profile_test.go\" > \"$tmp/ais-overlay.json\"",
            "mkdir -p \"$root/.go-profile\"",
            "go test -c -o \"$tmp/ais-profile.bin\" -overlay=\"$tmp/ais-overlay.json\" .",
            "cd \"$root\"",
            "echo \"Profiling main for \(seconds) s…\"",
            "\"$tmp/ais-profile.bin\" -test.run '^TestAIStudioProfile$' -test.count=1 -test.timeout=\(seconds + 60)s -test.cpuprofile=\"$root/.go-profile/cpu.pprof\"",
            "go tool pprof -top -nodecount=30 \"$tmp/ais-profile.bin\" \"$root/.go-profile/cpu.pprof\"",
            "echo \"Profile: $root/.go-profile/cpu.pprof — go tool pprof -http=: $root/.go-profile/cpu.pprof\"",
        ].joined(separator: " && ")
    }

    /// Runs it with a CPU profiler and prints where the time went; nil where there is no usual way.
    public func profileConfiguration(folder: String, file: String) -> RunConfiguration? {
        let profile = "\"${TMPDIR:-/tmp}/ais-cpu.prof\""
        let binary = "\"${TMPDIR:-/tmp}/ais-test.bin\""
        let command: String? = switch (language, kind) {
        case (.go, .main):
            Self.goMainProfile()
        case (.go, .test):
            "go test -run \(RunConfiguration.quote("^\(name)$")) -cpuprofile \(profile) -o \(binary) . && go tool pprof -top -nodecount=30 \(binary) \(profile)"
        case (.go, .benchmark):
            "go test -run '^$' -bench \(RunConfiguration.quote("^\(name)$")) -benchmem -cpuprofile \(profile) -o \(binary) . && go tool pprof -top -nodecount=30 \(binary) \(profile)"
        case (.python, .main):
            "python3 -m cProfile -s cumulative \(RunConfiguration.quote(file)) | head -80"
        default:
            nil
        }
        return command.map { RunConfiguration(name: "Profile " + title, source: source, place: "", steps: [.init(command: $0, folder: folder)]) }
    }

    public var title: String {
        switch kind {
        case .main: language == .python ? "__main__" : "main"
        case .test, .benchmark: name
        }
    }

    private var source: RunConfiguration.Source {
        switch language {
        case .go: .go
        case .python: .python
        case .rust: .cargo
        case .c: .make
        }
    }
}
